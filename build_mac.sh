#!/bin/sh
# Build SnowDesk.app (a normal macOS app bundle) from source.
# Needs Xcode Command Line Tools (clang++ + Cocoa/Carbon/CoreGraphics frameworks).
set -e
cd "$(dirname "$0")"

APP="SnowDesk.app"
CONTENTS="$APP/Contents"
BIN="$CONTENTS/MacOS/SnowDesk"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

clang++ -O2 -std=c++17 -mmacosx-version-min=10.13 -fobjc-arc \
  -Wall -Wextra -Wno-deprecated-declarations \
  src/mac/main_mac.mm src/sim.cpp -o "$BIN" \
  -framework Cocoa -framework ApplicationServices -framework Carbon -framework CoreGraphics

# Turn the existing Windows snow.ico into a macOS .icns (Finder / app icon).
TMP=$(mktemp -d "${TMPDIR:-/tmp}/snowdesk-icon.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
sips -s format png src/snow.ico --out "$TMP/base.png" >/dev/null
ICONSET="$TMP/SnowDesk.iconset"
mkdir -p "$ICONSET"
for spec in 16:1 16:2 32:1 32:2 128:1 128:2 256:1 256:2 512:1 512:2; do
    size=${spec%%:*}
    scale=${spec##*:}
    px=$((size * scale))
    if [ "$scale" = "2" ]; then
        name="icon_${size}x${size}@2x.png"
    else
        name="icon_${size}x${size}.png"
    fi
    sips -z "$px" "$px" "$TMP/base.png" --out "$ICONSET/$name" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/SnowDesk.icns"

cp src/mac/Info.plist "$CONTENTS/Info.plist"
/usr/bin/plutil -lint "$CONTENTS/Info.plist" >/dev/null
if ! codesign --force --deep --sign - "$APP" >/dev/null 2>&1; then
  echo "warning: ad-hoc codesign failed" >&2
fi

echo "Built $APP"
ls -ld "$APP" "$BIN" "$CONTENTS/Resources/SnowDesk.icns"
