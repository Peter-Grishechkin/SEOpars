#!/bin/zsh
# Тесты. Путь к плагину макросов Swift Testing нужен старым Command Line Tools: они его не находили.
# С Xcode и с CLT со Swift 6.4.2 тесты проходят и без него (проверено 2026-12-09).
set -e
cd "$(dirname "$0")/.."
source scripts/sdk.sh
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing "$@"
