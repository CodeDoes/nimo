# NIMO - AI Harness for RWKV Inference

Deterministic harness wrapping non-deterministic LLM inference. Sessions follow JSONL message-tree format.

## Quick Start

```bash
# Enter dev environment
devenv shell

# Build
nimble build

# Run the interactive agent (multi-turn conversation)
./bin/nimo harness

# Generate text
./bin/nimo generate --prompt "Hello"

# Health check
./bin/nimo doctor

# Run tests
./bin/nimo unit
```

### First-time setup

```bash
# Clone and enter dev environment
git clone <repo>
cd nimo
devenv shell

# Build binaries
nimble build

# Verify GPU is working
./bin/nimo doctor

# Try the harness
./bin/nimo harness
```

### Using `nimo` without `./bin/` prefix

The quick start uses `./bin/nimo` — that works from inside the repo. To use
plain `nimo` from any directory, pick one:

```bash
# Option A: add this repo's bin/ to your PATH (add to ~/.bashrc / ~/.zshrc)
export PATH="$PATH:/path/to/nimo/bin"

# Option B: symlink into an existing bin dir that's already on PATH
ln -s /path/to/nimo/bin/nimo ~/.local/bin/nimo   # (make sure ~/.local/bin is on PATH)
```

`bin/nimo` is a wrapper that finds the repo, sets the library path, and runs
`build/nimo`. Verify with: `nimo --help`.

## Features

| Feature | Status | Command |
|---------|--------|---------|
| Quantize | ✓ | `nimo quantize` |
| Generate (CUDA/Vulkan) | ✓ | `nimo generate --backend cuda` |
| Evals | ✓ (103/103) | `nimo unit` |
| Workspace | ✓ | `nimo workspace create/use/list` |
| Sessions | ✓ | Built into harness |
| Session Branching | ✓ | `session_branch.*` |
| Pipeline | ✓ | `run_pipeline` tool |
| Report | ✓ | `report.*` |
| System Instructions | ✓ | `system_instructions.*` |
| State Baking | ✓ | `nimo bake` |
| Unified Chat & DSL | ✓ (RFC 2111) | `nimo chat` (/send, /steer, /queue, /plan, /save, /reset) |
| Unified Protocol REPL | ✓ (RFC 2110) | `nimo repl` (send/queue/steer, planner, ws, session, story, cuda, state) |
| Quant Cache | ✓ | Auto via config |
| State Cache | ✓ | Auto via config |
| Context+State Cache | ✓ | `context_state_cache.*` |
| .nimo/ Folder | ✓ | Auto-created |
| Chapter Creation | ✓ | `story.createChapter` |
| Chapter Validation | ✓ | `story.validateChapter` |
| Critique Pipeline | ✓ | `story.critiqueChapter` |
| Wiki Pages | ✓ | `workspace.createWikiEntry` |
| Character State | ✓ | `memory.rememberCharacter` |
| Story Outline | ✓ | `story.generateOutline` |
| Summarize | ✓ | `story.summarizeChapter` |
| Extract Data | ✓ | `pipeline.extractStep` |
| Take Note | ✓ | Part of pipeline |
| FIAAS | ✓ | `fiaas.search` |
| Memory | ✓ | `memory.*` |

## Unified Chat (RFC 2111)

`nimo chat` provides a command-aware interactive interface with thread-safe input handling and mid-generation steering:

```
nimo chat
> hello!
Bot: Hello! How can I help you today?
> /plan a story about a lighthouse keeper
[plan] Goal: a story about a lighthouse keeper
[plan] ID: plan_20260823
  0. [skGenerate] (generate-outline)
  1. [skExtract] (extract-characters)
  2. [skReport] (report-status)
> /save my-session.jsonl
[chat] Session saved to my-session.jsonl
> /quit
```

Supported commands in chat: `/send`, `/steer`, `/queue`, `/plan`, `/save`, `/reset`, `/help`, `/quit`.

## The REPL (RFC 2110)

`nimo repl` gives you the small deterministic operations the chat composes —
the two surfaces share the same session / turn machinery.

```
nimo repl
nimo> ws new lighthouse-novel
nimo> session new
nimo> planner "a story about a lighthouse keeper"
nimo> send "Open the book. What does the keeper see first?"
nimo> story chapter validate chapters/ch1.md
nimo> quit
```

Every model-touching command (send/steer, story write, wiki edit) loads the
model once via the same `bootstrapSession` seam the harness uses and runs each
turn through the harness's own `runHarnessTurn` — there is no second backend
path. Offline commands (ws/planner/session/story-validate/cuda status) need no
GPU.

## Architecture

```
User (CLI/TUI)
    ↓
Harness (nimo)
    ├── Session Manager (message tree)
    ├── Tool Dispatcher (pipeline, bash)
    ├── Context Window Manager
    ├── Checkpoint/Resume
    └── Workload Config (chat/story)
    ↓
Model (RWKV-7)
    ├── CUDA Backend (~105ms/token)
    └── Vulkan Backend
```

## Model

- **Primary**: `models/rwkv7-g1i-2.9b-20260729-ctx16384-q4k.bin` (2.2 GB, Q4_K)
- **Source**: `models/rwkv7-g1i-2.9b-20260729-ctx16384-f16.bin` (5.9 GB, FP16)
- **GPU**: NVIDIA GeForce RTX 2050 (4 GB VRAM)

## Workload Modes

| Mode | Temp | Context | Tools |
|------|------|---------|-------|
| Chat | 0.0-0.3 | Aggressive pruning | Full |
| Story | 0.7-1.0 | Global continuity | Memory retrieval |
| Pipeline | 0.5-0.7 | Step-by-step | File I/O |

## Commands

```bash
# Core
nimo generate --backend cuda --model <path> --prompt "text"
nimo chat --backend cuda <model>
nimo quantize <input> <format> <output>
nimo unit

# Workspace
nimo workspace create <name>
nimo workspace use <name>
nimo workspace list
nimo workspace status

# Story
nimo story generate <premise> --workspace <name>
nimo story validate <chapter> --workspace <name>
nimo story critique <chapter> --workspace <name>

# Harness
nimo harness
```

## Validation

```bash
# Run all tests
./scripts/e2e_demo.sh

# Run evals
nimo unit  # 103/103 passed

# Test CUDA
nimo generate --backend cuda --model models/*.q4k.bin --prompt "Test" --max-length 10
# Output: Generated 10 tokens in ~2s (200ms/token)
```

## Plans

All plans in `plan/` are complete:
- 0001-0003: CUDA validation
- 0004: Workspace management
- 0005: Story pipeline
- 0006: Session branching
- 0007: Memory system
- 0008-0010: Documentation and future work

## Git History

```bash
git log --oneline  # 111+ commits
```

## License

MIT
