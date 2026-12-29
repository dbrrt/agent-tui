#!/usr/bin/env bash
# Bumps the version in build.zig.zon and docs/index.mdx, and prints it.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: bump-version.sh <patch|minor|major|X.Y.Z>

Updates the version in build.zig.zon and docs/index.mdx, and prints the new
version.
USAGE
}

fail() {
    echo "bump-version.sh: $*" >&2
    exit 1
}

replace() {
    local file="$1" old="$2" new="$3" tmp
    tmp="$(mktemp "${file}.XXXXXX")"
    if awk -v old="$old" -v new="$new" '
        {
            pos = index($0, old)
            if (pos > 0 && !done) {
                $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old))
                done = 1
            }
            print
        }
        END { if (!done) exit 1 }
    ' "$file" > "$tmp"; then
        mv "$tmp" "$file"
    else
        rm -f "$tmp"
        return 1
    fi
}

case "${1:-}" in
    -h | --help) usage; exit ;;
    "") usage >&2; exit 2 ;;
esac
if [ "$#" -ne 1 ]; then
    usage >&2
    exit 2
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
zon="$repo/build.zig.zon"
current="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$zon")"
semver='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
if [[ ! "$current" =~ $semver ]]; then
    fail "could not read version from $zon"
fi

case "$1" in
    patch | minor | major)
        base="${current%%-*}"
        IFS=. read -r major minor patch <<< "$base"
        case "$1" in
            patch) next="$major.$minor.$((10#$patch + 1))" ;;
            minor) next="$major.$((10#$minor + 1)).0" ;;
            major) next="$((10#$major + 1)).0.0" ;;
        esac
        ;;
    *)
        if [[ ! "$1" =~ $semver ]]; then
            fail "invalid version '$1' (expected patch, minor, major, or X.Y.Z)"
        fi
        next="$1"
        ;;
esac

if [ "$next" = "$current" ]; then
    fail "version is already $current"
fi

replace "$zon" ".version = \"${current}\"," ".version = \"${next}\"," ||
    fail "could not update $zon"

docs="$repo/docs/index.mdx"
if [ -f "$docs" ]; then
    docs_version="$(sed -n 's/.*agent-tui is at version \([^ ]*\)\..*/\1/p' "$docs")"
    if [ -n "$docs_version" ] && [ "$docs_version" != "$next" ]; then
        replace "$docs" "agent-tui is at version ${docs_version}." "agent-tui is at version ${next}." ||
            fail "could not update $docs"
    fi
fi

printf '%s\n' "$next"
