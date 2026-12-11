#!/usr/bin/env bash
# Build cue-apple (needs macOS 26 or later with Apple Intelligence).
#   ./build.sh           build to .build/cue-apple
#   ./build.sh install   build, then copy to ~/.local/bin/cue-apple
#   ./build.sh test      build, then run a smoke test with the real model
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
swiftc -O -swift-version 5 -module-name CueApple \
    -target "$(uname -m)-apple-macosx26.0" main.swift -o .build/cue-apple
echo "built $PWD/.build/cue-apple"

case "${1:-build}" in
build) ;;
install)
    mkdir -p "$HOME/.local/bin"
    cp .build/cue-apple "$HOME/.local/bin/cue-apple"
    echo "installed ~/.local/bin/cue-apple"
    ;;
test)
    out=$(printf '%s\n\n%s\n' \
        'Output exactly one JSON object and nothing else: {"definition": string}. definition: one short plain English sentence.' \
        '<target_term>idempotent</target_term>' | .build/cue-apple)
    echo "$out"
    echo "$out" | grep -q '"definition"' && echo "smoke test passed" || { echo "smoke test FAILED"; exit 1; }
    ;;
*) echo "usage: $0 [build|install|test]" >&2; exit 2 ;;
esac
