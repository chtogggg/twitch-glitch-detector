#!/usr/bin/env bash
# Доработка замеров (ROADMAP 21.10): отставание детектора от эфира (мгновенная скорость,
# тишина фризов и низкого FPS, предупреждение диспетчера), фриз вне игры при fps 30 и
# ниже, отпечатки без тёмных кадров, динамика низкого FPS по окнам 2 с за 30 с, замер
# «миникарта есть / нет».
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены, поток -
# локальный HTTP-сервер.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
FREEZE_TS="$MEDIA_DIR/freeze.ts"
FREEZE_DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FREEZE_TS")
REF="$TESTS/../head_hand_ref.jpg"
GAMEIMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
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
ff() { nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }

echo "== мгновенная скорость: отстаёт и догнал"
D="$W/speed"; mkdir -p "$D"; cd "$D" || exit 1
( source "$W/lib.sh" spch 720p60 >/dev/null 2>&1
  DETECTOR_LAG_WINDOW=2; DETECTOR_LAG_RECOVER_SECONDS=3; FPS_POLL_INTERVAL=5
  run() { local -a lag_hist=(); local lag_low=0 lag_ok_since=0 t=100 i
    for i in $(seq 7); do t=$(awk -v t="$t" 'BEGIN{print t + 0.5}'); echo "$t" > "$DETECTOR_CLOCK_FILE"; detector_speed_tick; sleep 1; done
    [[ -f "$DETECTOR_LAG_FILE" ]] && echo "lag_on $(cut -d' ' -f1 "$DETECTOR_LAG_FILE")"
    # +1,1 с за шаг: сам шаг длится чуть больше секунды (date, awk), +1 давало ~0,95
    for i in $(seq 9); do t=$(awk -v t="$t" 'BEGIN{print t + 1.1}'); echo "$t" > "$DETECTOR_CLOCK_FILE"; detector_speed_tick; sleep 1; done
    [[ -f "$DETECTOR_LAG_FILE" ]] || echo "lag_off"
    echo "speed $(cut -d' ' -f1 "$DETECTOR_SPEED_FILE")"
    touch -d '-30 sec' "$DETECTOR_CLOCK_FILE"; detector_speed_tick; echo "stale ${#lag_hist[@]}"; }
  run ) > out 2>&1
check "скорость 0,5 DETECTOR_LAG_CHECKS замеров подряд - «отстаёт», файл отметки" 'grep -qE "^lag_on 0\.[45]" out && grep -q "детектор отстаёт от эфира (скорость 0\.[45]" out'
check "скорость 1 три секунды - «догнал», отметки нет" 'grep -q "^lag_off$" out && grep -q "детектор догнал эфир" out'
check "мгновенная скорость записана (~1)" 'grep -qE "^speed (0\.9[5-9]|1\.[01][0-9])$" out'
check "часы потока стоят - окно сбрасывается, это не отставание" 'grep -qx "stale 0" out'
cd "$W" || exit 1

python3 -I "$SERVE" "$FREEZE_TS" "$FREEZE_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
echo "== поток с фризом 12-16 с, пока детектор «отстаёт»: фриз не шлём"
D="$W/lagfreeze"; mkdir -p "$D/glitch_events"; cp "$REF" "$D/"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$W/port")/x.ts"; source "$W/lib.sh" lgch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
DETECTOR_LAG_RECOVER_SECONDS=300; GLITCH_COOLDOWN_NO_GAME=0; FPS_POLL_INTERVAL=4; DETECTOR_LAG_WINDOW=8
vision_check_freeze() { echo REAL_FREEZE; }
printf '0.80 %s\n' "\$(date +%s)" > "\$DETECTOR_LAG_FILE"
detector_loop & sleep 26
cp "\$DETECTOR_SPEED_FILE" speed.txt 2>/dev/null; cp "\$DETECTOR_CLOCK_FILE" clock.txt 2>/dev/null
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null
check "фриз при отставании - в журнал, без события" 'grep -q "freeze, пока детектор отстаёт от эфира (скорость 0.80) - не шлём" "$D/journal" && ! grep -q "\[EVENT\] freeze ->" "$D/journal"'
check "часы потока идут по строкам pts_time детектора" '[[ -s "$D/clock.txt" ]] && grep -qE "^[0-9]+(\.[0-9]+)?$" "$D/clock.txt"'
check "мгновенная скорость настоящего детектора около 1 ($(cut -d" " -f1 "$D/speed.txt" 2>/dev/null))" 'awk -v s="$(cut -d" " -f1 "$D/speed.txt" 2>/dev/null)" "BEGIN{exit !(s >= 0.9 && s <= 1.3)}"'

