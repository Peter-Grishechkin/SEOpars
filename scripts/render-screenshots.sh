#!/bin/bash
# Пересобирает картинки для README (docs/images) из настоящего приложения.
# Поднимает демо-сайт scripts/screenshots/demo_site.py, запускает копию SEOpars
# с отдельным bundle id и временной папкой данных (ваши обходы не видны и не
# меняются), обходит сайт и снимает окно в светлой и тёмной теме.
#
# Нужны разрешения «Запись экрана» и «Универсальный доступ» для терминала,
# из которого запущен скрипт. Во время съёмки (1–2 минуты) окно SEOpars
# выходит на передний план: мышь и клавиатуру не трогать, в другие
# приложения не переключаться, иначе macOS не отдаст окну фокус.
#
# Запуск: ./scripts/render-screenshots.sh
#   OUT=папка — снять в другое место, MODES=dark — снять только одну тему.
# bash, а не zsh: в zsh ловушка EXIT не срабатывает при ошибке внутри функции,
# и копия приложения с демо-сайтом остались бы запущенными.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
PORT=18991
OUT=${OUT:-$ROOT/docs/images}
BUNDLE=local.seopars.screenshots
WIN_W=1440  # уже – колонки «Зона» и «Вес» обрезаны (P-735)
WIN_H=800
WORK=$(mktemp -d -t seopars-shots)
APP=""
SITE=""

cleanup() {
  pkill -f "$WORK/SEOpars.app/Contents/MacOS/SEOpars" 2>/dev/null || true
  [[ -n $SITE ]] && kill "$SITE" 2>/dev/null || true
  defaults delete $BUNDLE >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$BUNDLE.plist"  # defaults delete оставляет пустой файл
  rm -rf "$WORK"
}
trap cleanup EXIT

[[ -d build/SEOpars.app ]] || ./scripts/build-app.sh
source scripts/sdk.sh
swiftc -O -sdk "${SDKROOT:-$(xcrun --show-sdk-path)}" scripts/screenshots/winid.swift -o "$WORK/winid"
clang -dynamiclib -fobjc-arc -framework AppKit scripts/screenshots/appearance.m -o "$WORK/appearance.dylib"

cp -R build/SEOpars.app "$WORK/SEOpars.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE" "$WORK/SEOpars.app/Contents/Info.plist"
# Без ленты обновлений: окно Sparkle не должно попасть в снимки (P-634).
/usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$WORK/SEOpars.app/Contents/Info.plist" 2>/dev/null || true
codesign --force --deep -s - "$WORK/SEOpars.app" 2>/dev/null

python3 -I scripts/screenshots/demo_site.py --check
python3 -I scripts/screenshots/demo_site.py $PORT >/dev/null 2>&1 &
SITE=$!
for _ in {1..20}; do curl -fs -o /dev/null "http://demo.localhost:$PORT/" && break; sleep 0.25; done

# Черновик настроек через аргументы: один поток, чтобы порядок строк был одинаковым в обеих темах.
DRAFT="<$(printf '{"concurrency":1}' | xxd -p | tr -d '\n')>"

# Выводит копию на передний план, ждёт её окно и выполняет AppleScript внутри `tell process`.
ax() {
  osascript - "$APP" "$BUNDLE" <<EOF
on run argv
  tell application id (item 2 of argv) to activate
  tell application "System Events" to tell (first process whose unix id is (item 1 of argv as integer))
    repeat 50 times
      if frontmost and (exists window 1) then exit repeat
      set frontmost to true
      delay 0.1
    end repeat
    if not (exists window 1) then error "окно SEOpars не на экране: не переключайтесь в другие приложения во время съёмки"
    $1
  end tell
end run
EOF
}

# Нажимает пункт меню приложения по названию (P-735): вкладки обхода и инспектор есть в меню с P-730, и названия
# не зависят ни от порядка вкладок, ни от того, какими элементами они нарисованы в окне.
menu() {
  ax "
    repeat with m in menu bar items of menu bar 1
      if exists menu item \"$1\" of menu 1 of m then
        click menu item \"$1\" of menu 1 of m
        return
      end if
    end repeat
    error \"в меню нет пункта: $1\"" >/dev/null
  sleep 1
}

