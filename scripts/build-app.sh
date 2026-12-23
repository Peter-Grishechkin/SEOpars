#!/bin/zsh
# Собирает build/SEOpars.app из SwiftPM-пакета (Xcode не нужен).
# ./scripts/build-app.sh dev – сборка для проверки: build/SEOpars Dev.app со своим bundle id и настройками,
# без обновлений Sparkle (иначе лента предложила бы заменить её релизом), в версии – дата и коммит сборки.
# Ставится рядом с релизным SEOpars; обходы у них общие (~/Library/Application Support/SEOpars/Crawls).
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-}"
[[ -z $MODE || $MODE == dev ]] || { echo "Неизвестный режим: $MODE (есть только dev)" >&2; exit 1; }
source scripts/sdk.sh
swift build -c release --product SEOpars
swift build -c release --product seopars-cli
BIN="$(swift build -c release --show-bin-path)"
VERSION="0.16.0"
NAME="SEOpars"
BUNDLE_ID="local.petergrish.seopars"
SHORT_VERSION="$VERSION"
if [[ $MODE == dev ]]; then
  NAME="SEOpars Dev"
  BUNDLE_ID="local.petergrish.seopars.dev"
  DIRTY=""; [[ -n "$(git status --porcelain)" ]] && DIRTY=" + незакоммиченные правки"
  SHORT_VERSION="$VERSION-dev $(date +%Y-%m-%d\ %H:%M), $(git rev-parse --short HEAD)$DIRTY"
  SEOPARS_SPARKLE_PUBLIC_KEY=""
fi
APP="build/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/SEOpars" "$APP/Contents/MacOS/SEOpars"
# Sparkle (P-634): ditto сохраняет симлинки и подпись фреймворка.
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$BIN/seopars-cli" build/seopars-cli
# Иконка лежит в Git готовой; перерисовать – scripts/make-icon.swift.
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Ресурсы зависимостей (если появятся)
for b in "$BIN"/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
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
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>${NAME}</string>
  <key>CFBundleDisplayName</key><string>${NAME}</string>
  <key>CFBundleExecutable</key><string>SEOpars</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${SHORT_VERSION}</string>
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
