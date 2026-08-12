## repl.nim — `nimo repl` : the Unified Protocol REPL (RFC 2110)
##
## This is an alias for the unified command-aware interactive chat mode in `src/chat.nim`
## as designed in RFC 2111 to achieve a single-driver design.

import ./chat

when isMainModule:
  chat.main()
