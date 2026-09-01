## Session Manager for NIMO Harness
## Manages messages, tools, and JSONL logging.
##
## Build and run with NO compile-time model/stub fork: a session either has a
## real model (set via initModel) or not (model == nil -> placeholder). Which
## one happens is decided at runtime by bootstrapSession, never at compile
## time. Generation is injected as a parameter (`generate: GenerateFn`); pass
## `nil` to use the real model on this session (nil + no model = placeholder).

import std/[json, times, os, tables, strutils, random]
import ./config
import ./rwkv, ./tokenizer, ./sampling, ./macros, ./rwkv/state/cache

type
  ContentKind* = enum
    ckText, ckThinking, ckToolCall, ckToolResult, ckPlan, ckReport

  ContentPart* = object
    kind*: ContentKind
    text*: string
    toolCallId*: string
    toolName*: string
    arguments*: string
    thinkingSignature*: string
    reportKind*: string      # planner | step | finished (RFC 1000 report)

  MessageRole* = enum
    mrUser, mrAssistant, mrToolResult

  Message* = object
    id*: string
    parentId*: string
    timestamp*: string
    role*: MessageRole
    content*: seq[ContentPart]
    stopReason*: string

  ToolHandler* = proc(args: string): string
  # GenerateFn is defined in ./config — the model-generation seam that tests
  # mock with precanned replies. The session itself is never stubbed.

  Session* = ref object
    id*: string
    timestamp*: string
    cwd*: string
    messages*: seq[Message]
    branches*: seq[string]
    activeBranch*: int
    tools*: Table[string, ToolHandler]
    model*: RwkvModel
    tok*: WorldTokenizer
    state*: seq[float32]
    logits*: seq[float32]
    rng*: Rand

proc nowStr*(): string =
  let t = now()
  return t.format("yyyy") & "-" & t.format("MM") & "-" & t.format("dd") & "T" &
         t.format("HH") & ":" & t.format("mm") & ":" & t.format("ss")

proc newSession*(cwd: string = "."): Session =
  result = Session.new()
  result.id = "sess_" & now().format("yyyyMMddHHmmss")
  result.timestamp = nowStr()
  result.cwd = cwd
  result.activeBranch = 0
  result.tools = initTable[string, ToolHandler]()

proc initModel*(s: var Session, modelPath, vocabPath: string,
                  gpuLayers: int = DefaultGpuLayers,
                  systemPrompt: string = "",
                  stateCacheDir: string = "",
                  bakeContext: bool = false,
                  seed: int64 = -1) =
    s.tok = loadWorldTokenizer(vocabPath)
    s.model = initRwkvModel(modelPath, DefaultThreads, gpuLayers.uint32)
    s.logits = s.model.newLogits()
    s.rng = if seed >= 0: initRand(seed) else: initRand(cpuTime().int64)
    s.state = s.model.newState()
    # RFC 8000: bake the fixed system context once, resume from it on later runs.
    if systemPrompt.len > 0 and stateCacheDir.len > 0:
      let cache = initStateCache(stateCacheDir)
      s.state = cache.bakeContext(s.model, s.tok, modelPath, vocabPath, systemPrompt)

proc generateTurnStream*(s: var Session, userMsg: string, sink: TokenSink = nil,
                         generate: GenerateFn = nil,
                         temp: float32 = DefaultTemp, topP: float32 = DefaultTopP,
                         maxTokens: int = 200): string =
  ## Generates a reply and immediately forwards each decoded token to `sink`.
  ## The returned text keeps buffered callers and offline tests compatible.
  if generate != nil:
    result = generate(userMsg)
    if sink != nil and result.len > 0:
      sink(result) # scripted generators have no token boundary to expose
    return
  if s.model == nil:
    result = "[stub] no model loaded"
    if sink != nil: sink(result)
    return
  let turnPrompt = "\x00" & "User: " & userMsg & "\n\nBot:"
  let turnTokens = s.tok.encode(turnPrompt)
  checkOk(s.model.evalSequenceInChunks(turnTokens, DefaultChunkSize, s.state, s.logits),
          "Failed to evaluate prompt")

  var reply = ""
  var validState = s.state
  for step in 0 ..< maxTokens:
    let token = sampleLogits(s.logits, temperature = temp, topP = topP, rng = s.rng)
    if token == 0:
      s.state = validState
      break
    let tokenStr = s.tok.decodeToken(token.uint32)
    reply.add(tokenStr)
    if sink != nil:
      sink(tokenStr)
    if tokenStr == "\x00" or endsWithStopSequence(reply):
      s.state = validState
      break
    if not s.model.eval(token.uint32, s.state, s.logits):
      break
    validState = s.state

  # Strip trailing stop sequence if present in reply
  for stopSeq in StopSequences:
    if reply.endsWith(stopSeq):
      reply = reply[0 ..< reply.len - stopSeq.len]
      break

  # End-of-turn cleanup: evaluate double newline only if s.state does not already end with it
  if not reply.endsWith("\n\n"):
    let endTokens = s.tok.encode("\n\n")
    if endTokens.len > 0:
      discard s.model.evalSequence(endTokens, s.state, s.logits)

  return reply.strip()

