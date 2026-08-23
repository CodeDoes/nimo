# NIMO Usage Guide

## Quick Start

```bash
cd ~/dev/nimo
devenv shell
```

## Commands (via devenv)

### Interactive Agent
```bash
devenv shell nimo-harness
```

### Generate Text
```bash
devenv shell nimo-generate -- --prompt "Hello" --max-length 10
```

### Health Check
```bash
devenv shell nimo-doctor
```

### Run Tests
```bash
# L0 (in-process unit) + L1 (CLI integration, scripted model) — fast, offline
devenv shell nimo-test

# L0 only
devenv shell nimo-unit

# L2: real-model smoke (GPU)
devenv shell scripts/smoke_test.sh
```

### Create Plan from Goal
```bash
devenv shell nimo-new "write a poem about roses"
```

### One-shot prompt (user -> agent cycle -> exit)
```bash
# NOTE: `--` separates devenv's own flags from the script's args (devenv uses
# -s/--system itself, so it must come after --)
devenv shell nimo-harness -- -p "write a haiku about AI"

# with a session file (resumes prior turns) + workspace
devenv shell nimo-harness -- -w . -s .nimo/active-session.jsonl -p "write a file called NOTES.md with 20 things to do during summer"
# -> streams the answer, writes NOTES.md, saves the session, exits
```

### Interactive Chat (RFC 2111)
```bash
devenv shell nimo-chat --backend cuda --model models/rwkv7-g1i-2.9b-20260729-ctx16384-q4k.bin
```

In `nimo chat`, you can type messages directly or use commands:
- `/send <text>` — Start a user turn
- `/steer <text>` — Inject a steering directive
- `/queue <text>` — Buffer a message for execution after current turn
- `/plan <goal>` — Compile natural language goal into plan steps
- `/save <path>` — Save active session JSONL
- `/reset` — Reset session state
- `/help` — Display help
- `/quit` — Exit chat

## Example Session

```bash
$ devenv shell nimo-harness

nimo harness — user -> pipeline -> tool call -> answer
Config file: nimo.json
Type /quit to exit, /save <file> to save session.

> hello
Hello! How can I help you?

> my name is Alice
Nice to meet you, Alice!

> what is my name?
Your name is Alice.

> /quit
```

## Tips

- **Fresh cache**: If conversation gets weird, clear cache: `rm -rf .nimo/state-cache`
- **GPU memory**: Only one process can load the model at a time
- **Quick test**: `echo 'hi' | devenv shell nimo-harness`

## Dev Workflow

```bash
# Edit code, then recompile and run
devenv shell nimo-harness
devenv shell nimo-test             # L0 + L1 tests (fast, offline)
devenv shell nimo-generate -- --prompt "Hello"
```

## Git Tags

```bash
# Revert to baseline
git checkout v0.9.0

# See all tags
git tag -l
```
