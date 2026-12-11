#!/usr/bin/env bash
# Build cue-mac.app with swiftc (no Xcode project needed).
#   ./build.sh          build cue-mac.app next to this script
#   ./build.sh test     run the headless self-tests
#   ./build.sh install  build, then copy to ~/Applications
# Set CODESIGN_IDENTITY to a certificate name for a stable signature (see README).
set -euo pipefail
cd "$(dirname "$0")"

APP="cue-mac.app"
OUT=".build"
mkdir -p "$OUT"

case "${1:-build}" in
test)
    swiftc -swift-version 5 -module-name CueSelfTest \
        Sources/Logic.swift Sources/CuedClient.swift Tests/main.swift -o "$OUT/selftest"
    "$OUT/selftest"
    ;;
build | install)
    swiftc -O -swift-version 5 -module-name CueMac \
        -target "$(uname -m)-apple-macosx13.0" \
        Sources/*.swift -o "$OUT/cue-mac"

    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS"
    cp "$OUT/cue-mac" "$APP/Contents/MacOS/cue-mac"
    cp Info.plist "$APP/Contents/Info.plist"
    plutil -lint "$APP/Contents/Info.plist" >/dev/null
    # The Accessibility grant is tied to the signature (see README). Use the local
    # "cue-mac local signing" certificate if it exists, else ad-hoc (grant resets on each build).
    IDENTITY="${CODESIGN_IDENTITY:-}"
    if [[ -z "$IDENTITY" ]]; then
        if security find-identity -v -p codesigning | grep -q '"cue-mac local signing"'; then
            IDENTITY="cue-mac local signing"
        else
            IDENTITY="-"
        fi
    fi
    codesign --force --sign "$IDENTITY" --identifier dev.cue.cue-mac "$APP"
    echo "built $PWD/$APP"

    if [[ "${1:-}" == "install" ]]; then
        mkdir -p "$HOME/Applications"
        rm -rf "$HOME/Applications/$APP"
        cp -R "$APP" "$HOME/Applications/$APP"
        echo "installed ~/Applications/$APP"
    fi
    ;;
*)
    echo "usage: $0 [build|test|install]" >&2
    exit 2
    ;;
esac
