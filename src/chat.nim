## RWKV Unified Chat — CLI with session management (RFC 2111)
## Usage: nimo chat --backend cuda --model <path> [--device gpu-0]

import std/[os, strutils, strformat, options, json]
import cli, ./session_manager, ./config, ./rwkv, ./logger, ./bootstrap, ./harness, ./orchestrator, ./workspace, ./story, ./gpu, ./engine

type
  ChatOpts = object
    device*: Option[string]
    backend*: Option[RwkvBackendKind]
    lib*: Option[string]
    modelPath*: string
    vocabPath*: string
    bakedStatePath*: string

  ChatContext* = ref object
    cfg*: NimoConfig
    cwd*: string
    ws*: Workspace
    hasWs*: bool
    session*: Session
    hasSession*: bool
    bs*: BootstrapResult
    bootstrapped*: bool
    pendingQueue*: seq[string]   # send-on-finish
    steerQueue*: seq[string]     # send-on-action-completed / queued steer
    sessionPath*: string
    shouldQuit*: bool
    steerMessage*: string

var chan*: Channel[string]
var readerThread*: Thread[void]

proc checkBackendDeviceCompatibility(backend: RwkvBackendKind, device: string): string =
  ## Returns error message if backend/device combination is invalid.
  let dev = device.toLowerAscii()
  case backend
  of bkCuda:
    if not dev.startsWith("gpu") and dev != "cuda":
      return &"CUDA backend requires --device gpu-* or 'cuda', got '{device}'"
  of bkVulkan:
    if not dev.startsWith("vulkan") and dev != "vulkan":
      return &"Vulkan backend requires --device vulkan-* or 'vulkan', got '{device}'"
  return ""

proc parseArgs(args: seq[string]): ChatOpts =
  var i = 0
  var opts = ChatOpts(
    modelPath: DefaultModelPath,
    vocabPath: DefaultVocabPath
  )

  while i < args.len:
    let arg = args[i]
    if arg == "--help" or arg == "-h":
      echo """nimo chat [OPTIONS] [MODEL] [VOCAB] [STATE]

Backend/Device selection:
  --device NAME     target device (e.g. gpu-0, vulkan-0)
  --backend CUDA|VULKAN   choose backend
  --lib PATH        explicit librwkv.so (overrides --backend)

Model:
  MODEL             model file path (default: """ & DefaultModelPath & """)
  VOCAB             vocab file path (default: """ & DefaultVocabPath & """)
  STATE             baked state file path (optional)

Examples:
  nimo chat --backend cuda --model ./models/model-q4k.bin
  nimo chat --device gpu-0 --backend cuda --model ./models/model-q4k.bin
"""
      quit(0)
    elif arg == "--device" and i + 1 < args.len:
      inc i
      opts.device = some(args[i])
    elif arg == "--backend" and i + 1 < args.len:
      inc i
      let s = args[i].strip().toLowerAscii()
      if s == "cuda": opts.backend = some(bkCuda)
      elif s == "vulkan": opts.backend = some(bkVulkan)
      else:
        echo "Error: unknown backend '" & s & "' (expected cuda|vulkan)"
        quit(1)
    elif arg == "--lib" and i + 1 < args.len:
      inc i
      opts.lib = some(args[i])
    elif arg.startsWith("--"):
      echo "Error: unknown option '" & arg & "'"
      quit(1)
    else:
      # positional args: model, vocab, state
      if opts.modelPath == DefaultModelPath:
        opts.modelPath = arg
      elif opts.vocabPath == DefaultVocabPath:
        opts.vocabPath = arg
      elif opts.bakedStatePath.len == 0:
        opts.bakedStatePath = arg
      else:
        echo "Error: unexpected positional argument '" & arg & "'"
        quit(1)
    inc i

  return opts

