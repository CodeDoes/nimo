## src/chat.nim — Unified Command-Aware Interactive Chat (RFC 2111)
## Handles both conversational prompts (send/steer) and explicit commands.
##
## One command, one process, two threads:
## - Reader thread owns stdin and pushes lines to a thread-safe Channel.
## - Agent thread runs the turn loop and drains the inbox at step boundaries.
##
## Imports and delegates directly from `src/repl.nim` to maintain the
## single-driver design of RFC 2111.

import std/[os, strutils, options, json, times]
import ./cli, ./session_manager, ./config, ./rwkv, ./logger
import ./orchestrator, ./workspace, ./story, ./bootstrap, ./harness, ./program, ./gpu

type
  ChatOpts = object
    device*: Option[string]
    backend*: Option[RwkvBackendKind]
    lib*: Option[string]
    modelPath*: string
    vocabPath*: string
    bakedStatePath*: string

  ReplContext* = object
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

var
  inbox: Channel[string]
  pendingSteers: seq[string]

# ---------------------------------------------------------------------------
# Background Reader Thread
# ---------------------------------------------------------------------------
proc readerLoop() {.thread.} =
  while true:
    try:
      let line = stdin.readLine()
      inbox.send(line)
      if line.strip() in ["/quit", "/exit"]:
        break
    except EOFError, IOError:
      inbox.send("/quit")
      break

# ---------------------------------------------------------------------------
# Tokenizer (quote-aware)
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

proc flagVal(tokens: seq[string], flag: string): string =
  for i, t in tokens:
    if t == flag and i + 1 < tokens.len: return tokens[i + 1]
  return ""

proc hasFlag(tokens: seq[string], flag: string): bool =
  flag in tokens

# ---------------------------------------------------------------------------
# Lazy Model Bootstrapping
# ---------------------------------------------------------------------------
proc ensureModel(ctx: var ReplContext): bool =
  if ctx.bootstrapped: return true
  let bs = bootstrapSession(ctx.cfg, ctx.cwd)
  for line in bs.lines: echo line
  if not bs.ok:
    echo "[chat] model unavailable; offline commands still work."
    return false
  ctx.bs = bs
  ctx.session = bs.session
  ctx.hasSession = true
  ctx.bootstrapped = true
  return true

# ---------------------------------------------------------------------------
# Unified Agent Turn Loop
# ---------------------------------------------------------------------------
proc chatTurn(ctx: var ReplContext, msg: string): bool =
  if not ensureModel(ctx): return false
  var s = ctx.session
  let temp = ctx.cfg.temperature
  let topP = ctx.cfg.topP
  let maxT = ctx.cfg.maxTokens
  var stream: GenerateStreamFn = nil
  if ctx.bs.generate == nil:
    stream = proc(prompt: string, sink: TokenSink): string =
      s.generateTurnStream(prompt, sink, nil, temp, topP, maxT)

  # Check interrupt callback (RFC 3600 & RFC 2111)
  let interruptCb = proc(): bool =
    while true:
      let (hasData, inputLine) = inbox.tryRecv()
      if not hasData: break
      let trimmed = inputLine.strip()
      if trimmed in ["/interrupt", "/stop", "/abort"]:
        return true
      elif trimmed.startsWith("/steer") or trimmed.startsWith("/queue") or not trimmed.startsWith("/"):
        pendingSteers.add(trimmed)
        echo "\n[chat] Buffered steering: " & trimmed
      else:
        pendingSteers.add(trimmed)
        echo "\n[chat] Buffered command: " & trimmed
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
  var stats = "  (" & $turn.iterations & " step" &
       (if turn.iterations != 1: "s" else: "")
  if turn.aborted:
    stats.add(", aborted")
  stats.add(")")
  echo stats
  return true

