#!/bin/bash
# Build a double-clickable MouseMe Helper.app (universal Mach-O) and zip it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
DIST="$ROOT/dist"
# Build outside Desktop/iCloud — FileProvider xattrs break codesign.
WORK="$(mktemp -d /tmp/mouseme-helper-build.XXXXXX)"
APP="$WORK/MouseMe Helper.app"
BIN="$APP/Contents/MacOS/MouseMe Helper"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SRC="$ROOT/MouseMeHelper.swift"

rm -rf "$DIST"
mkdir -p "$DIST" "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"

build_one() {
  local arch="$1"
  local out="$2"
  xcrun swiftc -parse-as-library -O \
    -target "${arch}-apple-macos13" \
    -sdk "$SDK" \
    -framework AppKit \
    -framework Network \
    -framework CoreGraphics \
    -framework ApplicationServices \
    -framework CoreImage \
    -o "$out" \
    "$SRC"
}

ARM="$WORK/helper-arm64"
X86="$WORK/helper-x86_64"
build_one arm64 "$ARM"
if build_one x86_64 "$X86"; then
  lipo -create "$ARM" "$X86" -output "$BIN"
  rm -f "$ARM" "$X86"
else
  echo "x86_64 build skipped; shipping arm64 only" >&2
  mv "$ARM" "$BIN"
fi
chmod +x "$BIN"
xattr -cr "$APP" 2>/dev/null || true
dot_clean -m "$APP" 2>/dev/null || true
xattr -cr "$APP" 2>/dev/null || true

# Ad-hoc sign so macOS treats it as an application (Developer ID/notarize later).
codesign --force --deep --sign - --timestamp=none "$APP"

# Finder-friendly zip: .app + open-first note, no AppleDouble junk.
export COPYFILE_DISABLE=1
STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto --norsrc "$APP" "$STAGE/MouseMe Helper.app"
cp "$ROOT/OPEN-ME-FIRST.txt" "$STAGE/OPEN-ME-FIRST.txt"
ditto -c -k --norsrc "$STAGE" "$DIST/MouseMe-Helper-macOS.zip"
ditto --norsrc "$APP" "$DIST/MouseMe Helper.app"
rm -rf "$WORK"
ls -lh "$DIST/MouseMe-Helper-macOS.zip"
file "$DIST/MouseMe Helper.app/Contents/MacOS/MouseMe Helper"
