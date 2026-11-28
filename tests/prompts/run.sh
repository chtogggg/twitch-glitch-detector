#!/usr/bin/env bash
# Вопросы к vision в файлах prompts/*.txt (1.28.0): читаются на каждый запрос
# (правка действует без перезапуска), метки {N}/{INTERVAL}/{GAME_WORD}
# подставляются, без файлов диспетчер не стартует, пропавший на ходу файл -
# как сбой vision (VISION_DOWN, с 12.11). Сеть и Telegram не трогаются: curl подменён и
# считает вызовы, токенов в окружении нет.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, PR, FIXTURES, W
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
IMG="$FIXTURES/cs2_paragon_ru2__low_fps_20261102_144720.jpg"
names=$(sed -n 's/^PROMPT_NAMES=(\(.*\))$/\1/p' "$SRC")

echo "== файлы и подстановки"
check "PROMPT_NAMES в скрипте: 8 вопросов" '[[ $(wc -w <<< "$names") == 8 ]]'
check "все файлы на месте, не пустые" '( source "$W/lib.sh" pch 720p60 >/dev/null 2>&1; prompts_check )'
check "в скрипте нет текста вопросов - только prompt_get" '! grep -qE "vision_ask \"[^\"]*\" \"[^\$]" "$SRC" && ! grep -qE "^[A-Z_]*_PROMPT=" "$SRC"'
( source "$W/lib.sh" pch 720p60 >/dev/null 2>&1
  for n in $names; do prompt_get "$n" N=5 INTERVAL=0.5 > "$W/got.$n"; done )
check "после подстановки не осталось меток {...}" '! grep -lE "\{[A-Z_]+\}" "$W"/got.*'
check "{N} и {INTERVAL} в вопросе-ролике" 'grep -q "^Вот последовательность из 5 кадров .* с интервалом примерно 0.5 сек" "$W/got.low_fps_clip"'
check "{GAME_WORD} - текст game_word.txt внутри вопросов про рассыпание и фриз" \
  'gw=$(< "$PR/game_word.txt"); [[ "$(< "$W/got.corruption")" == *"$gw"* && "$(< "$W/got.freeze")" == *"$gw"* ]]'

echo "== правка на лету: тот же процесс видит новый текст"
mkdir -p "$W/p"; cp "$PR"/*.txt "$W/p/"
( export GLITCH_PROMPTS_DIR="$W/p"; source "$W/lib.sh" pch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"
  write_game_state() { :; }
  vision_ask() { printf '%s\n' "${2:0:40}" >> "$W/asked"; echo REAL_FREEZE; }
  vision_check_low_fps_once "$IMG" > /dev/null 2>&1
  printf 'ПРАВКА НА ЛЕТУ. %s' "$(< "$W/p/low_fps_frame.txt")" > "$W/p/low_fps_frame.txt"
  vision_check_low_fps_once "$IMG" > /dev/null 2>&1 )
check "первый запрос - прежний текст" '[[ "$(sed -n 1p "$W/asked")" == "Это кадр из живой Twitch-трансляции. "* ]]'
check "второй запрос - уже правленый, без перезапуска" '[[ "$(sed -n 2p "$W/asked")" == "ПРАВКА НА ЛЕТУ."* ]]'

echo "== файл пропал на ходу: вопрос не задаётся, VISION_DOWN"
cp "$PR"/*.txt "$W/p/"; rm "$W/p/freeze.txt"
( export GLITCH_PROMPTS_DIR="$W/p"; source "$W/lib.sh" pch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"
  write_game_state() { :; }
  VISION_DOWN_FILE="$W/vision_down"
  curl() { echo x >> "$W/curl_calls"; return 7; }
  OPENAI_API_KEY="test-not-a-key"
  vision_check_freeze "$IMG" > "$W/fz.out" 2> "$W/fz.err" )
check "фриз без вопроса: VISION_DOWN (не проверить - алерта нет)" '[[ "$(< "$W/fz.out")" == VISION_DOWN ]]'
check "эпизод недоступности с причиной «нет текста вопроса»" 'grep -qE "^[0-9]+ нет текста вопроса" "$W/vision_down"'
check "в журнал: «нет вопроса .../freeze.txt»" 'grep -q "нет вопроса $W/p/freeze.txt" "$W/fz.err"'
check "запроса к OpenAI не было" '[[ ! -e "$W/curl_calls" ]]'
cp "$PR"/*.txt "$W/p/"; : > "$W/p/game_word.txt"
( export GLITCH_PROMPTS_DIR="$W/p"; source "$W/lib.sh" pch 720p60 >/dev/null 2>&1
  prompt_get corruption > "$W/cor.out" 2>/dev/null; echo $? > "$W/cor.rc" )
check "пустой game_word.txt - вопрос про рассыпание тоже не собирается" '[[ ! -s "$W/cor.out" && "$(< "$W/cor.rc")" == 1 ]]'

echo "== старт без файлов"
mkdir -p "$W/sup" "$W/nop"; cp "$SRC" "$W/sup/twitch-glitch-detector.sh"; echo "pchan 720p60" > "$W/sup/ch.txt"
cp "$PR"/*.txt "$W/nop/"; rm "$W/nop/low_fps_clip.txt" "$W/nop/game_lost.txt"
( cd "$W/sup" && GLITCH_PROMPTS_DIR="$W/nop" timeout 20 bash twitch-glitch-detector.sh --channels "$W/sup/ch.txt" > "$W/sup/out" 2>&1; echo $? > "$W/sup/rc" )
check "диспетчер не стартует, код 1" '[[ "$(< "$W/sup/rc")" == 1 ]]'
check "в журнале - каких файлов нет" 'grep -q "⛔ нет или пустые файлы вопросов к vision в $W/nop: game_lost.txt low_fps_clip.txt - не запускаюсь" "$W/sup/out"'
check "каналы не запускались" '! grep -q "pchan" <(ls "$W/sup/detectors" 2>/dev/null)'
( cd "$W/sup" && GLITCH_PROMPTS_DIR="$W/nop" OPENAI_API_KEY=x timeout 20 bash twitch-glitch-detector.sh --vision-test 1 > "$W/sup/vt" 2>&1; echo $? > "$W/sup/vtrc" )
check "--vision-test без файлов - отказ" '[[ "$(< "$W/sup/vtrc")" == 1 ]] && grep -q "game_lost.txt low_fps_clip.txt" "$W/sup/vt"'

echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
