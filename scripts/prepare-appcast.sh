#!/bin/zsh
# Добавляет релиз в ленту обновлений appcast.xml (Sparkle, P-634). Механизм – как в Limitwick.
# Запускать после gh release create, когда на GitHub уже лежит этот самый архив; затем коммит appcast.xml в master.
# Подпись – закрытым ключом EdDSA из Связки ключей (аккаунт seopars-updates). Для проверки на тестовом ключе:
# SEOPARS_SPARKLE_KEY_FILE=<файл с закрытым ключом в base64>.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 2 ]]; then
  echo "Использование: $0 ВЕРСИЯ ПУТЬ_К_ZIP" >&2
  exit 2
fi
VERSION="$1"
ARCHIVE="$2"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "Версия вида 0.5.0" >&2; exit 2; }
[[ -f "$ARCHIVE" ]] || { echo "Нет архива: $ARCHIVE" >&2; exit 2; }
NAME="SEOpars-$VERSION-macos-arm64"
REPO="Peter-Grishechkin/SEOpars"
[[ "$(basename "$ARCHIVE")" == "$NAME.zip" ]] || { echo "Ожидается архив $NAME.zip" >&2; exit 2; }

# Версия внутри архива должна совпасть с той, что объявляем в ленте.
PLIST="$(mktemp -t seopars-plist)"
NOTES="$(mktemp -t seopars-notes)"
trap 'rm -f "$PLIST" "$NOTES"' EXIT
unzip -p "$ARCHIVE" "$NAME/SEOpars.app/Contents/Info.plist" > "$PLIST"
for KEY in CFBundleShortVersionString CFBundleVersion; do
  VALUE="$(/usr/libexec/PlistBuddy -c "Print :$KEY" "$PLIST")"
  [[ "$VALUE" == "$VERSION" ]] || { echo "$KEY в архиве $VALUE, ожидается $VERSION" >&2; exit 1; }
done
/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$PLIST" >/dev/null 2>&1 \
  || { echo "В архиве приложение без ключа обновлений: соберите с SUPublicEDKey" >&2; exit 1; }

# В релизе должен лежать ровно этот архив: то же имя, размер и SHA-256, если GitHub его отдаёт.
LOCAL_SIZE="$(stat -f %z "$ARCHIVE")"
LOCAL_SHA="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"
ASSET="$(gh release view "v$VERSION" --repo "$REPO" --json assets --jq ".assets[] | select(.name == \"$NAME.zip\") | \"\(.size) \(.digest // \"\")\"")"
[[ -n "$ASSET" ]] || { echo "В релизе v$VERSION нет $NAME.zip: сначала gh release create" >&2; exit 1; }
read -r REMOTE_SIZE REMOTE_SHA <<< "$ASSET"
REMOTE_SHA="${REMOTE_SHA#sha256:}"
[[ "$REMOTE_SIZE" == "$LOCAL_SIZE" ]] || { echo "Размер на GitHub $REMOTE_SIZE, у архива $LOCAL_SIZE" >&2; exit 1; }
if [[ -n "$REMOTE_SHA" && "$REMOTE_SHA" != "$LOCAL_SHA" ]]; then
  echo "SHA-256 на GitHub не совпадает с архивом" >&2
  exit 1
fi

# Текст окна обновления – раздел «## Что нового» из описания релиза на GitHub.
gh release view "v$VERSION" --repo "$REPO" --json body --jq .body > "$NOTES"

SIGNER=".build/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$SIGNER" ]] || { echo "Нет $SIGNER: сначала ./scripts/build-app.sh" >&2; exit 1; }
if [[ -n "${SEOPARS_SPARKLE_KEY_FILE:-}" ]]; then
  SIGNATURE="$("$SIGNER" --ed-key-file "$SEOPARS_SPARKLE_KEY_FILE" -p "$ARCHIVE")"
else
  SIGNATURE="$("$SIGNER" --account seopars-updates -p "$ARCHIVE")"
fi

python3 -I - "$VERSION" "$NAME.zip" "$SIGNATURE" "$LOCAL_SIZE" "$NOTES" "$REPO" <<'PY'
import datetime, email.utils, html, os, re, sys, tempfile, xml.etree.ElementTree as ET

def changes_html(body):
    """Раздел «Что нового» из Markdown описания релиза – текстом, без исполнения HTML."""
    lines = body.splitlines()
    heading = re.compile(r'^\s{0,3}(#{1,6})\s+Что нового\s*#*\s*$')
    for index, line in enumerate(lines):
        match = heading.match(line)
        if match:
            level = len(match.group(1))
            break
    else:
        raise SystemExit('В описании релиза нет заголовка «## Что нового»')
    end = re.compile(r'^\s{0,3}#{1,%d}\s+\S' % level)
    section = []
    for line in lines[index + 1:]:
        if end.match(line):
            break
        section.append(line)
    content = '\n'.join(section).strip()
    if not content:
        raise SystemExit('Раздел «Что нового» пуст')
    return '<h2>Что нового</h2><div style="white-space: pre-wrap">' + html.escape(content) + '</div>'

assert changes_html('Вступление\n\n## Что нового\n\n- <b>пункт</b>\n\n## Установка\n\nтекст').endswith('- &lt;b&gt;пункт&lt;/b&gt;</div>')

version, name, signature, length, notes_path, repo = sys.argv[1:]
with open(notes_path, encoding='utf-8') as notes:
    description = changes_html(notes.read())
if not re.fullmatch(r'[A-Za-z0-9+/]{86}==', signature):
    raise SystemExit(f'Неожиданный ответ sign_update: {signature}')

ns = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', ns)
path = 'appcast.xml'
tree = ET.parse(path)
channel = tree.getroot().find('channel')
if channel is None:
    raise SystemExit('В appcast.xml нет channel')
if any(item.findtext(f'{{{ns}}}version') == version for item in channel.findall('item')):
    raise SystemExit(f'Версия {version} уже есть в appcast.xml')
item = ET.Element('item')
ET.SubElement(item, 'title').text = f'SEOpars {version}'
ET.SubElement(item, 'description').text = description
ET.SubElement(item, f'{{{ns}}}version').text = version
ET.SubElement(item, f'{{{ns}}}shortVersionString').text = version
ET.SubElement(item, f'{{{ns}}}minimumSystemVersion').text = '15.0'
ET.SubElement(item, 'pubDate').text = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc))
ET.SubElement(item, 'link').text = f'https://github.com/{repo}/releases/tag/v{version}'
ET.SubElement(item, 'enclosure', {'url': f'https://github.com/{repo}/releases/download/v{version}/{name}',
                                  f'{{{ns}}}edSignature': signature, 'length': length, 'type': 'application/octet-stream'})
# Новый релиз – первым после title.
position = 1 if channel.find('title') is not None else 0
channel.insert(position, item)
ET.indent(tree, space='  ')
fd, tmp = tempfile.mkstemp(prefix='.appcast-', dir='.')
try:
    with os.fdopen(fd, 'wb') as out:
        tree.write(out, encoding='utf-8', xml_declaration=True)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
print(f'В appcast.xml добавлена версия {version}. Закоммитьте его в master и запушьте: пользователи увидят обновление.')
PY
