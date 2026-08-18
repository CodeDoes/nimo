# NOTES.md — Developer Notes & Observations

## Build and Compiler Status
- All source modules build cleanly with zero compiler warnings or hints.
- `std/sha1` deprecation warnings are scoped using `{.push warning[Deprecated]: off.}` and `{.pop.}`.
- `nimble unit` runs 102/102 offline unit tests deterministically.

## Execution
- `bin/nimo` is the recommended repository binary wrapper; it uses `joinQuoted` to safely pass quoted options (e.g. `--prompt "Say OK."`) down to subcommands.
- Real-vs-stub model generation is decided dynamically at runtime via `bootstrapSession` in `src/bootstrap.nim`.
