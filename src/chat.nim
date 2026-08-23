## RWKV Interactive Chat — Unified command-aware CLI (RFC 2111)
## Usage: nimo chat [--backend cuda|vulkan] [--model <path>] [--vocab <path>] [--device <dev>] [-w <workspace>] [-s <session>]

import std/[os, strutils, strformat, options, json, times, terminal]
import ./cli, ./session_manager, ./config, ./rwkv, ./logger, ./bootstrap, ./harness, ./orchestrator, ./program

type
  ChatOpts = object
    device*: Option[string]
    backend*: Option[RwkvBackendKind]
    lib*: Option[string]
    modelPath*: string
    vocabPath*: string
    bakedStatePath*: string
    workspace*: string
    sessionFile*: string

var inputChan: Channel[string]

proc stdinReaderThread() {.thread.} =
  while true:
    try:
      let line = stdin.readLine()
      inputChan.send(line)
    except EOFError, IOError:
      inputChan.send("/quit")
      break

proc checkBackendDeviceCompatibility(backend: RwkvBackendKind, device: string): string =
  let dev = device.toLowerAscii()
  case backend
  of bkCuda:
    if not dev.startsWith("gpu") and dev != "cuda":
      return &"CUDA backend requires --device gpu-* or 'cuda', got '{device}'"
  of bkVulkan:
    if not dev.startsWith("vulkan") and dev != "vulkan":
      return &"Vulkan backend requires --device vulkan-* or 'vulkan', got '{device}'"
  return ""

proc printHelp() =
  echo """nimo chat — Unified Command-Aware Interactive Chat (RFC 2111)

Commands:
  /send <text>      Start a new user turn (default when idle)
  /steer <text>     Inject directive between steps (default when busy)
  /queue <text>     Buffer message until current turn finishes
  /plan <goal>      Compile natural language goal into plan DSL steps
  /save <path>      Save active session JSONL to file
  /reset            Reset session
  /help             Show this help message
  /quit, /exit      Exit chat
"""

proc parseArgs(args: seq[string]): ChatOpts =
  var i = 0
  var opts = ChatOpts(
    modelPath: DefaultModelPath,
    vocabPath: DefaultVocabPath
  )

  while i < args.len:
    let arg = args[i]
    if arg == "--help" or arg == "-h":
      printHelp()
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
    elif (arg == "-w" or arg == "--workspace") and i + 1 < args.len:
      inc i
      opts.workspace = args[i]
    elif (arg == "-s" or arg == "--session") and i + 1 < args.len:
      inc i
      opts.sessionFile = args[i]
    elif arg == "--model" and i + 1 < args.len:
      inc i
      opts.modelPath = args[i]
    elif arg == "--vocab" and i + 1 < args.len:
      inc i
      opts.vocabPath = args[i]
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

