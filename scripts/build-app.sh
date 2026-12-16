#!/bin/zsh
# Собирает build/SEOpars.app из SwiftPM-пакета (Xcode не нужен).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk.sh
swift build -c release --product SEOpars
swift build -c release --product seopars-cli
BIN="$(swift build -c release --show-bin-path)"
APP="build/SEOpars.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/SEOpars" "$APP/Contents/MacOS/SEOpars"
# Sparkle (P-634): ditto сохраняет симлинки и подпись фреймворка.
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$BIN/seopars-cli" build/seopars-cli
# Ресурсы зависимостей (если появятся)
for b in "$BIN"/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
VERSION="0.5.1"
# Публичный ключ EdDSA для обновлений; закрытый – в Связке ключей, аккаунт seopars-updates (AGENTS.md, «Релизы»).
# Пустой ключ (SEOPARS_SPARKLE_PUBLIC_KEY="") – приложение собирается без ленты обновлений и пункта «Проверить обновления…».
SPARKLE_PUBLIC_KEY="${SEOPARS_SPARKLE_PUBLIC_KEY-hFagCBCMGMXJTHwjOJk3tK8dJKvP30jZucWXq7dGOZM=}"
FEED_URL="${SEOPARS_FEED_URL:-https://raw.githubusercontent.com/Peter-Grishechkin/SEOpars/master/appcast.xml}"
UPDATES=""
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  UPDATES="  <key>SUFeedURL</key><string>${FEED_URL}</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_KEY}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.petergrish.seopars</string>
  <key>CFBundleName</key><string>SEOpars</string>
  <key>CFBundleDisplayName</key><string>SEOpars</string>
  <key>CFBundleExecutable</key><string>SEOpars</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
${UPDATES}
</dict>
</plist>
PLIST
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
echo "Готово: $PWD/$APP"
