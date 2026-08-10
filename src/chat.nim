## RWKV Unified Command-Aware Interactive Chat — CLI with session management (RFC 2111)
## Usage: nimo chat [OPTIONS] [MODEL] [VOCAB] [STATE]

import std/[os, strutils, strformat, options, json]
import cli, ./session_manager, ./config, ./rwkv, ./logger, ./bootstrap, ./harness, ./workspace, ./story, ./gpu, ./orchestrator, ./program, ./engine

type
  ChatOpts = object
    device*: Option[string]
    backend*: Option[RwkvBackendKind]
    lib*: Option[string]
    modelPath*: Option[string]
    vocabPath*: Option[string]
    bakedStatePath*: Option[string]
    temperature*: Option[float32]
    topP*: Option[float32]
    maxTokens*: Option[int]

  ChatContext* = object
    cfg*: NimoConfig
    cwd*: string
    ws*: Workspace
    hasWs*: bool
    session*: Session
    hasSession*: bool
    bs*: BootstrapResult
    bootstrapped*: bool
    pending*: seq[string]
    sessionPath*: string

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
  var opts = ChatOpts()

  while i < args.len:
    let arg = args[i]
    if arg == "--help" or arg == "-h":
      echo """nimo chat [OPTIONS] [MODEL] [VOCAB] [STATE]

Backend/Device selection:
  --device NAME            target device (e.g. gpu-0, vulkan-0)
  --backend CUDA|VULKAN    choose backend
  --lib PATH               explicit librwkv.so (overrides --backend)

Model:
  --model PATH             model file path
  --vocab PATH             vocab file path
  MODEL                    positional model file path (default: """ & DefaultModelPath & """)
  VOCAB                    positional vocab file path (default: """ & DefaultVocabPath & """)
  STATE                    positional baked state file path (optional)

Generation:
  --temperature, -t VAL    sampling temperature (default: from config)
  --top-p, -p VAL          top-p sampling (default: from config)
  --max-tokens, -m VAL     max tokens to generate per turn (default: from config)

Examples:
  nimo chat --backend cuda --model ./models/model-q4k.bin
  nimo chat --device gpu-0 --backend cuda --model ./models/model-q4k.bin
"""
      quit(0)
    elif arg == "--device" and i + 1 < args.len:
      inc i
      opts.device = some(args[i])
    elif (arg == "--backend" or arg == "-b") and i + 1 < args.len:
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
    elif arg == "--model" and i + 1 < args.len:
      inc i
      opts.modelPath = some(args[i])
    elif arg == "--vocab" and i + 1 < args.len:
      inc i
      opts.vocabPath = some(args[i])
    elif (arg == "--temperature" or arg == "-t") and i + 1 < args.len:
      inc i
      opts.temperature = some(parseFloat(args[i]).float32)
    elif (arg == "--top-p" or arg == "-p") and i + 1 < args.len:
      inc i
      opts.topP = some(parseFloat(args[i]).float32)
    elif (arg == "--max-tokens" or arg == "-m") and i + 1 < args.len:
      inc i
      opts.maxTokens = some(parseInt(args[i]))
    elif arg.startsWith("--") or arg.startsWith("-"):
      echo "Error: unknown option '" & arg & "'"
      quit(1)
    else:
      # positional args: model, vocab, state
      if opts.modelPath.isNone:
        opts.modelPath = some(arg)
      elif opts.vocabPath.isNone:
        opts.vocabPath = some(arg)
      elif opts.bakedStatePath.isNone:
        opts.bakedStatePath = some(arg)
      else:
        echo "Error: unexpected positional argument '" & arg & "'"
        quit(1)
    inc i

  return opts

# Tokenizer — quote-aware, so `send "a man walks in"` is ONE argument.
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

proc flagVal(tokens: seq[string], flag: string): string =
  for i, t in tokens:
    if t == flag and i + 1 < tokens.len: return tokens[i + 1]
  return ""

proc hasFlag(tokens: seq[string], flag: string): bool =
  flag in tokens

proc ensureModel(ctx: var ChatContext): bool =
  if ctx.bootstrapped: return true
  let bs = bootstrapSession(ctx.cfg, ctx.cwd)
  for line in bs.lines: echo line
  if not bs.ok:
    echo "[repl] model unavailable; ws / planner / session / validate still work."
    return false
  ctx.bs = bs
  ctx.session = bs.session
  ctx.hasSession = true
  ctx.bootstrapped = true
  return true

proc replTurn(ctx: var ChatContext, msg: string): bool =
  ## One agent-cycle — exactly `runHarnessTurn`, the same the chat runs.
  if not ensureModel(ctx): return false
  var s = ctx.session
  let temp = ctx.cfg.temperature
  let topP = ctx.cfg.topP
  let maxT = ctx.cfg.maxTokens
  var stream: GenerateStreamFn = nil
  if ctx.bs.generate == nil:
    stream = proc(prompt: string, sink: TokenSink): string =
      s.generateTurnStream(prompt, sink, nil, temp, topP, maxT)
  let turn = runHarnessTurn(s, msg,
    generate = ctx.bs.generate,
    maxTokens = ctx.cfg.maxTokens,
    sink = proc(t: string) =
      stdout.write(t)
      stdout.flushFile(),
    generateStream = stream)
  ctx.session = s
  echo ""
  if turn.finalText.len == 0:
    echo "  (no final answer produced)"
  echo "  (" & $turn.iterations & " step" &
       (if turn.iterations != 1: "s" else: "") &
       (if turn.aborted: ", interrupted" else: "") & ")"
  return true