# Обход завершён – по файлу обхода во временной папке: в окне состояние стоит в подзаголовке, а не текстом внутри.
crawl_finished() {
  [[ $(sqlite3 -readonly "$HOME_DIR/Library/Application Support/SEOpars/Crawls/"*.seocrawl \
    "SELECT CAST(value AS TEXT) FROM meta WHERE key='state'" 2>/dev/null) == finished ]]
}

# Выделяет строку таблицы или списка, в которой есть текст $1.
# entire contents идёт в глубину, поэтому текст стоит после своей строки.
# Таблица после переключения вкладки дорисовывается не сразу, поэтому три попытки.
select_row() {
  local try
  for try in 1 2 3; do
    select_row_once "$1" 2>/dev/null && { sleep 1; return 0; }
    sleep 1
  done
  select_row_once "$1"
}

select_row_once() {
  ax "
    set els to entire contents of window 1
    set lastRow to missing value
    set done to false
    repeat with i from 1 to count of els
      try
        set e to item i of els
        set c to class of e
        if c is row then
          set lastRow to e
        else if c is static text and lastRow is not missing value then
          set s to \"\"
          try
            set s to (value of e) as text
          end try
          try
            set s to s & \" \" & ((name of e) as text)
          end try
          if s contains \"$1\" then
            set selected of lastRow to true
            set done to true
          end if
        end if
      end try
      if done then exit repeat
    end repeat
    if not done then error \"строка не найдена: $1\"" >/dev/null
}

shot() {
  ax "set position of window 1 to {10, 40}
      set size of window 1 to {$WIN_W, $WIN_H}
      delay 0.5" >/dev/null
  local wid
  wid=$("$WORK/winid" "$APP")
  [[ -n $wid ]] || { echo "окно SEOpars не найдено" >&2; exit 1; }
  screencapture -x -l"$wid" "$OUT/$1"
  echo "  $1 ($(sips -g pixelWidth -g pixelHeight "$OUT/$1" | awk '/pixel/{printf "%s ", $2}'))"
}

mkdir -p "$OUT"
for MODE in ${MODES:-light dark}; do
  echo "Тема: $MODE"
  HOME_DIR="$WORK/home-$MODE"
  mkdir -p "$HOME_DIR"
  # Вкладка и видимость инспектора хранятся в настройках (P-730): вторая тема начинала бы со скрытым инспектором.
  defaults delete $BUNDLE >/dev/null 2>&1 || true
  # Через open (LaunchServices): только так macOS даёт новому окну фокус, пока активно другое приложение.
  # Тему задаёт appearance.dylib: системная тема не меняется.
  open -n -F --env HOME="$HOME_DIR" --env CFFIXED_USER_HOME="$HOME_DIR" \
    --env DYLD_INSERT_LIBRARIES="$WORK/appearance.dylib" --env SEOPARS_APPEARANCE=$MODE \
    -a "$WORK/SEOpars.app" --args \
    --start "http://demo.localhost:$PORT/" --delay 20 \
    -draftConfig "$DRAFT" -ApplePersistenceIgnoreState YES
  APP=""
  for _ in {1..40}; do APP=$(pgrep -n -f "$WORK/SEOpars.app/Contents/MacOS/SEOpars" || true); [[ -n $APP ]] && break; sleep 0.25; done
  [[ -n $APP ]] || { echo "SEOpars не запустился" >&2; exit 1; }

  for _ in {1..120}; do crawl_finished && break; sleep 0.5; done
  crawl_finished || { echo "обход не завершился" >&2; exit 1; }
  sleep 2  # окно дочитывает последние страницы и пересчитывает проблемы

  menu "Страницы"
  select_row "shu-puer-guntin-2018"
  shot "pages-$MODE.png"

  menu "Скрыть инспектор"
  menu "Обзор"
  shot "overview-$MODE.png"

  menu "Проблемы"
  select_row "Title повторяется"
  shot "issues-$MODE.png"

  menu "Ссылки"
  shot "links-$MODE.png"

  kill "$APP" 2>/dev/null || true
  for _ in {1..20}; do kill -0 "$APP" 2>/dev/null || break; sleep 0.25; done
done
# Сжатие без потерь, если установлен oxipng (brew install oxipng).
if command -v oxipng >/dev/null; then
  for MODE in ${MODES:-light dark}; do
    for NAME in pages overview issues links; do oxipng -o 4 --strip safe -q "$OUT/$NAME-$MODE.png"; done
  done
fi
echo "Готово: $OUT"
