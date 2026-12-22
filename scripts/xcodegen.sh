#!/bin/bash
# use the same xcodegen release in local builds and CI
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=2.49.1
SHA256=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
TOOLS="$ROOT/build/tools"
DEST="$TOOLS/xcodegen-$VERSION"
BIN="$DEST/bin/xcodegen"

if [ ! -x "$BIN" ]; then
    mkdir -p "$TOOLS"
    TMP="$(mktemp -d "$TOOLS/.xcodegen.XXXXXX")"
    trap 'rm -rf "$TMP"' EXIT
    curl -fsSL --retry 3 "https://github.com/yonaskolb/XcodeGen/releases/download/$VERSION/xcodegen.zip" -o "$TMP/xcodegen.zip"
    printf '%s  %s\n' "$SHA256" "$TMP/xcodegen.zip" | shasum -a 256 -c -
    unzip -q "$TMP/xcodegen.zip" -d "$TMP"
    test -x "$TMP/xcodegen/bin/xcodegen"
    test -d "$TMP/xcodegen/share/xcodegen/SettingPresets"
    if [ ! -e "$DEST" ]; then
        mv "$TMP/xcodegen" "$DEST"
    fi
    rm -rf "$TMP"
    trap - EXIT
fi

cd "$ROOT"
exec "$BIN" "$@"
