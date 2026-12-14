#!/bin/zsh
# Build Kompresin.app (Universal macOS 14+), pasang ke /Applications, dan kemas ke build/Kompresin-macOS.dmg.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cd "${0:A:h}"
APP=build/Kompresin.app
DMG=build/Kompresin-macOS.dmg
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -parse-as-library -swift-version 5 -O -target arm64-apple-macosx14.0 \
  Sources/*.swift -o build/Kompresin-arm64
swiftc -parse-as-library -swift-version 5 -O -target x86_64-apple-macosx14.0 \
  Sources/*.swift -o build/Kompresin-x86_64
lipo -create build/Kompresin-arm64 build/Kompresin-x86_64 -output "$APP/Contents/MacOS/Kompresin"
rm -f build/Kompresin-arm64 build/Kompresin-x86_64

# ikon
ICONSET=build/AppIcon.iconset; mkdir -p "$ICONSET"
swift make_icon.swift build/icon.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# ffmpeg & ffprobe portabel (jika tersedia di vendor/bin)
if [[ -x vendor/bin/ffmpeg && -x vendor/bin/ffprobe ]]; then
  mkdir -p "$APP/Contents/Resources/bin"
  cp vendor/bin/ffmpeg "$APP/Contents/Resources/bin/ffmpeg"
  cp vendor/bin/ffprobe "$APP/Contents/Resources/bin/ffprobe"
  chmod 755 "$APP/Contents/Resources/bin/ffmpeg" "$APP/Contents/Resources/bin/ffprobe"
  # Ghostscript (khusus chip Apple) untuk PDF; gs mencari pustakanya di ../lib
  cp vendor/bin/gs vendor/bin/GHOSTSCRIPT-LICENSE.txt "$APP/Contents/Resources/bin/"
  cp -R vendor/lib "$APP/Contents/Resources/lib"
  [[ -f vendor/bin/FFMPEG-LICENSE.txt ]] && cp vendor/bin/FFMPEG-LICENSE.txt "$APP/Contents/Resources/bin/"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Kompresin</string>
  <key>CFBundleDisplayName</key><string>Kompresin</string>
  <key>CFBundleIdentifier</key><string>id.henggajaya.kompresin</string>
  <key>CFBundleExecutable</key><string>Kompresin</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>File atau folder</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.item</string><string>public.folder</string></array>
  </dict></array>
</dict></plist>
PLIST

xattr -cr "$APP"
if [[ -d "$APP/Contents/Resources/bin" ]]; then
  codesign --force -s - "$APP/Contents/Resources/bin/ffmpeg" "$APP/Contents/Resources/bin/ffprobe" \
    "$APP"/Contents/Resources/lib/*.dylib "$APP/Contents/Resources/bin/gs"
fi
codesign --force --deep -s - "$APP"
codesign --verify --deep --strict "$APP"

DEST=/Applications; [ -w $DEST ] || { DEST=$HOME/Applications; mkdir -p $DEST; }
rm -rf "$DEST/Kompresin.app" && cp -R "$APP" "$DEST/"
echo "Terpasang: $DEST/Kompresin.app"

# Kemas installer .dmg untuk dibagikan ke pengguna Mac lain
DMG_ROOT=build/dmg-root
mkdir -p "$DMG_ROOT"
cp -R "$APP" "$DMG_ROOT/"
ln -s /Applications "$DMG_ROOT/Applications"
cat > "$DMG_ROOT/Cara Pasang & Buka.txt" <<'GUIDE'
Cara Memasang & Membuka Kompresin di Mac Lain
==============================================

1. Seret ikon "Kompresin" ke folder "Applications" di sebelahnya.
2. Buka Kompresin dari Launchpad atau folder Applications.

Jika muncul peringatan keamanan macOS ("Apple tidak dapat memverifikasi..."):
- Klik "Selesai" (Done).
- Buka Pengaturan Sistem (System Settings) -> Privasi & Keamanan (Privacy & Security).
- Gulir ke bawah, lalu klik "Tetap Buka" (Open Anyway) pada bagian Kompresin.
- Atau klik kanan ikon Kompresin di Applications -> pilih "Buka" (Open).

Catatan: Aplikasi ini bekerja sepenuhnya di Mac Anda (offline) tanpa mengunggah file ke server mana pun.
GUIDE

hdiutil create -volname "Kompresin" -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$DMG_ROOT"
hdiutil verify "$DMG" >/dev/null
echo "Installer DMG siap dibagikan: $DMG"
