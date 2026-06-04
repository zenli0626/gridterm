#!/bin/zsh
# Build GridTerm.app — compiles the Swift source and assembles an ad-hoc-signed
# menu-bar app bundle. Re-run any time you edit Sources/main.swift.
set -e
cd "$(dirname "$0")"

APP="GridTerm.app"
BIN="$APP/Contents/MacOS/GridTerm"

echo "→ compiling…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O Sources/main.swift -o "$BIN" \
    -framework AppKit -framework Carbon

cp Info.plist "$APP/Contents/Info.plist"

echo "→ ad-hoc signing…"
codesign --force --deep --sign - "$APP"

echo "✓ built $APP"
echo "  launch:   open $APP"
echo "  install:  cp -R $APP /Applications/"