# ---------------------------------------------------------------------------
# Command Handlers (Subcommands matching RFC 2110 & RFC 2111)
# ---------------------------------------------------------------------------
proc cmdHelp() =
  echo """nimo chat — Unified Command-Aware Interactive Mode

Conversational Prompts (bare text):
  <text>                      Idle -> send, Busy -> steer

Explicit Verbs (/ prefixed):
  /send   "<text>"            run one human turn (user -> plan -> tool -> answer)
  /steer  "<text>"            a steering/directive turn
  /queue  "<text>"            buffer message (run later with /flush)
  /flush                      flush queued messages as consecutive sends
  /save   <file>              save current session history to JSONL file
  /reset                      reset the active session state
  /quit                       exit interactive session

Workspace:
  /ws status | list | new <name> | switch <path|name>

Session:
  /session new [path] | status

Story Pipeline:
  /story chapter validate <file>
  /story chapter write <path> -p "<premise>" [--skip-validate]
  /story wiki edit <file> -p "<directive>"

Planner:
  /plan "<goal>"              compile and print a plan for the given goal

Backend / Hardware:
  /cuda                       GPU status health check
  /state list                 show the state cache size & count
"""

proc cmdWorkspace(ctx: var ReplContext, tokens: seq[string]): int =
  if tokens.len < 2:
    if ctx.hasWs: echo "[ws] " & ctx.ws.name & " @ " & ctx.ws.path
    else: echo "(no active workspace)"
    echo "usage: /ws status | list | new <name> | switch <path|name>"
    return 0
  case tokens[1]
  of "status":
    if ctx.hasWs: workspaceStatus(ctx.ws)
    else: echo "(no active workspace)"
  of "new":
    let name = if tokens.len > 2: tokens[2] else: now().format("yyyyMMddHHmmss")
    let ws = newWorkspace(name)
    ctx.ws = ws
    ctx.hasWs = true
    echo "[ws] created + active: " & ws.name
  of "switch":
    if tokens.len < 3: echo "usage: /ws switch <path|name>"; return 0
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

proc cmdSession(ctx: var ReplContext, tokens: seq[string]): int =
  if tokens.len < 2:
    echo "usage: /session new [path] | status"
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
    echo "usage: /plan \"<goal>\""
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

proc cmdStateList(ctx: var ReplContext): int =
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

proc cmdStory(ctx: var ReplContext, tokens: seq[string]): int =
  if tokens.len < 2:
    echo "usage: /story chapter validate|write …  |  /story wiki edit …"
    return 0
  case tokens[1]
  of "chapter":
    if tokens.len < 3: echo "usage: /story chapter validate|write"; return 0
    case tokens[2]
    of "validate":
      if tokens.len < 4: echo "usage: /story chapter validate <file>"; return 0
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
        echo "usage: /story chapter write <path> -p \"<premise>\""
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
    if tokens.len < 3: echo "usage: /story wiki edit <file> -p \"<directive>\""; return 0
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
# CLI Options Parser
# ---------------------------------------------------------------------------
proc checkBackendDeviceCompatibility(backend: RwkvBackendKind, device: string): string =
  let dev = device.toLowerAscii()
  case backend
  of bkCuda:
    if not dev.startsWith("gpu") and dev != "cuda":
      return "CUDA backend requires --device gpu-* or 'cuda', got '" & device & "'"
  of bkVulkan:
    if not dev.startsWith("vulkan") and dev != "vulkan":
      return "Vulkan backend requires --device vulkan-* or 'vulkan', got '" & device & "'"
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
# Command Line / Message Dispatcher
# ---------------------------------------------------------------------------
proc handleLine(ctx: var ReplContext, line: string): bool =
  let trimmed = line.strip()
  if trimmed.len == 0: return true

  # Check if explicitly a command
  var cmdLine = trimmed
  let isCommand = cmdLine.startsWith("/")
  if isCommand:
    cmdLine = cmdLine[1 .. ^1].strip()

  let tokens = tokenize(cmdLine)
  if tokens.len == 0: return true

  let cmd = tokens[0].toLowerAscii()

  if isCommand:
    case cmd
    of "help", "?", "h":
      cmdHelp()
    of "quit", "exit":
      echo "Goodbye!"
      if ctx.hasSession and ctx.sessionPath.len > 0:
        ctx.session.saveSession(ctx.sessionPath)
      quit(0)
    of "reset":
      ctx.bootstrapped = false
      ctx.hasSession = false
      ctx.pending = @[]
      echo "[chat] Session reset."
    of "ws", "workspace":
      discard cmdWorkspace(ctx, tokens)
    of "session":
      discard cmdSession(ctx, tokens)
    of "planner", "plan":
      discard cmdPlanner(tokens)
    of "send":
      if tokens.len < 2: echo "Usage: /send \"<prompt>\""
      else: discard chatTurn(ctx, tokens[1])
    of "steer":
      if tokens.len < 2: echo "Usage: /steer \"<prompt>\""
      else: discard chatTurn(ctx, tokens[1])
    of "queue":
      if tokens.len < 2: echo "Usage: /queue \"<prompt>\""
      else:
        ctx.pending.add tokens[1]
        echo "Queued (" & $ctx.pending.len & " pending)"
    of "flush":
      for p in ctx.pending: discard chatTurn(ctx, p)
      ctx.pending = @[]
      echo "(flushed)"
    of "story":
      discard cmdStory(ctx, tokens)
    of "cuda":
      discard cmdCuda()
    of "state":
      if tokens.len > 1 and tokens[1] == "list": discard cmdStateList(ctx)
      else: echo "Usage: /state list"
    of "save":
      if tokens.len < 2: echo "Usage: /save <file>"
      elif ctx.hasSession:
        ctx.session.saveSession(tokens[1])
        echo "Session saved to " & tokens[1]
      else:
        echo "No active session to save."
    else:
      echo "Unknown command: /" & cmd & " (type /help for commands)"
  else:
    # Bare text defaults to send (idle)
    discard chatTurn(ctx, trimmed)
  return true