# ---------------------------------------------------------------------------
# Tokenizer — quote-aware, so `send "a man walks in"` is ONE argument.
# ---------------------------------------------------------------------------
proc tokenize*(line: string): seq[string] =
  result = @[]
  var cur = ""
  var inQuote = false
  var i = 0
  while i < line.len:
    let c = line[i]
    if c == '"':
      inQuote = not inQuote
    elif c == ' ' and not inQuote:
      if cur.len > 0:
        result.add cur
        cur = ""
    else:
      cur.add c
    inc i
  if cur.len > 0: result.add cur

proc flagVal*(tokens: seq[string], flag: string): string =
  for i, t in tokens:
    if t == flag and i + 1 < tokens.len: return tokens[i + 1]
  return ""

proc hasFlag*(tokens: seq[string], flag: string): bool =
  flag in tokens

# ---------------------------------------------------------------------------
# Lazy-bootstrap of model, reused by every model command.
# ---------------------------------------------------------------------------
proc ensureModel*(ctx: ChatContext): bool =
  if ctx.bootstrapped: return true
  let bs = bootstrapSession(ctx.cfg, ctx.cwd)
  for line in bs.lines: echo line
  if not bs.ok:
    echo "[chat] model unavailable; ws / planner / session / validate still work."
    return false
  ctx.bs = bs
  ctx.session = bs.session
  ctx.hasSession = true
  ctx.bootstrapped = true
  return true

proc chatTurn*(ctx: ChatContext, msg: string): bool =
  ## One agent-cycle — exactly `runHarnessTurn`, the same the chat runs.
  if not ensureModel(ctx): return false
  var s = ctx.session
  let temp = ctx.cfg.temperature
  let topP = ctx.cfg.topP
  let maxT = ctx.cfg.maxTokens

  # Set up the stream closure capturing local session `s`
  var stream: GenerateStreamFn = nil
  if ctx.bs.generate == nil:
    stream = proc(prompt: string, sink: TokenSink): string =
      s.generateTurnStream(prompt, sink, nil, temp, topP, maxT)

  # Interrupt callback to check for user input during generation
  let interruptCb = proc(): bool =
    let (hasData, line) = chan.tryRecv()
    if hasData:
      let trimmed = line.strip()
      if trimmed.len == 0: return false
      if trimmed in ["/quit", "/exit", "quit", "exit"]:
        ctx.shouldQuit = true
        return true
      let tokens = tokenize(trimmed)
      if tokens.len > 0:
        var cmd = tokens[0]
        if cmd.startsWith("/"): cmd = cmd[1..^1]
        if cmd in ["steer"]:
          ctx.steerMessage = if tokens.len > 1: tokens[1] else: ""
          return true
        elif cmd in ["queue"]:
          if tokens.len > 1:
            ctx.pendingQueue.add(tokens[1])
          return false
        elif trimmed.startsWith("/"):
          echo "\n[busy] Queued command: " & trimmed
          ctx.pendingQueue.add(trimmed)
          return false
        else:
          # Bare line while busy defaults to steer
          ctx.steerMessage = trimmed
          return true
    return false

  let turn = runHarnessTurn(s, msg,
    generate = ctx.bs.generate,
    maxTokens = ctx.cfg.maxTokens,
    sink = proc(t: string) =
      stdout.write(t)
      stdout.flushFile(),
    generateStream = stream,
    interrupt = interruptCb)
  ctx.session = s
  echo ""
  if turn.finalText.len == 0:
    echo "  (no final answer produced)"
  echo "  (" & $turn.iterations & " step" &
       (if turn.iterations != 1: "s" else: "") &
       (if turn.aborted: ", interrupted" else: "") & ")"

  # Handle any steer message that interrupted execution
  if ctx.steerMessage.len > 0:
    let steerMsg = ctx.steerMessage
    ctx.steerMessage = ""
    echo "[steer] applied: " & steerMsg
    discard chatTurn(ctx, steerMsg)

  return true

