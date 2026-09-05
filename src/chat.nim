## RWKV Interactive Chat — CLI with session management (RFC 2111)
## Usage: nimo chat [--backend cuda|vulkan] [--device gpu-0] [--lib PATH] [--model PATH]

import std/[os, strutils]
import ./config, ./rwkv, ./repl

proc parseArgs(args: seq[string]): (NimoConfig, string) =
  var cfg = loadConfig()
  var modelPathOverride = ""
  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg == "--help" or arg == "-h":
      echo """nimo chat [OPTIONS] [MODEL]

Backend selection:
  --backend CUDA|VULKAN   choose backend
  --lib PATH              explicit librwkv.so (overrides --backend)

Model:
  MODEL                   model file path

Examples:
  nimo chat --backend cuda --model ./models/model-q4k.bin
"""
      quit(0)
    elif arg == "--backend" and i + 1 < args.len:
      inc i
      let s = args[i].strip().toLowerAscii()
      if s == "cuda": cfg.backend = bkCuda; cfg.backendSet = true
      elif s == "vulkan": cfg.backend = bkVulkan; cfg.backendSet = true
      else:
        echo "Error: unknown backend '" & s & "' (expected cuda|vulkan)"
        quit(1)
    elif arg == "--lib" and i + 1 < args.len:
      inc i
      cfg.libPath = args[i]
    elif arg == "--model" and i + 1 < args.len:
      inc i
      cfg.modelPath = args[i]
    elif arg.startsWith("--"):
      echo "Error: unknown option '" & arg & "'"
      quit(1)
    else:
      if modelPathOverride.len == 0:
        modelPathOverride = arg
      else:
        echo "Error: unexpected positional argument '" & arg & "'"
        quit(1)
    inc i

  if modelPathOverride.len > 0:
    cfg.modelPath = modelPathOverride

  return (cfg, getCurrentDir())

proc main() =
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  let (cfg, cwd) = parseArgs(args)
  runReplSession(cfg, cwd)

when isMainModule:
  main()
