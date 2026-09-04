# NIMO Developer Notes & Observations

## Recent Improvements
- **Multi-turn State Stability**: Resolved the turn 3+ repetition loop in `src/session_manager.nim` by stripping trailing stop sequences (via `stripStopSequence` in `src/sampling.nim`) and evaluating end-of-turn newline boundaries conditionally instead of appending redundant `\n\n` tokens into the RNN state on every turn.
- **CLI Argument Routing**: Fixed handling of leading `--` separators in `src/nimo.nim` and `nico.nimble` tasks. Commands like `nimble run nimo -- generate ...` or `nimo -- planner "..."` now work seamlessly without unknown command errors.
- **On-demand Subcommand Compilation**: `src/nimo.nim` auto-builds missing subcommand binaries via `ensureBinary` when invoked.
- **Compiler Hygiene**: Suppressed deprecated `sha1` warnings using scoped pragmas across cache modules (`src/model_cache.nim`, `src/rwkv/state/cache.nim`, `src/rwkv/quant/cache.nim`), resolved unused procedure hints with `{.used.}`, and fixed `writeStep` default parameter value warnings.

## Follow-ups / Next Steps
- RFC 2111 implementation: Continue unifying `chat` + `repl` into a single command-aware interactive interface (`/send`, `/steer`, `/queue`, `/plan`).
- Offline test suite remains 102/102 green (`nimble unit`).