# ---------------------------------------------------------------------------
# Command handlers
# ---------------------------------------------------------------------------
proc cmdHelp() =
  echo """nimo unified chat — Command DSL

Converse:
  (bare input)               idle: send text turn; busy: steer/interrupt next step
  /send   "<text>"           send a message (run one user turn: user -> plan -> tool -> answer)
  /steer  "<text>"           directive turn (applied at next step boundary)
  /queue  "<text>"           buffer message for consecutive sends (flushed when idle)
  /flush                      manually run queued messages

Planner (deterministic, offline):
  /plan "<goal>"             compile a natural-language goal and execute it
  /planner "<goal>"          compile goal into a plan and show the steps

Workspace:
  /ws status | ws list | ws new <name> | ws switch <path|name>

Session:
  /session new [path] | session status

Story:
  /story chapter validate <file>
  /story chapter write <path> -p "<premise>" [--skip-validate]
  /story wiki edit <file> -p "<directive>"

Backend / state:
  /cuda status                  GPU probe
  /state list                   show state cache entries
  /reset                        re-initialize model / session
  /save "<path>"                save active session log

Meta: help | quit | exit
"""

proc cmdWorkspace(ctx: ChatContext, tokens: seq[string]): int =
  if tokens.len < 2:
    if ctx.hasWs: echo "[ws] " & ctx.ws.name & " @ " & ctx.ws.path
    else: echo "(no active workspace)"
    echo "usage: ws status | list | new <name> | switch <path|name>"
    return 0
  case tokens[1]
  of "status":
    if ctx.hasWs: workspaceStatus(ctx.ws)
    else: echo "(no active workspace)"
  of "new":
    let name = if tokens.len > 2: tokens[2] else: nowTimestamp()
    let ws = newWorkspace(name)
    ctx.ws = ws
    ctx.hasWs = true
    echo "[ws] created + active: " & ws.name
  of "switch":
    if tokens.len < 3: echo "usage: ws switch <path|name>"; return 0
    let ws = findWorkspace(tokens[2])
    ctx.ws = ws
    ctx.hasWs = true
    setDefaultWorkspace(ws.path)
    echo "[ws] active: " & ws.name & " @ " & ws.path
  of "list":
    let wss = listWorkspaces()
    if wss.len == 0: echo "  (none)"
    for w in wss: echo "  " & w.name
  else:
    echo "unknown ws verb: " & tokens[1]
  return 0

proc cmdSession(ctx: ChatContext, tokens: seq[string]): int =
  if tokens.len < 2:
    echo "usage: session new [path] | session status"
    return 0
  case tokens[1]
  of "new":
    if not ensureModel(ctx): return 1
    let base = if ctx.hasWs: ctx.ws.path else: ctx.cwd
    if tokens.len > 2:
      ctx.sessionPath = tokens[2]
    else:
      ctx.sessionPath = base / "session.jsonl"
    if fileExists(ctx.sessionPath):
      discard ctx.session.loadSession(ctx.sessionPath)
    echo "[session] active @ " & ctx.sessionPath
  of "status":
    echo "session active: " & (if ctx.hasSession: "yes" else: "no") &
         "  pending: " & $ctx.pendingQueue.len
  else:
    echo "unknown session verb: " & tokens[1]
  return 0

proc cmdPlanner(tokens: seq[string]): int =
  var goal = ""
  for t in tokens:
    if t == "planner" or t == "plan": continue
    if goal.len > 0: goal.add " "
    goal.add t
  if goal.len == 0:
    echo "usage: planner \"<goal>\""
    return 0
  let plan = interpret(goal)
  echo "[planner] Goal: " & plan.goal
  echo "[planner] Plan: " & plan.id
  for i, step in plan.steps:
    echo "  " & $i & ". [" & $step.kind & "]" &
         (if step.name.len > 0: " (" & step.name & ")" else: "")
  return 0

proc cmdCuda(): int =
  let rep = gpuProbe()
  echo rep.describe()
  return 0

proc cmdStateList(ctx: ChatContext): int =
  let dir = ctx.cfg.stateCacheDir
  if not dirExists(dir):
    echo "state cache empty: " & dir
    return 0
  var total = 0'i64
  var count = 0
  for p in walkFiles(dir / "*.state.bin"):
    total += getFileSize(p)
    inc count
  echo "state cache: " & dir
  echo "  entries: " & $count & "  total: " & $(total div (1024 * 1024)) & " MB"
  return 0

