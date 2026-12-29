# agent-tui

[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/agent-tui/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/agent-tui/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/github/actions/workflow/status/dbrrt/agent-tui/site.yml?branch=main&label=docs)](https://dbrrt.github.io/agent-tui/)
[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)

A coding agent in your terminal, in the spirit of Claude Code. The model runs on your own machine with [Ollama](https://ollama.com), or at Anthropic, OpenAI, Google and 21 other providers with an API key. Written in Zig with [zigtui](https://github.com/dbrrt/zigtui).

**[Documentation](https://dbrrt.github.io/agent-tui/)** · [Quickstart](https://dbrrt.github.io/agent-tui/quickstart) · [Keys and commands](https://dbrrt.github.io/agent-tui/keys) · [Limits](https://dbrrt.github.io/agent-tui/limits) · [Roadmap](ROADMAP.md)

<img src="assets/edit.png" alt="A diff, and the question whether to make this change"/>

- **You decide.** It shows the diff before it changes a file, and asks before it runs a command, until you turn that off with `shift-tab`. [Permissions](https://dbrrt.github.io/agent-tui/permissions)
- **Commands in a sandbox.** On Linux they only write to the project, and only reach the domains you allow. [Sandbox](https://dbrrt.github.io/agent-tui/sandbox)
- **Claude Code inside.** Choose it in `/settings` and it does the work with the login it has, in the sandbox, while you stay in this program. [Claude Code](https://dbrrt.github.io/agent-tui/claude-code)
- **Any of 25 providers.** Ollama, Anthropic, OpenAI, Google, xAI, Mistral, DeepSeek, OpenRouter, Groq and more, chosen in `/settings`. `/model` changes the model, even while it works. [Providers](https://dbrrt.github.io/agent-tui/providers)
- **Thoughts on show.** `ctrl-o` shows what a thinking model thinks, as it comes in.
- **Conversations are kept.** Go on with an earlier one at any time. [Conversations](https://dbrrt.github.io/agent-tui/conversations)
- **More tools.** Add MCP servers that run as a program. [MCP servers](https://dbrrt.github.io/agent-tui/mcp)
- **A bigger computer.** Use the Ollama of another machine through SSH. [Another machine](https://dbrrt.github.io/agent-tui/remote)

<details>
<summary>More screenshots</summary>

Bonsai 2 27B, running on a Mac mini, works out a fix:

<img src="assets/thinking.png" alt="The model going through the failed tests, shown as it is written"/>

It asks before it runs a command:

<img src="assets/permission.png" alt="The question whether to run the tests, with four answers"/>

The answer, after running the tests:

<img src="assets/answer.png" alt="The tests pass, and the model explains what was wrong"/>

In plan mode it changes nothing:

<img src="assets/plan.png" alt="A plan for adding sales tax, with plan mode shown below the input"/>

Another model can take over in the middle of the work:

<img src="assets/models.png" alt="The list of models, open while the model writes and a message waits"/>

`/resume` goes on with an earlier conversation:

<img src="assets/resume.png" alt="The conversations of this directory, with their age and first message"/>

`/mcp` starts and stops MCP servers:

<img src="assets/mcp.png" alt="Two servers that run, and one of the project that is not allowed yet"/>

`/settings` chooses the provider:

<img src="assets/settings.png" alt="The list of providers, with Ollama in use and the others in need of an API key"/>

Everything else is behind a slash:

<img src="assets/commands.png" alt="The commands that show after typing a slash"/>

</details>

## Install

You need either Ollama with a model that can call tools or an API key. This installs the [latest release](https://github.com/dbrrt/agent-tui/releases/latest) for Linux or macOS:

```shell
version=$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/dbrrt/agent-tui/releases/latest | sed 's|.*/v||')
target=$(uname -sm | sed 's/Darwin \(.*\)/\1-macos/; s/Linux \(.*\)/\1-linux/; s/arm64/aarch64/')
name="agent-tui-$version-$target"
curl -fsSLO "https://github.com/dbrrt/agent-tui/releases/download/v$version/$name.tar.gz"
tar -xzf "$name.tar.gz"
mkdir -p ~/.local/bin
install -m 755 "$name/agent-tui" ~/.local/bin/agent-tui
```

`~/.local/bin` has to be on your `PATH`. The [quickstart](https://dbrrt.github.io/agent-tui/quickstart) shows how to check the download.

To build it yourself, you need [Zig 0.16.0](https://ziglang.org/download/):

```shell
git clone https://github.com/dbrrt/agent-tui.git
cd agent-tui
zig build -Doptimize=ReleaseSafe
install -Dm755 zig-out/bin/agent-tui ~/.local/bin/agent-tui
```

It is tested on Linux and also builds for macOS. Zig 0.17 cannot build it yet.

On Linux, install `bubblewrap` too. It is what the sandbox is made with.

## Use

Start it in your project:

```shell
agent-tui               # With the provider and model you used last, or Ollama
agent-tui --continue    # Go on with the last conversation here
agent-tui --help        # All options
```

Type what you want, or `/` for the commands. `/settings` sets an API key, `/model` chooses the model, and `?` shows the keys.

> [!WARNING]
> On macOS there is no sandbox yet: a command that you approve can do whatever you can. With a provider other than Ollama, what the model reads is sent to that company.

## Development

With [just](https://just.systems):

```shell
just dev     # Build and start it
just test    # Run the tests
just fmt     # Format the sources
```

The documentation is in `docs/`, built with [OpenMint](https://github.com/dbrrt/openmint) and published to GitHub Pages from `main`. `omint dev docs` shows it locally.

To release, run the Release workflow on `main` (choosing `patch`, `minor`, `major`, or an exact version):

```shell
gh workflow run release.yml -f bump=minor
```

GitHub Actions bumps the version in `build.zig.zon` and `docs/index.mdx`, runs the tests, tags `main`, and publishes a release with binaries for Linux and macOS. You can also bump locally with `scripts/bump-version.sh` and push a `vX.Y.Z` tag.
