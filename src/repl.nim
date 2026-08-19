## repl.nim — `nimo repl` : Unified Protocol REPL (RFC 2110 / RFC 2111)
##
## Alias / entry point that invokes the unified command-aware interactive chat driver.

import ./chat, ./config, std/[os]

when isMainModule:
  var cfg = loadConfig()
  var i = 1
  while i <= paramCount():
    let a = paramStr(i)
    if a == "--backend" and i < paramCount():
      inc i
      try:
        cfg.backend = parseBackendKind(paramStr(i))
        cfg.backendSet = true
      except ValueError:
        echo "Error: unknown backend '" & paramStr(i) & "' (cuda|vulkan)"
        quit(1)
    elif a in ["--help", "-h"]:
      cmdHelp()
      quit(0)
    else:
      echo "unknown option: " & a
      quit(1)
    inc i

  runUnifiedChat(cfg, "nimo> ")
  quit(0)
