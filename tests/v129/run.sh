#!/usr/bin/env bash
# Пропуск кусков потока (INCIDENTS 09.11): ffmpeg не успевает скачивать поток и
# прыгает вперёд («skipping N segments ahead, expired from playlists»), разрыв
# freezedetect видит как фриз. Прыжок - сразу «отстаёт», фриз за ним не шлём;
# «догнал» - не раньше DETECTOR_LAG_RECOVER_SECONDS после последнего прыжка;
# предупреждение диспетчера называет причину.
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены, поток -
# локальный HTTP-сервер, строка прыжка подмешивается в stderr настоящего ffmpeg.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
FREEZE_TS="$MEDIA_DIR/freeze.ts"
REF="$TESTS/../head_hand_ref.jpg"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cat > "$W/stubs.sh" <<'EOF'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1 | $2" >> "$STUB_OUT/tg"; }
stream_url() { [[ -n "${STUB_URL:-}" ]] && echo "$STUB_URL"; }
EOF
SKIP_LINE='[hls @ 0x55f4651c56c0] skipping 3 segments ahead, expired from playlists'
FAIL_LINE='[hls @ 0x559e718b96c0] Segment 50170 of playlist 0 failed too many times, skipping'

echo "== прыжок через куски потока - сразу «отстаёт», повтор - в журнал"
D="$W/mark"; mkdir -p "$D"; cd "$D" || exit 1
( source "$W/lib.sh" skch 720p60 >/dev/null 2>&1
  stream_skip_mark 3; echo "lag $(cat "$DETECTOR_LAG_FILE")"; echo "skip $(cat "$DETECTOR_SKIP_FILE")"
  echo "why $(lag_why "$DETECTOR_LAG_FILE")"
  stream_skip_mark 5; echo "skip2 $(cut -d' ' -f2 "$DETECTOR_SKIP_FILE")" ) > out 2>&1
check "отметка «отстаёт» со скоростью skip и временем" 'grep -qE "^lag skip [0-9]{10}$" out'
check "время и число сегментов прыжка записаны" 'grep -qE "^skip [0-9]{10} 3$" out && grep -q "^skip2 5$" out'
check "в журнал - причина и сколько сегментов" 'grep -q "детектор отстаёт от эфира: поток не успевает скачиваться, ffmpeg пропустил 3 сегм." out'
check "второй прыжок - «всё ещё отстаёт», без нового эпизода" 'grep -q "ffmpeg пропустил 5 сегм. потока - детектор всё ещё отстаёт от эфира" out && [[ $(grep -c "поток не успевает скачиваться" out) == 1 ]]'
check "причина для журнала и группы - «пропускает куски потока»" 'grep -q "^why пропускает куски потока$" out'
cd "$W" || exit 1

echo "== «догнал» - не раньше DETECTOR_LAG_RECOVER_SECONDS после последнего прыжка"
D="$W/recover"; mkdir -p "$D"; cd "$D" || exit 1
( source "$W/lib.sh" rcch 720p60 >/dev/null 2>&1
  DETECTOR_LAG_WINDOW=2; DETECTOR_LAG_RECOVER_SECONDS=4; FPS_POLL_INTERVAL=5
  local_run() { local -a lag_hist=(); local lag_low=0 lag_ok_since=0 t=100 i
    stream_skip_mark 4
    # скорость ~1 всё время, на 3-й секунде - ещё прыжок: «догнал» только через 4 с после него
    for i in $(seq 9); do
      t=$(awk -v t="$t" 'BEGIN{print t + 1.1}'); echo "$t" > "$DETECTOR_CLOCK_FILE"
      (( i == 3 )) && { stream_skip_mark 2; echo "skip_at $(date +%s)"; }
      detector_speed_tick
      [[ -f "$DETECTOR_LAG_FILE" ]] && echo "tick $i lag" || echo "tick $i ok $(date +%s)"
      sleep 1
    done; }
  local_run ) > out 2>&1
skip_at=$(awk '/^skip_at/ {print $2}' out); ok_at=$(awk '/^tick [0-9]+ ok/ {print $4; exit}' out)
check "при скорости ~1 сразу после прыжка не «догнал»" 'grep -q "^tick 3 lag$" out && grep -q "^tick 4 lag$" out'
check "«догнал» через 4 с после последнего прыжка, не раньше (прыжок ${skip_at:-?}, догнал ${ok_at:-?})" '[[ -n "$ok_at" && -n "$skip_at" ]] && (( ok_at - skip_at >= 4 && ok_at - skip_at <= 6 ))'
check "в журнал - «догнал эфир»" 'grep -q "детектор догнал эфир" out'
cd "$W" || exit 1