echo "== диспетчер: предупреждение о перегрузке - одно на эпизод и не чаще раза в час"
D="$W/warn"; mkdir -p "$D/det/a/glitch_events" "$D/det/b/glitch_events"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" whch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  DETECTORS_DIR="$D/det"; WANT_ORDER=(a b); CPU_CORES=4
  printf '0.82 %s\n' "$(date +%s)" > "$D/det/a/glitch_events/.detector_lag"
  lag_warn_check 396.0; echo "n1 $(grep -c . tg)"
  lag_warn_check 396.0; echo "n2 $(grep -c . tg)"
  rm -f "$D/det/a/glitch_events/.detector_lag"; lag_warn_check 120.0
  printf '0.70 %s\n' "$(date +%s)" > "$D/det/b/glitch_events/.detector_lag"
  lag_warn_check 390.0; echo "n3 $(grep -c . tg)" ) > out 2>&1
check "первый эпизод - сообщение в группу с каналом, скоростью и загрузкой" 'grep -q "^n1 1$" out && grep -q "^TEXT ⚠️ Сервер перегружен - детектор отстаёт от эфира|Каналы: a (скорость 0.82)|Сервер: 396.0% из 400%" tg'
check "тот же эпизод - без повтора" 'grep -q "^n2 1$" out'
check "эпизод кончился - в журнал" 'grep -q "детекторы снова успевают за эфиром" out'
check "новый эпизод в пределах часа - только журнал" 'grep -q "^n3 1$" out && grep -q "детектор отстаёт от эфира: b (скорость 0.70)" out'
cd "$W" || exit 1

echo "== фриз вне игры при fps 30 и ниже"
fz_case() {   # <папка> <fps перед фризом> <GAME|NOGAME>
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ( export STUB_OUT="$D" IMG="$GAMEIMG"; source "$W/lib.sh" fzch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; FREEZE_MOTION_DELAY=0; FREEZE_REPEAT_ENABLE=false
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    eval "vision_check_freeze() { write_game_state $3; echo REAL_FREEZE; }"
    printf '%s %s\n' "$2" "$(date +%s)" > "$LAST_FPS_FILE"
    handle_event freeze; sleep 5 ) > journal 2>&1
  cd "$W" || exit 1
}
fz_case fz25 25 NOGAME; fz_case fz25g 25 GAME; fz_case fz50 50 NOGAME
check "вне игры, fps 25 - отклонено, причина в журнале, без алерта" 'grep -q "реальный fps перед фризом 25 (не выше 30)" "$W/fz25/journal" && ! grep -q "^TEXT" "$W/fz25/tg" 2>/dev/null'
check "fps перед фризом - в measure.txt, вердикт LOW_FPS" 'grep -q "^fps_before: 25$" "$W"/fz25/glitch_events/freeze_*/measure.txt && grep -q "LOW_FPS" "$W"/fz25/glitch_events/freeze_*/vision_verdict.txt'
check "в игре, fps 25 - алерт как раньше" 'grep -q "^TEXT 🥶" "$W/fz25g/tg"'
check "вне игры, fps 50 - алерт как раньше" 'grep -q "^TEXT 🥶" "$W/fz50/tg"'

echo "== отпечатки: тёмные кадры не запоминаются и не сравниваются"
ff -f lavfi -i "color=c=black:s=1280x720" -i "$GAMEIMG" -filter_complex "[1]scale=200:112[w];[0][w]overlay=x=1060:y=590" -frames:v 1 "$W/dark.jpg"
( source "$W/lib.sh" dpch 720p60 >/dev/null 2>&1; FREEZE_PRINTS_FILE="$W/dp.txt"
  dk=$(frame_print "$W/dark.jpg"); gm=$(frame_print "$GAMEIMG")
  echo "pct $(print_dark_pct "$dk") $(print_dark_pct "$gm")"
  : > "$FREEZE_PRINTS_FILE"; freeze_print_remember old_dark "$dk"
  echo "dark_vs_dark [$(freeze_print_nearest "$dk")]"
  freeze_print_remember old_game "$gm"
  echo "game_vs_game $(freeze_print_nearest "$gm" | cut -d' ' -f1)" ) > "$W/dp.out" 2>&1