proc main() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  let opts = parseArgs(args)

  var cfg = loadConfig()
  if opts.backend.isSome:
    cfg.backend = opts.backend.get
    cfg.backendSet = true
  if opts.lib.isSome: cfg.libPath = opts.lib.get
  if opts.modelPath != DefaultModelPath: cfg.modelPath = opts.modelPath
  if opts.vocabPath != DefaultVocabPath: cfg.vocabPath = opts.vocabPath

  var workdir = getCurrentDir()
  if opts.workspace.len > 0:
    if not dirExists(opts.workspace):
      createDir(opts.workspace)
    workdir = opts.workspace
    setCurrentDir(workdir)

  logSessionStart("RWKV Unified Chat", cfg.modelPath, cfg.vocabPath)
  printBanner "RWKV Unified Interactive Chat (RFC 2111)"
  printConfig(cfg.modelPath, cfg.vocabPath)
  echo "Type /help for available commands, /quit to exit."
  echo ""

  let bs = bootstrapSession(cfg, workdir)
  for line in bs.lines:
    echo line
  if not bs.ok:
    return

  if opts.device.isSome:
    let device = opts.device.get
    let compatErr = checkBackendDeviceCompatibility(cfg.backend, device)
    if compatErr.len > 0:
      printError compatErr
      quit(1)
    echo "[device] ", device

  var s = bs.session
  if opts.sessionFile.len > 0 and fileExists(opts.sessionFile):
    discard s.loadSession(opts.sessionFile)

  inputChan.open()
  var readerThread: Thread[void]
  createThread(readerThread, stdinReaderThread)

  var queueMsgs = newSeq[string]()

  proc executeSend(msg: string) =
    let t0 = cpuTime()
    stdout.write("Bot: ")
    stdout.flushFile()

    var stream: GenerateStreamFn = nil
    if bs.generate == nil:
      stream = proc(prompt: string, tokenSink: TokenSink): string =
        s.generateTurnStream(prompt, tokenSink, nil, DefaultTemp, DefaultTopP, cfg.maxTokens)

    let turn = runHarnessTurn(s, msg, generate = bs.generate,
      maxTokens = cfg.maxTokens,
      sink = proc(t: string) =
        stdout.write(t)
        stdout.flushFile(),
      generateStream = stream)

    let elapsed = cpuTime() - t0
    echo ""
    if turn.finalText.len == 0:
      echo "[nimo] No final answer produced."

    var stats = "  (" & $turn.iterations & " steps"
    if turn.aborted:
      stats.add(", aborted")
    stats.add(", " & elapsed.formatFloat(ffDecimal, 1) & "s)")
    setForegroundColor(fgYellow, true)
    echo stats
    setForegroundColor(fgDefault)

    if opts.sessionFile.len > 0:
      s.saveSession(opts.sessionFile)

  while true:
    stdout.write("> ")
    stdout.flushFile()

    let rawInput = inputChan.recv()
    let inputLine = rawInput.strip()
    if inputLine.len == 0: continue

    if inputLine == "/quit" or inputLine == "/exit":
      if opts.sessionFile.len > 0:
        s.saveSession(opts.sessionFile)
      printWarn "Goodbye!"
      break
    elif inputLine == "/help":
      printHelp()
      continue
    elif inputLine == "/reset":
      s = bs.session
      echo "[chat] Session reset."
      continue
    elif inputLine.startsWith("/save"):
      let parts = inputLine.splitWhitespace()
      if parts.len > 1:
        s.saveSession(parts[1])
        echo "[chat] Session saved to " & parts[1]
      else:
        echo "Usage: /save <path>"
      continue
    elif inputLine.startsWith("/plan"):
      let goal = inputLine["/plan".len .. ^1].strip()
      if goal.len == 0:
        echo "Usage: /plan <goal>"
        continue
      let p = interpret(goal)
      echo "[plan] Goal: " & p.goal
      echo "[plan] ID: " & p.id
      for i, step in p.steps:
        echo "  " & $i & ". [" & $step.kind & "] " & step.name
      discard s.addPlan(planToJson(p))
      continue
    elif inputLine.startsWith("/queue"):
      let msg = inputLine["/queue".len .. ^1].strip()
      if msg.len > 0:
        queueMsgs.add(msg)
        echo "[queue] Buffered message (" & $queueMsgs.len & " pending)"
      else:
        echo "Usage: /queue <text>"
      continue
    elif inputLine.startsWith("/steer"):
      let msg = inputLine["/steer".len .. ^1].strip()
      if msg.len > 0:
        executeSend("[steer] " & msg)
      else:
        echo "Usage: /steer <text>"
      continue
    elif inputLine.startsWith("/send"):
      let msg = inputLine["/send".len .. ^1].strip()
      if msg.len > 0:
        executeSend(msg)
      else:
        echo "Usage: /send <text>"
      continue
    else:
      # Bare input line -> /send when idle
      executeSend(inputLine)

    # Process queued messages
    while queueMsgs.len > 0:
      let nextMsg = queueMsgs[0]
      queueMsgs.delete(0)
      echo "[queue] Delivering: " & nextMsg
      executeSend(nextMsg)

when isMainModule:
  main()