proc cmdHelp() =
  echo """nimo chat/repl — unified interactive prompt (RFC 2111)

Converse:
  Just type a message and press Enter (defaults to /send).

Commands (typed with or without leading `/`):
  /send   "<text>"            run one turn (user -> plan -> tool -> answer)
  /steer  "<text>"            apply a steering directive for the next action
  /queue  "<text>"            buffer message to run later
  /flush                      flush queued messages as consecutive sends
  /plan   "<goal>"            show compiled plan for a goal
  /save   [path]              save the active session to a JSONL file
  /reset                      reset active session
  /quit                       exit interactive mode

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
  /state list                   show the state cache

Meta: /help | /exit | /quit
"""

proc cmdWorkspace(ctx: var ChatContext, tokens: seq[string]): int =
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

proc cmdSession(ctx: var ChatContext, tokens: seq[string]): int =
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
         "  pending: " & $ctx.pending.len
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
    echo "usage: plan \"<goal>\""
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

proc cmdStateList(ctx: var ChatContext): int =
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

proc cmdStory(ctx: var ChatContext, tokens: seq[string]): int =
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

proc main*() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))

  var cfg = loadConfig()
  let opts = parseArgs(args)

  # Apply command line argument overrides
  if opts.backend.isSome:
    cfg.backend = opts.backend.get
    cfg.backendSet = true
  if opts.lib.isSome: cfg.libPath = opts.lib.get
  if opts.modelPath.isSome: cfg.modelPath = opts.modelPath.get
  if opts.vocabPath.isSome: cfg.vocabPath = opts.vocabPath.get
  if opts.temperature.isSome: cfg.temperature = opts.temperature.get
  if opts.topP.isSome: cfg.topP = opts.topP.get
  if opts.maxTokens.isSome: cfg.maxTokens = opts.maxTokens.get

  var ctx = ChatContext(cfg: cfg, cwd: getCurrentDir())
  let def = getDefaultWorkspace()
  if def.len > 0 and dirExists(def):
    ctx.ws = loadWorkspace(def)
    ctx.hasWs = true

  printBanner "NIMO Interactive Unified Chat"
  echo "Type /help or ? to view commands. Just type messages to chat."
  echo "Workspace: " & (if ctx.hasWs: ctx.ws.name else: "(none — use /ws new/switch)")
  echo ""

  while true:
    stdout.write("> ")
    stdout.flushFile()
    var line: string
    try:
      line = stdin.readLine()
    except EOFError:
      break
    var inputLine = line.strip()
    if inputLine.len == 0: continue

    var isCommand = false
    var commandLine = inputLine
    if inputLine.startsWith("/"):
      isCommand = true
      commandLine = inputLine[1 .. ^1].strip()

    let tokens = tokenize(commandLine)
    if tokens.len == 0: continue

    # Check if first token is a known command (even without /)
    let knownCommands = ["help", "?", "quit", "exit", "ws", "session", "planner", "plan", "send", "steer", "queue", "flush", "story", "cuda", "state", "reset", "save"]
    if tokens[0] in knownCommands:
      isCommand = true

    if isCommand:
      case tokens[0]
      of "help", "?":
        cmdHelp()
      of "quit", "exit":
        echo "Goodbye!"
        break
      of "reset":
        ctx.session = newSession(ctx.cwd)
        if ctx.bootstrapped and ctx.bs.ok:
          ctx.session.initModel(ctx.cfg.modelPath, ctx.cfg.vocabPath, ctx.cfg.gpuLayers,
                                ctx.cfg.systemPrompt, ctx.cfg.stateCacheDir, ctx.cfg.bakeContext)
        ctx.hasSession = true
        echo "[session] reset complete."
      of "save":
        if not ctx.hasSession:
          echo "[session] no active session to save."
        else:
          let savePath = if tokens.len > 1: tokens[1] else: "session_saved.jsonl"
          ctx.session.saveSession(savePath)
          echo "[session] saved to " & savePath
      of "ws":
        discard cmdWorkspace(ctx, tokens)
      of "session":
        discard cmdSession(ctx, tokens)
      of "planner", "plan":
        discard cmdPlanner(tokens)
      of "send", "steer":
        if tokens.len < 2: echo "usage: send|steer \"<text>\""
        else: discard replTurn(ctx, tokens[1])
      of "queue":
        if tokens.len < 2: echo "usage: queue \"<text>\""
        else:
          ctx.pending.add tokens[1]
          echo "queued (" & $ctx.pending.len & " pending)"
      of "flush":
        for p in ctx.pending: discard replTurn(ctx, p)
        ctx.pending = @[]
        echo "(flushed)"
      of "story":
        discard cmdStory(ctx, tokens)
      of "cuda":
        discard cmdCuda()
      of "state":
        if tokens.len > 1 and tokens[1] == "list": discard cmdStateList(ctx)
        else: echo "usage: state list"
      else:
        echo "unknown command: " & tokens[0] & " (try `help`)"
    else:
      discard replTurn(ctx, inputLine)

when isMainModule:
  main()