check "доля тёмного по отпечатку: чёрный с вебкой >= 85, игра < 85 ($(grep ^pct "$W/dp.out"))" 'read -r _ a b < <(grep ^pct "$W/dp.out"); (( a >= 85 && b < 85 ))'
check "записанный тёмный отпечаток не находится" 'grep -qx "dark_vs_dark \[\]" "$W/dp.out"'
check "обычный - находится как раньше" 'grep -qx "game_vs_game 0.0" "$W/dp.out"'
D="$W/darkev"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
( export STUB_OUT="$D" IMG="$W/dark.jpg"; source "$W/lib.sh" dech 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  AFTER_SECONDS=2; FREEZE_MOTION_DELAY=0; GAME_LOST_CONFIRM_SECONDS=0
  buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
  vision_check_game_lost() { echo NOT_LOST; }
  vision_check_freeze() { echo REAL_FREEZE; }
  handle_event freeze; sleep 5 ) > journal 2>&1
check "фриз на тёмном кадре: «с замершими раньше не сравниваю», отпечаток не записан" 'grep -q "кадр тёмный ([0-9]*% по отпечатку) - с замершими раньше не сравниваю" journal && [[ ! -s glitch_events/freeze_prints.txt ]]'
check "и идёт к vision как обычный фриз" 'grep -q "^TEXT 🥶" tg'
cd "$W" || exit 1

echo "== динамика низкого FPS: 30 с буфера по окнам 2 с"
dyn() {   # <поток> <папка>
  local D="$W/$2"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ff -i "$1" -map 0 -c copy -f segment -segment_time 2 -reset_timestamps 1 "_buffer/buf_%03d.ts"
  ( source "$W/lib.sh" dych 720p60 >/dev/null 2>&1; LOW_FPS_THRESHOLD=54; low_fps_dynamics ) > dyn.out 2>&1
  cd "$W" || exit 1
}
dyn "$MEDIA" dmove; dyn "$FREEZE_TS" dfreeze
read -r m_pct m_fps m_win m_low m_live m_list < "$W/dmove/dyn.out"
read -r f_pct f_fps f_win f_low f_live f_list < "$W/dfreeze/dyn.out"
check "окно ~30 с ($m_win)" 'awk -v w="$m_win" "BEGIN{exit !(w >= 26 && w <= 32)}"'
check "движение 60 к/с: окон с низким fps 0, список окон есть ($m_low; ${m_list:0:30}...)" '[[ "$m_low" == 0 && "$m_list" == */* ]]'
check "фриз 4 с в окне: окна с низким fps есть, живых среди них нет ($f_low / $f_live)" '(( f_low >= 1 && f_live == 0 ))'

echo "== замер «миникарта» (правило GLITCH_LOW_FPS_MINIMAP_RULE выключено, с 1.28.0 оно в tests/minimap): только после подтверждения, на алерт не влияет"
D="$W/minimap"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
( export STUB_OUT="$D" IMG="$GAMEIMG"; source "$W/lib.sh" mmch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_MINIMAP_RULE=false
  buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
  vision_check_low_fps() { echo REAL_FREEZE; }
  vision_ask() { echo "$2" >> "$STUB_OUT/asked"; echo "NO YES YES"; }
  low_fps_dynamics() { :; }
  write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 6 ) > journal 2>&1
check "вопрос задан текстом prompts/low_fps_minimap.txt" 'grep -q "^Вот последовательность кадров Twitch-трансляции подряд. Ответь тремя словами" asked'
check "в журнал и measure.txt: миникарта NO, доля на канале" 'grep -q "замер - миникарта NO (ответ vision: NO YES YES); на канале миникарта в 0/1" journal && grep -q "^minimap: NO$" glitch_events/low_fps_*/measure.txt'
check "история канала: одна запись NO" '[[ $(wc -l < glitch_events/.minimap_history) == 1 ]] && grep -q " NO$" glitch_events/.minimap_history'
check "алерт «Низкий FPS» ушёл как обычно" 'grep -q "^TEXT 🐌 Низкий FPS" tg'
cd "$W" || exit 1

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
rm -rf "$W"/dmove/_buffer "$W"/dfreeze/_buffer   # /tmp - в памяти
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
