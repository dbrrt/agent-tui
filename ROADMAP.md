# Roadmap

The next 50 waves of work. A wave is one pull request, or a few, that is useful by itself and leaves `main` ready to release. The order is a proposal: what is broken comes first, then what the later waves build on. "After" names the waves that have to be done before.

Every wave ends with tests, updated pages in `docs/`, and a line less in [Limits](docs/limits.mdx) where it removes one.

## Next: 0.2.0

What came after 0.1.0, which is the models of all providers in one list, a context size for each model, and the waves with a ✓. Before the release, the tests have to pass on macOS in CI.

After that come 5, 8 and 4, so that nothing in the first ten fails without saying why.

## 1 to 10: Reliable everywhere

| Wave | What | Done when | After |
| --- | --- | --- | --- |
| 1 | ✓ Fix `search` on macOS. Its `grep` takes `--exclude-dir=.?*` to mean `./src` too, so every subdirectory is skipped | "listing and searching" passes on macOS | |
| 2 | ✓ Run the tests on macOS in CI, not only a build | A pull request cannot break either system | 1 |
| 3 | ✓ Repeat requests that fail because of rate limits or overload, after the time the provider asks for | The status line counts down, and `esc` stops the wait | |
| 4 | Recover when the connection breaks in the middle of a reply | What was written is kept, and the work can go on | 3 |
| 5 | Make `ctrl-c` say what the next press does, also in lists and questions | The hint to quit shows wherever the key works | |
| 6 | Test the real binary in a pseudo-terminal: keys, resize, suspend, quit | It runs in CI with both kinds of key codes | 2 |
| 7 | ✓ Write files through a temporary file and a rename, and keep their permissions | A crash never leaves half a file | |
| 8 | Notice that a file has changed since the model read it | An edit based on old text is refused with a reason | |
| 9 | Fuzz what comes from outside: replies, MCP messages, saved conversations, `keys.json` | The fuzz tests run in CI for a fixed time | 2 |
| 10 | Split `app.zig` into input, pickers, the loop and drawing | No behavior changes, and the tests pass as they are | 6 |

## 11 to 20: Better tools

| Wave | What | Done when | After |
| --- | --- | --- | --- |
| 11 | Honor `.gitignore` in `list_files` and `search` | Generated files stay out without a fixed list of names | 1 |
| 12 | Search in Zig instead of with `grep`, with context lines and a file pattern | Results are the same on Linux and macOS | 11 |
| 13 | Several edits to one file in one call | One diff, one question, and all or nothing | 8 |
| 14 | Show the output of a command while it runs | A long test run can be followed | 10 |
| 15 | Commands in the background, which the model can read from and stop | A dev server can run while the work goes on | 14 |
| 16 | Run calls that only read at the same time | Several reads in one reply no longer wait for each other | 10 |
| 17 | Keep long results in a file that the model can read in parts | Nothing after 16 KB is lost | |
| 18 | Fetch a web page as text, with a question per host | Documentation can be read without `curl` | |
| 19 | Read images, for models that can see | A screenshot in the project can be looked at | |
| 20 | A task list that the model keeps up to date | The steps and their state show above the input | 10 |

## 21 to 30: Safety and undo

| Wave | What | Done when | After |
| --- | --- | --- | --- |
| 21 | Remember the files as they were before each message | A snapshot exists for each change by an edit tool | 7 |
| 22 | `/undo` to go back to before a message | Files and conversation return together, and later edits by hand are not overwritten | 21 |
| 23 | `/diff` with all changes of this conversation | It shows each file, and can be scrolled | 21 |
| 24 | Accept or reject single parts of a diff | The model is told what was left out | 13 |
| 25 | Permission rules in a file, such as `zig build *` | Rules of a project count only after you allow them | |
| 26 | Split shell commands before matching rules | `a && b` needs a yes for both, and what cannot be parsed asks | 25 |
| 27 | A sandbox for commands on Linux | Writing outside of the project and the network can be turned off | 26 |
| 28 | The same sandbox on macOS | The same settings have the same effect | 27 |
| 29 | Keep secrets out of requests: ask before reading `.env`, keys and the like | It asks even though the file is in the project | 25 |
| 30 | API keys in the keychain of the system | `settings.json` holds no key where there is a keychain | |

## 31 to 40: Models, context and MCP

| Wave | What | Done when | After |
| --- | --- | --- | --- |
| 31 | Any address that speaks the OpenAI protocol, such as llama.cpp, vLLM or LM Studio | It is set in `/settings` like the others | |
| 32 | Open `/settings` while the model works, as `/model` already can | A key can be added, and the next request goes to the new provider | 10 |
| 33 | Type to filter long lists, such as models and conversations | Any model is found in a few keys | 10 |
| 34 | Tokens and cost of a conversation | `/usage` shows both, and says when a price is not known | |
| 35 | Prompt caching where a provider has to be told about it | `/usage` shows the cached part | 34 |
| 36 | Drop old results before making a summary | Long work needs fewer summaries | 17 |
| 37 | `/context` to see what fills the context | Instructions, tools, results and text add up to the total | 34 |
| 38 | MCP servers behind a URL | A server with a token in its header works | |
| 39 | Sign in to MCP servers with OAuth | The browser opens, and the token is renewed | 38, 30 |
| 40 | Resources and prompts of MCP servers | Prompts show up as commands after `/` | 38 |

## 41 to 50: Bigger work, and version 1.0

| Wave | What | Done when | After |
| --- | --- | --- | --- |
| 41 | `@` to put a file into a message, with completion | The model gets it without a call | 11, 33 |
| 42 | Own commands from Markdown files | `/review` can come from the project or from you | |
| 43 | Instructions in subdirectories, read again when they change | No restart after editing `AGENTS.md` | |
| 44 | Run without the screen: `agent-tui -p "…"`, with JSON if asked | It works in scripts and CI, and does nothing that needs a yes | 10, 25 |
| 45 | Hooks: your commands before and after a tool | A formatter runs after each edit | 25 |
| 46 | Subagents with a context of their own, at first only for reading | The main conversation gets just the answer | 16, 36 |
| 47 | Subagents that change files, each in its own git worktree | You see one diff before anything is merged | 46, 23 |
| 48 | Branch, search, rename, export and delete conversations | `/resume` offers all of it | 33 |
| 49 | Themes, a light one included, and screenshots made by a script | `just screenshots` makes all images of the README again | 6 |
| 50 | Version 1.0: Homebrew and other packages, formats that stay readable, a changelog | It installs with one command, and data from 0.1.0 still opens | all |

## Where to stop and look

- **After 10:** release. Is there anything left that fails without saying why?
- **After 20:** let the same tasks be done by a small local model and a large hosted one. Tools that only help one of them may not be worth their context.
- **After 30:** have someone else look at the permissions and the sandbox before the docs recommend auto mode for more than containers.
- **After 40:** order the last ten again by what people ask for in the [issues](https://github.com/dbrrt/agent-tui/issues).
