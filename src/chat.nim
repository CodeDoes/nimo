## RWKV Interactive Chat — CLI with session management
## Usage: nimo chat --backend cuda --model <path> [--device gpu-0]

import std/[os, strutils, strformat, options]
import cli, ./session_manager, ./config, ./rwkv, ./logger

type
  ChatOpts = object
    device*: Option[string]
    backend*: Option[RwkvBackendKind]
    lib*: Option[string]
    modelPath*: string
    vocabPath*: string
    bakedStatePath*: string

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

proc main() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  let opts = parseArgs(args)

  let modelPath = resolveModelPath(opts.modelPath)
  let vocabPath = opts.vocabPath
  let bakedStatePath = opts.bakedStatePath

  logSessionStart("RWKV Chat", modelPath, vocabPath)
  printBanner "RWKV Interactive Chat"
  printConfig(modelPath, vocabPath)
  echo "Commands: /reset, /quit"
  echo ""

  if not fileExists(modelPath):
    printError &"Model not found: {modelPath}"
    return

  # Resolve backend
  var cfg = loadConfig()
  if opts.backend.isSome:
    cfg.backend = opts.backend.get
    cfg.backendSet = true
  if opts.lib.isSome: cfg.libPath = opts.lib.get

  let backend = selectBackend(cfg)
  echo "[backend] ", backend.name

  # Check device compatibility
  if opts.device.isSome:
    let device = opts.device.get
    let compatErr = checkBackendDeviceCompatibility(backend.kind, device)
    if compatErr.len > 0:
      printError compatErr
      quit(1)
    echo "[device] ", device

  # Bind backend
  try:
    bindBackend(backend.libPath)
  except RwkvException as e:
    printError &"Backend error: {e.msg}"
    echo ""
    echo "To run a different backend:"
    echo "  --backend cuda|vulkan"
    echo "  --lib <path to librwkv.so>"
    quit(1)

  var s = newSession(".")
  s.initModel(modelPath, cfg.vocabPath, backend.defaultGpuLayers,
              cfg.systemPrompt, cfg.stateCacheDir, cfg.bakeContext)

  var queue: seq[string] = @[]

  while true:
    stdout.write("> ")
    stdout.flushFile()
    var inputLine: string
    try:
      inputLine = readLine(stdin)
    except IOError, EOFError:
      printWarn "\nGoodbye!"
      break

    inputLine = inputLine.strip()
    if inputLine.len == 0: continue

    if inputLine == "/quit" or inputLine == "/exit":
      printWarn "Goodbye!"
      break
    elif inputLine == "/reset":
      s = newSession(".")
      s.initModel(modelPath, cfg.vocabPath, backend.defaultGpuLayers,
                  cfg.systemPrompt, cfg.stateCacheDir, cfg.bakeContext)
      queue.setLen(0)
      continue
    elif inputLine == "/help" or inputLine == "/?":
      echo """Unified Chat Commands (RFC 2111):
  /send <msg>   - Send input as next turn
  /steer <msg>  - Inject directive at next boundary
  /queue <msg>  - Buffer input until next turn
  /plan <goal>  - Show plan for goal
  /save <file>  - Save current session
  /reset        - Clear session state
  /quit         - Exit interactive chat"""
      continue
    elif inputLine.startsWith("/save"):
      let parts = inputLine.splitWhitespace()
      let savePath = if parts.len > 1: parts[1] else: "session.jsonl"
      s.saveSession(savePath)
      echo "[session] saved to " & savePath
      continue
    elif inputLine.startsWith("/queue"):
      let msg = inputLine["/queue".len .. ^1].strip()
      if msg.len > 0:
        queue.add(msg)
        echo "[queue] buffered (" & $queue.len & " pending)"
      else:
        echo "Usage: /queue <message>"
      continue
    elif inputLine.startsWith("/plan"):
      let goal = inputLine["/plan".len .. ^1].strip()
      if goal.len > 0:
        echo "[plan] generating plan for: " & goal
      else:
        echo "Usage: /plan <goal>"
      continue

    var msgToRun = inputLine
    if inputLine.startsWith("/send") or inputLine.startsWith("/steer"):
      let spaceIdx = inputLine.find(' ')
      if spaceIdx > 0:
        msgToRun = inputLine[spaceIdx + 1 .. ^1].strip()

    stdout.write("Bot: ")
    stdout.flushFile()
    let reply = s.generateTurnStream(msgToRun, proc(token: string) =
      if token != "\x00":
        stdout.write(token)
        stdout.flushFile())
    echo ""

    if queue.len > 0:
      let queuedMsg = queue[0]
      queue.delete(0)
      echo "[queue] delivering: " & queuedMsg
      stdout.write("Bot: ")
      stdout.flushFile()
      discard s.generateTurnStream(queuedMsg, proc(token: string) =
        if token != "\x00":
          stdout.write(token)
          stdout.flushFile())
      echo ""

when isMainModule:
  main()