proc generateTurn*(s: var Session, userMsg: string, generate: GenerateFn = nil,
                   temp: float32 = DefaultTemp, topP: float32 = DefaultTopP,
                   maxTokens: int = 200): string =
  ## Compatibility wrapper for callers that need a complete reply.
  s.generateTurnStream(userMsg, nil, generate, temp, topP, maxTokens)

proc addMessage*(s: var Session, role: MessageRole, content: seq[ContentPart], parentId: string = ""): string =
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(), role: role,
    content: content, stopReason: "stop"
  ))
  return msgId

proc addToolCall*(s: var Session, toolName: string, arguments: string, parentId: string): string =
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(), role: mrAssistant,
    content: @[ContentPart(kind: ckToolCall, toolName: toolName, arguments: arguments)],
    stopReason: "toolUse"
  ))
  return msgId

proc addToolResult*(s: var Session, toolCallId: string, toolResult: string, isError: bool = false, parentId: string = ""): string =
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(), role: mrToolResult,
    content: @[ContentPart(kind: ckToolResult, text: toolResult)],
    stopReason: "stop"
  ))
  return msgId

proc addText*(s: var Session, text: string, parentId: string, isThinking: bool = false): string =
  let msgId = "msg_" & $s.messages.len
  var content = newSeq[ContentPart]()
  if isThinking:
    content.add(ContentPart(kind: ckThinking, text: text))
  content.add(ContentPart(kind: ckText, text: text))
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(),
    role: if parentId.len == 0: mrUser else: mrAssistant,
    content: content, stopReason: "stop"
  ))
  return msgId

proc addPlan*(s: var Session, planJson: JsonNode, parentId: string = ""): string =
  ## Records a `plan` node in the history (RFC 1000) — the compiled program.
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(), role: mrAssistant,
    content: @[ContentPart(kind: ckPlan, text: $planJson)],
    stopReason: "toolUse"
  ))
  return msgId

proc addReport*(s: var Session, reportKind: string, text: string, parentId: string = ""): string =
  ## Records a `report` event (RFC 1000): kind is planner | step | finished.
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: parentId, timestamp: nowStr(), role: mrAssistant,
    content: @[ContentPart(kind: ckReport, reportKind: reportKind, text: text)],
    stopReason: "stop"
  ))
  return msgId

proc addModelEvent*(s: var Session, modelPath: string, sig: string = "") =
  ## Records a `model` bind/switch event (RFC 1000).
  let msgId = "msg_" & $s.messages.len
  s.messages.add(Message(
    id: msgId, parentId: "", timestamp: nowStr(), role: mrAssistant,
    content: @[ContentPart(kind: ckText, text: "model bound: " & modelPath &
                        (if sig.len > 0: " (" & sig & ")" else: ""))],
    stopReason: "stop"
  ))

proc registerTool*(s: var Session, name: string, handler: ToolHandler) =
  s.tools[name] = handler

proc executeTool*(s: var Session, toolCallId: string, toolName: string, arguments: string): string =
  if toolName notin s.tools:
    return "{\"error\": \"Tool not found: " & toolName & "\"}"
  try:
    return s.tools[toolName](arguments)
  except Exception as e:
    return "{\"error\": \"" & e.msg & "\"}"

proc roleToStr*(r: MessageRole): string =
  case r
  of mrUser: "user"
  of mrAssistant: "assistant"
  of mrToolResult: "toolResult"

proc kindToStr*(k: ContentKind): string =
  case k
  of ckText: "text"
  of ckThinking: "thinking"
  of ckToolCall: "toolCall"
  of ckToolResult: "toolResult"
  of ckPlan: "plan"
  of ckReport: "report"

