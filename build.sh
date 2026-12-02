#!/bin/bash
# iPhone Fotók – fordítás és .app csomag készítése.
# Használat:  ./build.sh            → build/iPhone Fotók.app
#             ./build.sh install    → ugyanez, majd másolás az /Applications mappába
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="iPhone Fotók"
EXE="iPhoneFotok"
BUILD="build"
APP="$BUILD/$APP_NAME.app"
ARCH="$(uname -m)"
MIN_OS="15.0"

mkdir -p "$BUILD/obj" "$BUILD/ModuleCache"
export CLANG_MODULE_CACHE_PATH="$PWD/$BUILD/ModuleCache"

echo "▸ C rész (SQLite VFS)…"
xcrun clang -c -O2 -arch "$ARCH" -mmacosx-version-min="$MIN_OS" Sources/afcvfs.c -o "$BUILD/obj/afcvfs.o"

echo "▸ Swift rész…"
xcrun swiftc -O -swift-version 5 -parse-as-library \
    -target "$ARCH-apple-macos$MIN_OS" \
    -module-cache-path "$PWD/$BUILD/ModuleCache" \
    -import-objc-header Sources/Bridging.h \
    Sources/*.swift "$BUILD/obj/afcvfs.o" \
    -lsqlite3 -framework ImageCaptureCore \
    -o "$BUILD/$EXE"

# Ikon: a Resources/AppIcon-1024.png-ből (ezt a Resources/make-icon.swift rajzolja) .icns készül.
if [ -f Resources/AppIcon-1024.png ] && [ ! Resources/AppIcon.icns -nt Resources/AppIcon-1024.png ]; then
    echo "▸ Ikon…"
    ICONSET="$BUILD/AppIcon.iconset"
    rm -rf "$ICONSET"; mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -z $sz $sz Resources/AppIcon-1024.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
        sips -z $((sz*2)) $((sz*2)) Resources/AppIcon-1024.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi

echo "▸ Alkalmazáscsomag…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/$EXE" "$APP/Contents/MacOS/$EXE"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Aláírás: ha van "Apple Development" (személyes) tanúsítvány, azzal – így a macOS az
# engedélyeket (pl. külső meghajtó elérése) újrafordítás után is megjegyzi. Felülírható:
#   SIGN_IDENTITY="Apple Development: ..." ./build.sh      (vagy SIGN_IDENTITY=- az ad-hochoz)
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | awk '{print $2}')}"
IDENTITY="${IDENTITY:--}"
if codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
    [ "$IDENTITY" = "-" ] && echo "  (ad-hoc aláírás)" || echo "  aláírva: $(codesign -dvv "$APP" 2>&1 | grep -m1 '^Authority=' | cut -d= -f2)"
else
    echo "  (figyelem: az aláírás nem sikerült, ad-hoc aláírással próbálom)"
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi

echo "✓ Kész: $APP"

if [ "${1:-}" = "install" ]; then
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP" "/Applications/"
    echo "✓ Telepítve: /Applications/$APP_NAME.app"
fi
