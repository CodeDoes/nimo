## RWKV Interactive Chat — CLI with session management (RFC 2111)
## Usage: nimo chat [--backend cuda|vulkan] [--model <path>] [MODEL]

import std/[os]
import ./config, ./repl, ./rwkv

proc main() =
  var cfg = loadConfig()
  var i = 1
  while i <= paramCount():
    let arg = paramStr(i)
    if arg == "--backend" and i < paramCount():
      inc i
      try:
        cfg.backend = parseBackendKind(paramStr(i))
        cfg.backendSet = true
      except ValueError:
        echo "Error: unknown backend '" & paramStr(i) & "' (expected cuda|vulkan)"
        quit(1)
    elif arg == "--model" and i < paramCount():
      inc i
      cfg.modelPath = paramStr(i)
    elif arg == "--vocab" and i < paramCount():
      inc i
      cfg.vocabPath = paramStr(i)
    elif arg in ["--help", "-h"]:
      echo """nimo chat [OPTIONS] [MODEL]

Unified command-aware interactive chat (RFC 2111).

Options:
  --backend CUDA|VULKAN   Choose backend
  --model PATH            Model file path
  --vocab PATH            Vocab file path
  --help, -h              Show this help
"""
      quit(0)
    elif not arg.startsWith("-"):
      cfg.modelPath = arg
    else:
      echo "Error: unknown option '" & arg & "'"
      quit(1)
    inc i

  runReplSession(cfg, getCurrentDir())

when isMainModule:
  main()