proc loadSession*(s: Session, path: string): bool =
  ## Loads a session file written by saveSession (the nimo JSONL format) back
  ## into the given session. Returns false if the file is missing/unreadable.
  if not fileExists(path):
    return false
  try:
    let lines = readFile(path).splitLines()
    var headerSeen = false
    for ln in lines:
      let t = ln.strip()
      if t.len == 0: continue
      let j = parseJson(t)
      if j.kind != JObject: continue
      if j.hasKey("type") and j["type"].getStr() == "session":
        if not headerSeen:
          headerSeen = true
          if j.hasKey("id"): s.id = j["id"].getStr(s.id)
          if j.hasKey("timestamp"): s.timestamp = j["timestamp"].getStr(s.timestamp)
          if j.hasKey("cwd"): s.cwd = j["cwd"].getStr(s.cwd)
        continue
      if j.hasKey("type") and j["type"].getStr() == "message":
        var m = Message()
        m.id = if j.hasKey("id"): j["id"].getStr("") else: ""
        m.parentId = if j.hasKey("parentId"): j["parentId"].getStr("") else: ""
        m.timestamp = if j.hasKey("timestamp"): j["timestamp"].getStr("") else: ""
        let roleStr = if j.hasKey("role"): j["role"].getStr("") else: ""
        m.role =
          case roleStr
          of "user": mrUser
          of "assistant": mrAssistant
          of "toolResult": mrToolResult
          else: mrAssistant
        m.stopReason = if j.hasKey("stopReason"): j["stopReason"].getStr("") else: ""
        if j.hasKey("content") and j["content"].kind == JArray:
          for c in j["content"]:
            if c.kind != JObject: continue
            var part = ContentPart()
            let kindStr = if c.hasKey("type"): c["type"].getStr("") else: ""
            case kindStr
            of "text": part.kind = ckText
            of "think":
              part.kind = ckThinking
              part.text = if c.hasKey("thinking"): c["thinking"].getStr("") else: ""
            of "thinking":
              part.kind = ckThinking
              part.text = if c.hasKey("text"): c["text"].getStr("") else: ""
            of "toolCall": part.kind = ckToolCall
            of "toolResult": part.kind = ckToolResult
            of "plan": part.kind = ckPlan
            of "report": part.kind = ckReport
            else: part.kind = ckText
            if c.hasKey("text"): part.text = c["text"].getStr("")
            if c.hasKey("toolCallId"): part.toolCallId = c["toolCallId"].getStr("")
            if c.hasKey("toolName"): part.toolName = c["toolName"].getStr("")
            if c.hasKey("arguments"): part.arguments = c["arguments"].getStr("")
            if c.hasKey("reportKind"): part.reportKind = c["reportKind"].getStr("")
            m.content.add(part)
        s.messages.add(m)
    return headerSeen or s.messages.len > 0
  except CatchableError:
    return false

proc saveSession*(s: Session, path: string) =
  let dir = parentDir(path)
  if dir.len > 0 and dir != ".":
    createDir(dir)
  let f = open(path, fmWrite)
  defer: f.close()

  var header = newJObject()
  header["type"] = % "session"
  header["version"] = %3
  header["id"] = %s.id
  header["timestamp"] = %s.timestamp
  header["cwd"] = %s.cwd
  f.writeLine($header)

  for msg in s.messages:
    var j = newJObject()
    j["type"] = % "message"
    j["id"] = %msg.id
    if msg.parentId.len > 0:
      j["parentId"] = %msg.parentId
    j["timestamp"] = %msg.timestamp
    j["role"] = %roleToStr(msg.role)

    var content = newJArray()
    for part in msg.content:
      var p = newJObject()
      p["type"] = %kindToStr(part.kind)
      if part.text.len > 0:
        p["text"] = %part.text
      if part.toolCallId.len > 0:
        p["toolCallId"] = %part.toolCallId
      if part.toolName.len > 0:
        p["toolName"] = %part.toolName
      if part.arguments.len > 0:
        p["arguments"] = %part.arguments
      if part.reportKind.len > 0:
        p["reportKind"] = %part.reportKind
      content.add(p)
    j["content"] = content

    if msg.stopReason.len > 0:
      j["stopReason"] = %msg.stopReason

    f.writeLine($j)