# ---------------------------------------------------------------------------
# Main Entry Point
# ---------------------------------------------------------------------------
proc main*() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  let opts = parseArgs(args)

  let modelPath = resolveModelPath(opts.modelPath)
  let vocabPath = opts.vocabPath

  logSessionStart("RWKV Chat", modelPath, vocabPath)
  printBanner "RWKV Unified Chat"
  printConfig(modelPath, vocabPath)
  echo "Type /help for command list, /quit to exit."
  echo ""

  # Resolve configuration and backend
  var cfg = loadConfig()
  if opts.backend.isSome:
    cfg.backend = opts.backend.get
    cfg.backendSet = true
  if opts.lib.isSome: cfg.libPath = opts.lib.get

  let backend = selectBackend(cfg)
  echo "[backend] ", backend.name

  if opts.device.isSome:
    let device = opts.device.get
    let compatErr = checkBackendDeviceCompatibility(backend.kind, device)
    if compatErr.len > 0:
      printError compatErr
      quit(1)
    echo "[device] ", device

  var ctx = ReplContext(cfg: cfg, cwd: getCurrentDir())
  let def = getDefaultWorkspace()
  if def.len > 0 and dirExists(def):
    ctx.ws = loadWorkspace(def)
    ctx.hasWs = true

  echo "Active workspace: " & (if ctx.hasWs: ctx.ws.name else: "(none — use /ws new/switch)")
  echo ""

  # Initialize inbox channel and reader thread
  open(inbox)
  var readerThread: Thread[void]
  createThread(readerThread, readerLoop)

  # Interactive turn/command execution loop
  while true:
    # Process any pending steers or queued commands from the background thread first
    while pendingSteers.len > 0:
      let nextLine = pendingSteers[0]
      pendingSteers.delete(0)
      echo "\n[chat] Processing buffered: " & nextLine
      discard handleLine(ctx, nextLine)

    stdout.write(if ctx.hasWs: ctx.ws.name & "> " else: "nimo> ")
    stdout.flushFile()

    # Blocking receive when completely idle
    let line = inbox.recv()
    discard handleLine(ctx, line)

when isMainModule:
  main()
