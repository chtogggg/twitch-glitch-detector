#!/usr/bin/env bash
# Tests for 1.19.0: low-fps alert without screenshot, video with "recovered". No network/Telegram.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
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
LOW_FPS_MINIMAP_CHECK=false   # замер «миникарта» (vision) проверяет v122; здесь он ушёл бы в настоящий curl
LOW_FPS_DYNAMICS_RULE=false   # отсечку по динамике проверяет dynamics; синтетика здесь почти неподвижна (3%) и отсекалась бы
EOF
python3 -I "$SERVE" "$MEDIA" "$MEDIA_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
P=$(cat "$W/port")

event_run() {   # папка, вердикт vision, что делать после события (bash-код)
  local d="$1" v="$2" after="$3"; mkdir -p "$d"
  cat > "$d/run.sh" <<EOF
cd "$d"; export STUB_OUT="$d" STUB_URL="http://127.0.0.1:$P/x.ts"; source "$W/lib.sh" vch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=1
vision_check_low_fps() { echo $v; }
buffer_writer_loop & sleep 9
write_low_fps_onset; handle_event low_fps "Измеренный fps: ~30"
$after
kill 0
EOF
  ( cd "$d" && setsid bash run.sh > journal 2>&1 )
}

echo "== низкий FPS: текст без скриншота, видео ждёт восстановления"
D="$W/defer"; event_run "$D" REAL_FREEZE 'sleep 12; echo "PENDING $(cat glitch_events/.low_fps_video 2>/dev/null)" >> "$STUB_OUT/state"; low_fps_send_pending_video; sleep 1'
check "текст алерта с пометкой «Видео - после восстановления FPS»" 'grep -q "^TEXT 🐌 Низкий FPS.*|Видео - после восстановления FPS" "$D/tg"'
check "скриншот не отправлен" '! grep -q "^PHOTO" "$D/tg"'
check "пока не восстановился - видео не отправлено, лежит в очереди" 'grep -q "^PENDING .*full_before_after.mp4" "$D/state" && (( $(grep -n "^VIDEO" "$D/tg" | cut -d: -f1 | head -1) > 0 ))'
check "после восстановления - видео с подписью «видео начала просадки»" 'grep -q "^VIDEO .*full_before_after.mp4 | 🐌 Низкий FPS (подтормаживание) — vch, видео начала просадки$" "$D/tg"'
check "видео одно, очередь пуста" '[[ $(grep -c "^VIDEO" "$D/tg") == 1 && ! -e "$D/glitch_events/.low_fps_video" ]]'

echo "== восстановилась, пока писали «после» - видео сразу"
D="$W/early"; event_run "$D" REAL_FREEZE 'sleep 4; rm -f glitch_events/.low_fps_alerted glitch_events/.low_fps_state; sleep 8'
check "видео отправлено сразу, без очереди" 'grep -q "^VIDEO .*видео начала просадки$" "$D/tg" && [[ ! -e "$D/glitch_events/.low_fps_video" ]]'

echo "== «фриз+глич» - как раньше: скриншот и видео сразу"
D="$W/glitch"; event_run "$D" GLITCH 'sleep 12'
check "скриншот и видео «до/после» сразу" 'grep -q "^PHOTO" "$D/tg" && grep -q "^VIDEO .*видео до/после$" "$D/tg" && [[ ! -e "$D/glitch_events/.low_fps_video" ]]'
check "в тексте нет пометки про видео после восстановления" '! grep -q "Видео - после восстановления" "$D/tg"'
kill $SRV 2>/dev/null

echo "== восстановление в fps_watch_loop отправляет видео"
F="$W/fw"; mkdir -p "$F/glitch_events"; cd "$F" || exit 1; : > video.mp4
( export STUB_OUT="$F"; source "$W/lib.sh" fwch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  FPS_POLL_INTERVAL=1; NOMINAL_FPS=60; LOW_FPS_THRESHOLD=54
  handle_event() { write_low_fps_alerted; echo "$F/video.mp4" > "$LOW_FPS_VIDEO_FILE"; }
  PF="$F/progress"; frame=0; us=1000000; printf 'frame=0\nout_time_us=1000000\n' > "$PF"
  ( for f in 30 30 30 30 60 60 60 60; do sleep 1; frame=$((frame+f)); us=$((us+1000000)); printf 'frame=%d\nout_time_us=%d\n' $frame $us >> "$PF"; done ) &
  [[ -f "$LOW_FPS_STATE_FILE" ]] || true
  fps_watch_loop "$PF" > log 2>&1 & wp=$!; sleep 11; kill $wp 2>/dev/null; wait 2>/dev/null )
check "«FPS восстановился», следом видео" '[[ "$(grep -o "^TEXT ✅ FPS восстановился\|^VIDEO" tg | tr "\n" " ")" == "TEXT ✅ FPS восстановился VIDEO " ]]'

echo "== не дождались восстановления"
M="$W/maxwait"; mkdir -p "$M/glitch_events"; cd "$M" || exit 1; : > video.mp4
( export STUB_OUT="$M"; source "$W/lib.sh" mwch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  FPS_POLL_INTERVAL=1; LOW_FPS_VIDEO_MAX_WAIT=2; echo "$M/video.mp4" > "$LOW_FPS_VIDEO_FILE"; touch -d '-5 sec' "$LOW_FPS_VIDEO_FILE"
  fps_watch_loop "$M/none" > log 2>&1 & wp=$!; sleep 3; kill $wp; wait 2>/dev/null )
check "просадка дольше лимита - видео с пометкой «просадка идёт уже больше …»" 'grep -q "^VIDEO .*видео начала просадки (просадка идёт уже больше 2с)$" tg'
O="$W/down"; mkdir -p "$O/glitch_events"; cd "$O" || exit 1; : > video.mp4
( export STUB_OUT="$O"; source "$W/lib.sh" dwch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  echo "$O/video.mp4" > "$LOW_FPS_VIDEO_FILE"; STATE_POLL_INTERVAL=1
  report_stream_state UP; offline_monitor_loop > log 2>&1 & mp=$!; sleep 2; report_stream_state DOWN; sleep 3; kill $mp; wait 2>/dev/null )
check "кончился эфир - «Трансляция закончилась» и видео с пометкой" 'grep -q "^TEXT 🔴 Трансляция закончилась" tg && grep -q "^VIDEO .*(эфир закончился, а просадка так и не прошла)$" tg'
R="$W/restart"; mkdir -p "$R/shim2" "$R/glitch_events"; cd "$R" || exit 1; : > video.mp4; echo "$R/video.mp4" > glitch_events/.low_fps_video
printf '#!/bin/sh\nexit 1\n' > shim2/streamlink; chmod +x shim2/streamlink
PATH="$R/shim2:$PATH" setsid bash "$SRC" rsch 720p60 > journal 2>&1 & RP=$!; sleep 4; kill -TERM $RP; sleep 1
check "после перезапуска канала - видео с пометкой «канал перезапускался»" 'grep -q "видео просадки FPS -> Telegram (канал перезапускался, конца просадки не дождались)" journal && [[ ! -e glitch_events/.low_fps_video ]]'

echo "== запреты"
check "настоящие curl/streamlink не вызывались" '[[ ! -s "$W/forbidden" ]]'
check "процессов тестов не осталось" '! pgrep -f "$W/" > /dev/null'
echo; echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
