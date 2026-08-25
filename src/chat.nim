## RWKV Interactive Chat — Unified command-aware interactive driver (RFC 2111)
## Usage: nimo chat [--backend cuda] [--model <path>]

import std/[os]
import ./repl

when isMainModule:
  var args = newSeq[string]()
  for i in 1 .. paramCount():
    args.add(paramStr(i))
  runReplSession(args)
