#!/usr/bin/env bash
# Время потока у детектора и буфера (12.11): шкалы сверяются (buffer_pts_map) - разошлись на
# целое число 26,5 ч (переход счётчика PTS) - пересчёт точный, иначе - по сверке, ±2 с, и
# тогда проверка фриза по потоку не решает; детектор отстаёт - не пересчитывать; причины
# сбоя привязки (нет индекса, раньше буфера, не дождались, битый сегмент); в индексе
# верим только строкам, чьи файлы ещё не перезаписаны; «после» по индексу (after_collect).
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены, видео не нужно
# (сегменты - пустые файлы нужного размера).
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, W
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# <папка>: буфер из 40 строк индекса по 2 с, 960..1040 (последние 17 - 1006..1040), файлы
# сегментов - нули по 200 КБ, время детектора - конец буфера плюс <сдвиг>, записано сейчас.
mkbuf() {
  local D="$1" shift="${2:-0}" i st
  mkdir -p "$D/glitch_events" "$D/_buffer"
  : > "$D/_buffer/.index.csv"
  echo "buf_000.ts,0.000000,958.000000" >> "$D/_buffer/.index.csv"   # мусор: первый сегмент после подключения
  for i in $(seq 0 39); do
    st=$(( 960 + i * 2 ))
    printf 'buf_%03d.ts,%d.000000,%d.000000\n' $(( i % 19 )) "$st" $(( st + 2 )) >> "$D/_buffer/.index.csv"
  done
  for i in $(seq 0 18); do head -c 200000 /dev/zero > "$D/_buffer/$(printf 'buf_%03d.ts' "$i")"; done
  awk -v s="$shift" 'BEGIN { printf "%.4f\n", 1040 + s }' > "$D/glitch_events/.detector_clock"
}
in_lib() {   # <папка> <код>: код с подключённым скриптом в папке канала
  ( cd "$1" || exit 1; source "$W/lib.sh" ptch 720p60 >/dev/null 2>&1; eval "$2" )
}

echo "== строки индекса"
mkbuf "$W/rows"
check "мусорная строка (длина не 0,5-10 с) отброшена, берутся последние SEGMENTS_KEEP - 2 (17)" \
  '[[ "$(in_lib "$W/rows" "buffer_index_rows | wc -l")" == 17 && "$(in_lib "$W/rows" "buffer_index_rows | head -n1")" == "buf_004.ts,1006.000000,1008.000000" ]]'

echo "== сверка шкал"
mkbuf "$W/same"
check "шкалы совпадают - момент как есть" '[[ "$(in_lib "$W/same" "buffer_pts_map 1020.5")" == "1020.5 same" ]]'
mkbuf "$W/wrap" 95443.7175
in_lib "$W/wrap" 'buffer_pts_map 96460.2175; buffer_pts_map 96462.2175' > "$W/wrap/out" 2> "$W/wrap/err"
check "разошлись на 26,5 ч - пересчёт точный (wrap)" '[[ "$(head -n1 "$W/wrap/out")" == "1016.500 wrap" ]]'
check "в журнал - один раз, «переход счётчика PTS через 26,5 ч»" '[[ $(grep -c "переход счётчика PTS через 26,5 ч" "$W/wrap/err") == 1 ]]'
mkbuf "$W/wrap2" 95445.2
check "на 26,5 ч с погрешностью сверки 1,5 с - всё равно точно" '[[ "$(in_lib "$W/wrap2" "buffer_pts_map 96460.2175 2>/dev/null")" == "1016.500 wrap" ]]'
mkbuf "$W/apx" 500
in_lib "$W/apx" 'buffer_pts_map 1520' > "$W/apx/out" 2> "$W/apx/err"
check "разошлись иначе (500 с) - сдвиг по сверке (approx)" '[[ "$(cat "$W/apx/out")" == "1020.000 approx" ]] && grep -q "сбой связи с Twitch" "$W/apx/err"'
mkbuf "$W/lag" 95443.7175
check "детектор отстаёт - не пересчитывать" '[[ "$(in_lib "$W/lag" ": > \"\$DETECTOR_LAG_FILE\"; buffer_pts_map 96460.2175 2>/dev/null")" == "96460.2175 same" ]]'
mkbuf "$W/stale" 95443.7175; touch -d "-60 sec" "$W/stale/glitch_events/.detector_clock"
check "время детектора старое - сверить не по чему, как есть" '[[ "$(in_lib "$W/stale" "buffer_pts_map 96460.2175 2>/dev/null")" == "96460.2175 same" ]]'

