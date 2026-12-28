# agent-tui

[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/agent-tui/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/agent-tui/actions/workflows/ci.yml)

A coding agent in your terminal, for models that run on your own machine. In the spirit of Claude Code, written in Zig with [zigtui](https://github.com/dbrrt/zigtui).

```
 > Write a hello script

 ✻ Thought for 1s (ctrl+o to show)

 ● Write hello.py
     @@ -0,0 +1,4 @@
       1 +def greet(name):
       2 +    return f"Hello {name}"
       3 +
       4 +print(greet("Zig"))

 ╭──────────────────────────────────────────────────────────────────╮
 │ Make this change?                                                │
 │ ❯ 1. Yes                                                         │
 │   2. Yes, and accept all edits in this project (shift+tab)       │
 │   3. No, and say what to do instead (esc)                        │
 ╰──────────────────────────────────────────────────────────────────╯
```

## Install

Needs Zig 0.16.0 and [Ollama](https://ollama.com), with a model that can call tools.

```shell
git clone https://github.com/dbrrt/agent-tui.git
cd agent-tui
zig build -Doptimize=ReleaseSafe
./zig-out/bin/agent-tui
```

Zig 0.17 cannot build it yet. With [proto](https://moonrepo.dev/proto), `proto install` in the repository gets the right version.

It works on the directory you start it in, and is tested on Linux. It also builds for macOS.

## Usage

```shell
agent-tui                           # The first model that Ollama lists
agent-tui --model qwen3             # Or $AGENT_TUI_MODEL
agent-tui --host 127.0.0.1:11434    # Or $OLLAMA_HOST
agent-tui --context 65536           # 32768 tokens by default
```

### With the model on another machine

```shell
scripts/remote.sh mac-mini.local                 # Any host that ssh knows
scripts/remote.sh me@192.168.1.10 --model qwen3  # The rest goes to agent-tui
```

It opens an SSH tunnel to Ollama on that machine, starts the TUI in the current directory, and closes the tunnel at the end. Nothing has to be opened to the network, which matters because Ollama has no password.

With `$AGENT_TUI_REMOTE` set to the host, `scripts/remote.sh` is enough. In this repository, `just dev-remote` builds first and also reads it from a `.env` file:

```shell
echo 'AGENT_TUI_REMOTE=mac-mini.local' > .env
just dev-remote
```

### Keys

| Key | Action |
| --- | --- |
| `enter` | Send. While the model works, the message waits for its turn |
| `alt-enter`, or `\` and `enter` | New line |
| `esc` | Stop the model |
| `shift-tab` | Ask before edits, accept edits, or plan only |
| `ctrl-o` | Show thoughts and whole results |
| `alt-t` | Thinking on or off |
| `up`, `down` | Earlier messages |
| `ctrl-c` twice | Quit |

Type `/` for the commands: `/model`, `/think`, `/compact`, `/clear`, `/init`, `/copy`, `/help` and `/exit`.

Instructions for the model go in an `AGENTS.md` in the project. Without one, `CLAUDE.md` is read.

When the context is four fifths full, the conversation is replaced with a summary and the work goes on.

## What it may do

| | |
| --- | --- |
| Read, list and search files in the project | Without asking |
| Change files in the project | Asks and shows the diff, unless you accept edits |
| Anything outside of the project, or in `.git` | Asks |
| Shell commands | Asks every time, unless you allowed exactly the same one before |

Links that lead out of the project count as outside. There is no sandbox: a command you approve can do whatever you can.

## Not there yet

- Conversations are not saved.
- Only Ollama's own API is supported.
- No MCP, no subagents, and one call at a time.

## Development

`just dev` builds and starts it, `just test` runs the tests, and `just` lists the rest.
