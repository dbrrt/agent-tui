# AGENT_TUI_REMOTE, for dev-remote
set dotenv-load

default:
    @just --list

# Start the TUI: just dev --model qwen3
[positional-arguments]
dev *args:
    zig build run -- "$@"

# Start the TUI with the Ollama of another machine: just dev-remote mac-mini.local
[positional-arguments]
[no-cd]
dev-remote *args: release
    "{{justfile_directory()}}/scripts/remote.sh" "$@"

# Run the test suite
test:
    zig build test --summary all

# Build an optimized binary into zig-out/bin
release:
    zig build -Doptimize=ReleaseSafe

# Format all sources in place
fmt:
    zig fmt build.zig build.zig.zon src

# Check formatting without modifying files
fmt-check:
    zig fmt --check build.zig build.zig.zon src
