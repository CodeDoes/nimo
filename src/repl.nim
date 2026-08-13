## repl.nim — `nimo repl` : delegate to Unified Chat (RFC 2111)
##
## Imports and delegates directly to the unified command-aware interactive
## chat mode in `src/chat.nim` to align with the RFC 2111 single-driver design.

import ./chat

when isMainModule:
  chat.main()
