# Выбор SDK для Mac без Xcode, с одними Command Line Tools. В SDK macOS 27 @State в SwiftUI – макрос,
# а плагина SwiftUIMacros в CLT нет (проверено 2026-12-09, CLT со Swift 6.4.2 и SDK 27.2), поэтому
# собираем с последним SDK 26.x, где @State – обёртка свойства. С Xcode ничего не подменяется.
if [[ -z "${SDKROOT:-}" ]] && ! xcode-select -p 2>/dev/null | grep -q Xcode.app; then
  CLT_SDKS=/Library/Developer/CommandLineTools/SDKs
  SDK26=$(ls -d "$CLT_SDKS"/MacOSX26*.sdk 2>/dev/null | sort -V | tail -1)
  if [[ -n "$SDK26" ]]; then export SDKROOT="$SDK26"; fi
fi