proc cmdStory(ctx: ChatContext, tokens: seq[string]): int =
  if tokens.len < 2:
    echo "usage: story chapter validate|write …  |  story wiki edit …"
    return 0
  case tokens[1]
  of "chapter":
    if tokens.len < 3: echo "usage: story chapter validate|write"; return 0
    case tokens[2]
    of "validate":
      if tokens.len < 4: echo "usage: story chapter validate <file>"; return 0
      let path = tokens[3]
      if not fileExists(path): echo "no such file: " & path; return 1
      let v = validateChapter(readFile(path))
      echo "[validate] " & v.title
      echo "[validate] " & $v.wordCount & " words, " & $v.paragraphCount &
           " paragraphs, " & $v.repeatingSegments & " repeating"
      echo "[validate] quality: " & $v.quality
      for issue in v.issues: echo "  - " & issue
      return if v.quality == sqPass: 0 else: 1
    of "write":
      if not ensureModel(ctx): return 1
      let premise = flagVal(tokens, "-p")
      if premise.len == 0:
        echo "usage: story chapter write <path> -p \"<premise>\""
        return 0
      let path = if tokens.len > 3: tokens[3] else: "chapter.md"
      ctx.hasSession = true
      let content = generateChapter(ctx.session, 1, "Chapter 1", "", premise)
      writeFile(path, content)
      echo "[story] wrote " & $content.len & " bytes -> " & path
      if not hasFlag(tokens, "--skip-validate"):
        let v = validateChapter(content)
        echo "[validate] quality: " & $v.quality & " (" & $v.wordCount & " words)"
      return 0
    else:
      echo "unknown story chapter verb: " & tokens[2]
  of "wiki":
    if tokens.len < 3: echo "usage: story wiki edit <file> -p \"<directive>\""; return 0
    let directive = flagVal(tokens, "-p")
    if directive.len == 0: echo "missing -p directive"; return 0
    let path = tokens[2]
    if not ensureModel(ctx): return 1
    let base = if fileExists(path): readFile(path) else: ""
    let prompt = "Edit the following wiki entry according to: " & directive &
                 "\n\nCurrent:\n" & (if base.len > 0: base else: "(empty)")
    ctx.hasSession = true
    let outText = ctx.session.generateTurn(prompt)
    writeFile(path, outText)
    echo "[story] wiki updated -> " & path
    return 0
  else:
    echo "unknown story verb: " & tokens[1]
  return 0

# ---------------------------------------------------------------------------
# Command DSL processor
# ---------------------------------------------------------------------------
proc processCommand*(ctx: ChatContext, line: string): int =
  let trimmed = line.strip()
  if trimmed.len == 0: return 0
  let tokens = tokenize(trimmed)
  if tokens.len == 0: return 0

  var cmd = tokens[0]
  if cmd.startsWith("/"):
    cmd = cmd[1 .. ^1]

  case cmd
  of "help", "?", "h":
    cmdHelp()
  of "quit", "exit":
    ctx.shouldQuit = true
  of "ws":
    return cmdWorkspace(ctx, tokens)
  of "session":
    return cmdSession(ctx, tokens)
  of "planner", "plan":
    return cmdPlanner(tokens)
  of "cuda":
    return cmdCuda()
  of "state":
    if tokens.len > 1 and tokens[1] == "list": return cmdStateList(ctx)
    else: echo "usage: state list"
  of "story":
    return cmdStory(ctx, tokens)
  of "send":
    if tokens.len < 2: echo "usage: /send \"<text>\""
    else: discard chatTurn(ctx, tokens[1])
  of "steer":
    if tokens.len < 2: echo "usage: /steer \"<text>\""
    else:
      ctx.steerMessage = tokens[1]
      # Apply steer immediately
      let steerMsg = ctx.steerMessage
      ctx.steerMessage = ""
      echo "[steer] applied: " & steerMsg
      discard chatTurn(ctx, steerMsg)
  of "queue":
    if tokens.len < 2: echo "usage: /queue \"<text>\""
    else:
      ctx.pendingQueue.add tokens[1]
      echo "queued (" & $ctx.pendingQueue.len & " pending)"
  of "flush":
    while ctx.pendingQueue.len > 0:
      let nextMsg = ctx.pendingQueue[0]
      ctx.pendingQueue.delete(0)
      echo "[flush] running queued turn: " & nextMsg
      discard chatTurn(ctx, nextMsg)
  of "reset":
    if not ensureModel(ctx): return 1
    let modelPath = ctx.cfg.modelPath
    let vocabPath = ctx.cfg.vocabPath
    let backend = selectBackend(ctx.cfg)
    ctx.session = newSession(ctx.cwd)
    ctx.session.initModel(modelPath, vocabPath, backend.defaultGpuLayers,
                         ctx.cfg.systemPrompt, ctx.cfg.stateCacheDir, ctx.cfg.bakeContext)
    echo "[reset] conversation state re-initialized."
  of "save":
    if tokens.len < 2: echo "usage: /save \"<path>\""
    else:
      if ctx.hasSession:
        ctx.session.saveSession(tokens[1])
        echo "session saved: " & tokens[1]
      else:
        echo "no active session to save."
  else:
    # Bare line defaults to send (if idle) or steer (if busy, handled in callback)
    discard chatTurn(ctx, trimmed)

  return 0