echo "== диспетчер: причина в предупреждении"
D="$W/warn"; mkdir -p "$D/det/a/glitch_events" "$D/det/b/glitch_events"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" whch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  DETECTORS_DIR="$D/det"; WANT_ORDER=(a b); CPU_CORES=4
  printf 'skip %s\n' "$(date +%s)" > "$D/det/a/glitch_events/.detector_lag"
  lag_warn_check 102.5; echo "n1 $(grep -c . tg)"
  rm -f "$D/det/a/glitch_events/.detector_lag"; lag_warn_check 100.0; LAG_WARN_LAST=0
  printf 'skip %s\n' "$(date +%s)" > "$D/det/a/glitch_events/.detector_lag"
  printf '0.70 %s\n' "$(date +%s)" > "$D/det/b/glitch_events/.detector_lag"
  lag_warn_check 390.0; echo "n2 $(grep -c . tg)"
  rm -f "$D"/det/*/glitch_events/.detector_lag; lag_warn_check 100.0; LAG_WARN_LAST=0
  printf '0.64 %s\n' "$(date +%s)" > "$D/det/b/glitch_events/.detector_lag"
  lag_warn_check 102.5; echo "n3 $(grep -c . tg)" ) > out 2>&1
check "только прыжки - «Ошибка просмотра стрима с Twitch», без «сервер перегружен»" 'grep -q "^n1 1$" out && sed -n 1p tg | grep -q "^TEXT ⚠️ Ошибка просмотра стрима с Twitch (пропуски пакетов)|Каналы: a (пропускает куски потока)|Сервер: 102.5% из 400%"'
check "низкая скорость при загрузке от 75% - «сервер перегружен», у каждого своя причина" 'grep -q "^n2 2$" out && sed -n 2p tg | grep -q "^TEXT ⚠️ Сервер перегружен - детектор отстаёт от эфира|Каналы: a (пропускает куски потока), b (скорость 0.70)|"'
check "низкая скорость при свободном процессоре (как 09.11 18:01) - «Ошибка просмотра стрима с Twitch»" 'grep -q "^n3 3$" out && sed -n 3p tg | grep -q "^TEXT ⚠️ Ошибка просмотра стрима с Twitch (пропуски пакетов)|Каналы: b (скорость 0.64)|Сервер: 102.5% из 400%"'
cd "$W" || exit 1

# Настоящий детектор на потоке с фризом 12-16 с; в stderr ffmpeg перед freeze_start -
# строка прыжка (как 09.11 у 1win_dota_ru) или без неё (контраст).
detect_case() {   # <папка> <1 - подмешать прыжок> [строка прыжка, SKIP_LINE]
  local D="$W/$1"; mkdir -p "$D/glitch_events"; cp "$REF" "$D/"
  python3 -I "$SERVE" "$FREEZE_TS" "$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FREEZE_TS")" "$D/port" & local srv=$!
  for _ in $(seq 50); do [[ -s "$D/port" ]] && break; sleep 0.1; done
  cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$D/port")/x.ts"; source "$W/lib.sh" dtch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
GLITCH_COOLDOWN_NO_GAME=0; FPS_POLL_INTERVAL=4; DETECTOR_LAG_WINDOW=8
vision_check_freeze() { echo REAL_FREEZE; }
# Построчно в bash: mawk копит ввод из канала блоками, и строки не доходили бы вовремя.
ffmpeg() {
  if [[ " \$* " == *" -progress "* && "$2" == 1 ]]; then
    local l d=0
    command ffmpeg "\$@" 2>&1 | while IFS= read -r l; do
      [[ \$d == 0 && "\$l" == *freezedetect.freeze_start* ]] && { echo '${3:-$SKIP_LINE}'; d=1; }
      printf '%s\n' "\$l"
    done
  else
    command ffmpeg "\$@"
  fi
}
detector_loop & sleep 24
kill 0
EOF
  ( cd "$D" && setsid bash run.sh > journal 2>&1 )
  kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null
}
echo "== поток с фризом 12-16 с, перед фризом ffmpeg прыгнул через куски: фриз не шлём"
detect_case skipfreeze 1
check "прыжок замечен в разборе stderr - «отстаёт»" 'grep -q "детектор отстаёт от эфира: поток не успевает скачиваться, ffmpeg пропустил 3 сегм." "$W/skipfreeze/journal"'
check "фриз за прыжком - в журнал, без события" 'grep -q "freeze, пока детектор отстаёт от эфира (пропускает куски потока) - не шлём" "$W/skipfreeze/journal" && ! grep -q "\[EVENT\] freeze ->" "$W/skipfreeze/journal"'
echo "== тот же поток без прыжка: фриз - событие (контраст)"
detect_case failfreeze 1 "$FAIL_LINE"
echo "== перед фризом Twitch не отдал кусок (503, 13.11 eslcs): тоже пропуск, фриз не шлём"
check "«Twitch не отдал кусок потока» - «отстаёт»" 'grep -q "детектор отстаёт от эфира: Twitch не отдал кусок потока, ffmpeg пропустил 1 сегм." "$W/failfreeze/journal"'
check "фриз за пропуском - в журнал, без события" 'grep -q "freeze, пока детектор отстаёт от эфира (пропускает куски потока) - не шлём" "$W/failfreeze/journal" && ! grep -q "\[EVENT\] freeze ->" "$W/failfreeze/journal"'
detect_case plainfreeze 0
check "без прыжка фриз идёт в событие" 'grep -q "\[EVENT\] freeze ->" "$W/plainfreeze/journal" && ! grep -q "отстаёт от эфира" "$W/plainfreeze/journal"'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