echo "== причины сбоя"
mkbuf "$W/why"
in_lib "$W/why" 'BUFFER_PTS_WAIT=1; for a in "900 902" "1050 1052"; do d=$(mktemp -d); buffer_pts_list "$d" $a >/dev/null; echo "rc=$? $(cat "$d/why" 2>/dev/null)"; done' > "$W/why/out" 2>&1
check "момент раньше буфера - сразу, с началом буфера" 'grep -q "^rc=1 момент 902 раньше буфера (буфер с 1006.000000)" "$W/why/out"'
check "момент позже буфера - не дождались, с концом буфера" 'grep -q "^rc=1 не дождались сегмента с моментом 1052 за 1 с (буфер до 1040.000000)" "$W/why/out"'
mkdir -p "$W/noidx/glitch_events" "$W/noidx/_buffer"
check "индекса нет" '[[ "$(in_lib "$W/noidx" "BUFFER_PTS_WAIT=1; d=\$(mktemp -d); buffer_pts_list \$d 10 12 >/dev/null; cat \$d/why")" == "нет индекса буфера" ]]'
mkbuf "$W/broken"; : > "$W/broken/_buffer/buf_006.ts"
check "битый сегмент" '[[ "$(in_lib "$W/broken" "d=\$(mktemp -d); buffer_pts_list \$d 1010 1013 >/dev/null; cat \$d/why")" == "битый сегмент buf_006.ts" ]]'
check "удалось - список, отступ, шкала и границы" \
  '[[ "$(in_lib "$W/same" "d=\$(mktemp -d); echo \$(buffer_pts_list \$d 1011 1015) \$(cat \$d/mode) \$(wc -l < \$d/list.txt) \$(cat \$d/span)")" == "1.000 same 3 1011.000 1015 1010.000000 1016.000000" ]]'
check "окно замера по времени потока: отступ, длина, шкала" '[[ "$(in_lib "$W/same" "d=\$(mktemp -d); buffer_window_at \$d 1011 1015")" == "1.000 4.00 same" ]]'

echo "== проверка фриза по потоку при неточной сверке"
mkbuf "$W/fz" 500
check "сверка ±2 с - не решаем, причина" '[[ "$(in_lib "$W/fz" "freeze_stream_gap 1520 2>/dev/null")" == "FAIL время детектора и буфера разошлось, сверка неточная (±2 с)" ]]'
check "фриз ждёт сегмент дольше остальных (BUFFER_PTS_WAIT_FREEZE)" '(( $(in_lib "$W/same" "echo \$BUFFER_PTS_WAIT_FREEZE") > $(in_lib "$W/same" "echo \$BUFFER_PTS_WAIT") ))'

echo "== «после» по индексу"
mkbuf "$W/aft"
in_lib "$W/aft" 'AFTER_SECONDS=2; SEGMENT_TIME=1; d="$OUT_ROOT/.after.x"; mkdir -p "$d"; after_collect "$d" 0 1030.000000 1034; ls "$d" | tr "\n" " "' > "$W/aft/out" 2>&1
check "сегменты после конца «до» и до момента + AFTER_SECONDS: 1030-1032, 1032-1034, метка .done" '[[ "$(cat "$W/aft/out")" == "aft_000.ts aft_001.ts " ]] && [[ -e "$W/aft/glitch_events/.after.x/.done" ]]'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