# ---------------------------------------------------------------------------
# Reader Thread / Main loops
# ---------------------------------------------------------------------------
proc readerLoop() {.thread.} =
  while true:
    var line = ""
    try:
      line = stdin.readLine()
    except EOFError, IOError:
      chan.send("/quit")
      break
    chan.send(line)

proc runUnifiedChat*(ctx: ChatContext) =
  chan.open()
  createThread(readerThread, readerLoop)

  echo "nimo unified chat — type /help or ? for a list of commands."
  echo "workspace: " & (if ctx.hasWs: ctx.ws.name else: "(none — use ws new/switch)")
  echo ""

  while not ctx.shouldQuit:
    # 1. Flush steer queue if any steer message is set (e.g. from an interrupt)
    if ctx.steerMessage.len > 0:
      let steerMsg = ctx.steerMessage
      ctx.steerMessage = ""
      echo "[steer] applied: " & steerMsg
      discard chatTurn(ctx, steerMsg)

    # 2. Flush pendingQueue if idle and queued items are present (send-on-finish)
    if ctx.pendingQueue.len > 0:
      let nextMsg = ctx.pendingQueue[0]
      ctx.pendingQueue.delete(0)
      echo "[queue] auto-flush queued turn: " & nextMsg
      discard chatTurn(ctx, nextMsg)
      continue

    # 3. Check for new input
    let (hasData, line) = chan.tryRecv()
    if hasData:
      discard processCommand(ctx, line)
    else:
      os.sleep(50)

  chan.close()

proc main*() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  let opts = parseArgs(args)

  let modelPath = resolveModelPath(opts.modelPath)
  let vocabPath = opts.vocabPath
  let bakedStatePath = opts.bakedStatePath

  logSessionStart("RWKV Unified Chat", modelPath, vocabPath)
  printBanner "RWKV Unified Chat & DSL Shell"
  printConfig(modelPath, vocabPath)

  if not fileExists(modelPath):
    printError &"Model not found: {modelPath}"
    return

  # Resolve backend
  var cfg = loadConfig()
  if opts.backend.isSome:
    cfg.backend = opts.backend.get
    cfg.backendSet = true
  if opts.lib.isSome: cfg.libPath = opts.lib.get

  # Set paths on config so they are used for ensuring model
  cfg.modelPath = modelPath
  cfg.vocabPath = vocabPath

  var ctx = ChatContext(cfg: cfg, cwd: getCurrentDir())
  let def = getDefaultWorkspace()
  if def.len > 0 and dirExists(def):
    ctx.ws = loadWorkspace(def)
    ctx.hasWs = true

  runUnifiedChat(ctx)

when isMainModule:
  main()
