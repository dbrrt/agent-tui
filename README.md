# agent-tui

[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/agent-tui/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/agent-tui/actions/workflows/ci.yml)

A coding agent in your terminal, for models that run on your own machine. In the spirit of Claude Code, written in Zig with [zigtui](https://github.com/dbrrt/zigtui).

<img src="assets/thinking.png" alt="The model working out a fix and deciding to run the tests first, shown as it is written"/>

It works with thinking models: `ctrl-o` shows the thoughts as they come in, and `alt-t` turns thinking on or off. This is Bonsai 2 27B, running on a Mac mini.

Nothing changes before you have seen the diff:

<img src="assets/edit.png" alt="A diff, and the question whether to make this change"/>

<details>
<summary>The answer, after running the tests</summary>

<img src="assets/answer.png" alt="The tests pass, and the model explains the three problems it fixed"/>

</details>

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
agent-tui --continue                # Go on with the last conversation here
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
| Drag with the mouse | Mark text in the conversation or the input |
| `alt-c` | Copy what is marked, or the last answer |
| `ctrl-v` | Paste |
| `ctrl-c` | Copy what is marked. Otherwise stop, or quit if pressed twice |

They can be [changed](docs/keys.mdx#change-the-keys) in `~/.config/agent-tui/keys.json`.

Type `/` for the commands: `/resume`, `/model`, `/think`, `/mcp`, `/compact`, `/clear`, `/init`, `/copy`, `/help` and `/exit`.

Instructions for the model go in an `AGENTS.md` in the project. Without one, `CLAUDE.md` is read.

When the context is four fifths full, the conversation is replaced with a summary and the work goes on.

### Conversations

They are saved as they go. `agent-tui --continue` opens the last one of the directory, and `/resume` lists all of them. `/clear` starts a new one and keeps the old.

They are in `~/.local/state/agent-tui/conversations`, or below `$XDG_STATE_HOME`, readable only by you. They hold everything the model saw, including the contents of files, and stay until you delete them. If two terminals continue the same conversation, the last one to write wins.

### MCP servers

Servers that run as a program can add tools. They go in `.mcp.json` in the project, or in `~/.config/agent-tui/mcp.json` for all projects:

```json
{
  "mcpServers": {
    "github": {
      "command": "npx",
      "args": ["-y", "some-mcp-server"],
      "env": { "TOKEN": "${GITHUB_TOKEN}" }
    }
  }
}
```

`${NAME}` and `${NAME:-default}` are filled in from the environment. `/mcp` shows the servers, and starts and stops them. What they write to their error output is in `~/.local/state/agent-tui/logs`.

A server from `.mcp.json` does not start until you allow it in `/mcp`, and again whenever its entry changes. The definitions of the tools take up context, so a small model does better with few of them.

## What it may do

| | |
| --- | --- |
| Read, list and search files in the project | Without asking |
| Change files in the project | Asks and shows the diff, unless you accept edits |
| Anything outside of the project, or in `.git` | Asks |
| Shell commands | Asks every time, unless you allowed exactly the same one before |
| Tools of MCP servers | Asks, unless you allowed that tool before. Not in plan mode |

Links that lead out of the project count as outside. There is no sandbox: a command you approve can do whatever you can, and so can an MCP server. What you allowed is forgotten when you quit, except which servers may start.

## Not there yet

- Only Ollama's own API is supported.
- MCP servers behind a URL, and anything of MCP other than tools.
- No subagents, and one call at a time.

## Development

The [documentation](https://dbrrt.github.io/agent-tui/) is in `docs/`, built with [OpenMint](https://github.com/dbrrt/openmint). `omint dev docs` shows it locally.

`just dev` builds and starts it, `just test` runs the tests, and `just` lists the rest.
