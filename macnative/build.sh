#!/bin/zsh
# Build without installing. Default is an independent, locally signed source build.
set -eu
setopt pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
CHANNEL=open
OUT="${1:-$HOME/Library/Caches/PaperReader-Open/$(date +%Y%m%d-%H%M%S)}"
SCRATCH="${READER_BUILD_DIR:-$HOME/Library/Caches/PaperReader-Open-build}"
VERSION=1.4.0
BUILD=163
REV="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo source)"
TITLE="文献阅读器 Open"
ID="io.github.alpsiyh.paperreader.mac"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
APP="$OUT/$TITLE.app"
ARCHIVE="$OUT/ReaderMac-$VERSION-$BUILD-$CHANNEL.zip"
[[ ! -e "$APP" && ! -e "$ARCHIVE" ]] || { echo "目标已存在。请选择新的构建目录。"; exit 1; }
swift build --build-system native -debug-info-format none --package-path "$HERE" --scratch-path "$SCRATCH" -c release -j 5
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Fonts" "$APP/Contents/Resources/zh-Hans.lproj"
cp "$SCRATCH/release/PaperReaderMac" "$APP/Contents/MacOS/"
# The existing SI master includes the macOS transparent margin. iPhone uses
# the matching full-bleed export, masked by iOS at installation.
iconSource="$ROOT/ios/Design/AppIcon-SI.png"
iconset="$OUT/PaperReader.iconset"
mkdir "$iconset"
for points in 16 32 128 256 512; do
    /usr/bin/sips -z "$points" "$points" "$iconSource" --out "$iconset/icon_${points}x${points}.png" >/dev/null
    /usr/bin/sips -z "$((points * 2))" "$((points * 2))" "$iconSource" --out "$iconset/icon_${points}x${points}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$HERE"/Fonts/*.otf "$APP/Contents/Resources/Fonts/"
cp "$HERE/ReaderGuide.txt" "$APP/Contents/Resources/"
INFO="$APP/Contents/Info.plist"
cat > "$INFO" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$TITLE</string>
<key>CFBundleDisplayName</key><string>$TITLE</string>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleExecutable</key><string>PaperReaderMac</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>ReaderChannel</key><string>$CHANNEL</string>
<key>ReaderCommit</key><string>$REV</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>仅在你启动语音输入时录制问题，用于转写。</string>
</dict></plist>
PLIST
cp "$ROOT"/ThirdParty/*.txt "$APP/Contents/Resources/Fonts/"
codesign --force --sign - --timestamp=none "$APP"
plutil -lint "$INFO"
codesign --verify --deep --strict "$APP"
[[ -z "$(find "$APP" -type f \( -iname '*.py' -o -iname '*.js' -o -iname '*.html' -o -iname '*.db' -o -name '.env' -o -name 'python*' \) -print -quit)" ]] || exit 1
"$APP/Contents/MacOS/PaperReaderMac" --verify-install
ditto -c -k --keepParent "$APP" "$ARCHIVE"
(cd "$OUT"; shasum -a 256 "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256")
echo "$ARCHIVE"
