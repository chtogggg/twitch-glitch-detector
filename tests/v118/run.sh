#!/usr/bin/env bash
# Tests for 1.18.0: buffer frames, nominal fps, one alert per low-fps episode,
# "game lost" alert, vision GLITCH double-check. Real ffmpeg, no network, no Telegram.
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

# Общие подмены для канала: Telegram и vision записываются в файлы.
cat > "$W/stubs.sh" <<'EOF'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1" >> "$STUB_OUT/tg"; }
stream_url() { echo "$(date +%s.%N)" >> "$STUB_OUT/stream_url_calls"; [[ -n "${STUB_URL:-}" ]] && echo "$STUB_URL"; }
LOW_FPS_MINIMAP_CHECK=false   # замер «миникарта» (vision) проверяет v122; здесь он ушёл бы в настоящий curl
LOW_FPS_DYNAMICS_RULE=false   # отсечку по динамике проверяет dynamics; синтетика здесь почти неподвижна (3%) и отсекалась бы
EOF

echo "== номинал FPS из строки качества"
r=$( cd "$W" && source "$W/lib.sh" x 720p60 >/dev/null 2>&1; for q in "720p60,720p,best" "1080p60" "720p30,best" "best" "720p" "480p,best"; do printf '%s=%s ' "$q" "$(parse_fps_from_quality "$q")"; done )
check "720p60,720p,best -> 60, 1080p60 -> 60, 720p30,best -> 30, без fps -> пусто ($r)" '[[ "$r" == "720p60,720p,best=60 1080p60=60 720p30,best=30 best= 720p= 480p,best= " ]]'

echo "== одна просадка - один алерт (fps_watch_loop на имитации -progress)"
F="$W/fps"; mkdir -p "$F"; cd "$F" || exit 1
cat > "$F/drive.sh" <<'EOF'
# fps за каждую проверку: печатает блоки -progress так, чтобы fps между проверками был нужный
seq_fps=($FPS_SEQ); frame=0; us=1000000
printf 'frame=%d\nout_time_us=%d\nprogress=continue\n' $frame $us > "$PF"
for f in "${seq_fps[@]}"; do sleep 1; frame=$(( frame + f )); us=$(( us + 1000000 )); printf 'frame=%d\nout_time_us=%d\nprogress=continue\n' $frame $us >> "$PF"; done
EOF
run_fps() {   # имя, последовательность fps, режим подмены handle_event (alert|pending)
  local name="$1" seqv="$2" mode="$3" d="$F/$1"; mkdir -p "$d"; cd "$d" || return
  ( export STUB_OUT="$d"; source "$W/lib.sh" fpsch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    FPS_POLL_INTERVAL=1; NOMINAL_FPS=60; LOW_FPS_THRESHOLD=50
    handle_event() { echo "CANDIDATE $(date +%s) $2" >> "$STUB_OUT/candidates"; [[ "$HE_MODE" == alert ]] && write_low_fps_alerted; return 0; }
    export HE_MODE="$mode"
    PF="$d/progress"; export PF FPS_SEQ="$seqv"
    bash "$F/drive.sh" & dp=$!
    fps_watch_loop "$PF" > "$d/log" 2>&1 & wp=$!
    n=$(wc -w <<< "$seqv"); sleep $(( n + 2 )); kill $wp $dp 2>/dev/null; wait 2>/dev/null )
}
# просадка (3 низких) -> алерт; 1 нормальный и снова 3 низких - без второго алерта; 3 нормальных - "восстановился"
run_fps dedupe "60 30 30 30 30 60 30 30 30 30 60 60 60 60" alert
check "кандидат ровно один" '[[ $(wc -l < "$F/dedupe/candidates") == 1 ]]'
check "просадка открыта в момент кандидата (файл состояния)" 'grep -q "просадка уже открыта" "$F/dedupe/log" || [[ -f "$F/dedupe/glitch_events/.low_fps_state" ]] || grep -q "восстановился" "$F/dedupe/tg"'
check "«восстановился» один раз и только после 3 нормальных" '[[ $(grep -c "FPS восстановился" "$F/dedupe/tg") == 1 ]]'
held=$(grep -o 'Держался: [^|]*' "$F/dedupe/tg" | head -1)
check "длительность - от кандидата до первого нормального замера, ~7 с ($held)" 'grep -qE "Держался: (6|7|8)с" "$F/dedupe/tg"'
# алерт ещё не ушёл (идёт vision): один нормальный замер - короткая просадка, следующая - новый кандидат
run_fps pending "60 30 30 30 60 30 30 30 30" pending
check "короткая просадка без алерта закрывается одним нормальным замером" 'grep -q "восстановился раньше" "$F/pending/log" && [[ ! -s "$F/pending/tg" ]]'
check "после неё новая просадка - новый кандидат (всего 2)" '[[ $(wc -l < "$F/pending/candidates") == 2 ]]'
# пока пропала картинка игры - просадки не считаются
mkdir -p "$F/glost/glitch_events"; : > "$F/glost/glitch_events/.game_lost_active"
( cd "$F/glost" && export STUB_OUT="$F/glost"; source "$W/lib.sh" fpsch 720p60 >/dev/null 2>&1; : > glitch_events/.game_lost_active; source "$W/stubs.sh"; FPS_POLL_INTERVAL=1; NOMINAL_FPS=60; LOW_FPS_THRESHOLD=50
  handle_event() { echo "CANDIDATE" >> "$STUB_OUT/candidates"; }; PF="$F/glost/progress"; export PF FPS_SEQ="60 30 30 30 30 30"; bash "$F/drive.sh" & fps_watch_loop "$PF" > "$F/glost/log" 2>&1 & wp=$!; sleep 8; kill $wp 2>/dev/null; wait 2>/dev/null )
check "пока пропала картинка игры - кандидатов нет" '[[ ! -s "$F/glost/candidates" ]] && grep -q "пока пропала картинка игры" "$F/glost/log"'
# номинал из файла: NOMINAL_FPS пуст, detector_loop записал 60 в файл
( cd "$F" && mkdir -p nom && cd nom && export STUB_OUT="$F/nom"; source "$W/lib.sh" fpsch best >/dev/null 2>&1; source "$W/stubs.sh"; FPS_POLL_INTERVAL=1; NOMINAL_FPS=""; LOW_FPS_THRESHOLD=0
  write_nominal_fps 60; handle_event() { echo "CANDIDATE $2" >> "$STUB_OUT/candidates"; }; PF="$F/nom/progress"; export PF FPS_SEQ="60 30 30 30 30"; bash "$F/drive.sh" & fps_watch_loop "$PF" > "$F/nom/log" 2>&1 & wp=$!; sleep 7; kill $wp 2>/dev/null; wait 2>/dev/null )
check "номинал из файла подхвачен без калибровки (порог 45)" 'grep -q "номинал ~60, порог 45" "$F/nom/candidates" && ! grep -q "калибровка" "$F/nom/log"'

echo "== номинал из частоты потока (detector_loop, качество best)"
python3 -I "$SERVE" "$MEDIA" "$MEDIA_DUR" "$W/port1" & SRV1=$!
for _ in $(seq 50); do [[ -s "$W/port1" ]] && break; sleep 0.1; done
P1=$(cat "$W/port1")
N="$W/nomstream"; mkdir -p "$N"; cd "$N" || exit 1
cat > run.sh <<EOF
cd "$N"; export STUB_OUT="$N" STUB_URL="http://127.0.0.1:$P1/x.ts"; source "$W/lib.sh" nomch best >/dev/null 2>&1; source "$W/stubs.sh"
handle_event() { :; }
detector_loop & sleep 8; kill 0
EOF
setsid bash run.sh > journal 2>&1
check "журнал: «номинальный fps взят из потока: 60»" 'grep -q "номинальный fps взят из потока: 60, порог: 45" journal'
check "в файл номинала записано 60" '[[ "$(cat glitch_events/.nominal_fps 2>/dev/null)" == 60 ]]'

echo "== кадры события из буфера (handle_event low_fps)"
E="$W/evbuf"; mkdir -p "$E"; cd "$E" || exit 1
cat > run.sh <<EOF
cd "$E"; export STUB_OUT="$E" STUB_URL="http://127.0.0.1:$P1/x.ts"; source "$W/lib.sh" evch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=1
vision_check_low_fps() { echo "\$# \$(date +%s.%N)" > "\$STUB_OUT/vision_args"; for f in "\$@"; do stat -c '%n %Y' "\$f" >> "\$STUB_OUT/vision_args"; done; echo REAL_FREEZE; }
buffer_writer_loop & sleep 9
: > "\$STUB_OUT/stream_url_calls"
date +%s.%N > "\$STUB_OUT/t_event"; write_low_fps_onset; handle_event low_fps "Измеренный fps: ~30"
sleep 12; kill 0
EOF
setsid bash run.sh > journal 2>&1
ev=$(ls -d glitch_events/low_fps_* 2>/dev/null | head -1)
check "в «ролике» 5 кадров" '[[ "$(head -1 vision_args | cut -d" " -f1)" == 5 ]]'
lag=$(awk -v a="$(cat t_event)" -v b="$(head -1 vision_args | cut -d" " -f2)" 'BEGIN{printf "%.1f", b-a}')
check "кадры готовы через ${lag} с после события (было ~23 с)" 'awk -v l=$lag "BEGIN{exit !(l < 6)}"'
check "для кадров и «после» streamlink не вызывался (1.20.0: «после» - из буфера)" '[[ $(wc -l < stream_url_calls) == 0 ]]'
check "скриншот момента = первый кадр ролика, 1280x720" '[[ "$(ffprobe -v error -show_entries stream=width,height -of csv=p=0 "$ev/screenshot.jpg")" == "1280,720" ]]'
check "алерт ушёл: текст без фото, видео ждёт восстановления (1.19)" 'grep -q "^TEXT 🐌 Низкий FPS" tg && ! grep -q "^PHOTO" tg && ! grep -q "^VIDEO" tg && grep -q full_before_after.mp4 "$(ls -d glitch_events)/.low_fps_video"'
check "временных папок кадров не осталось" '[[ -z "$(find glitch_events -maxdepth 1 -name ".frames.*")" ]]'
kill $SRV1 2>/dev/null

echo "== «пропала картинка игры» на синтетическом видео"
G="$W/glost2"; mkdir -p "$G"; cd "$G" || exit 1
# 16 с: чёрный кадр + движущаяся «вебка» 200x150 (~97% тёмных), потом 24 с обычной картинки
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:s=1280x720:r=60:d=16" -f lavfi -i "testsrc2=s=200x150:r=60:d=16" \
  -f lavfi -i "testsrc2=s=1280x720:r=60:d=24" -f lavfi -i "anullsrc=r=48000:cl=stereo" \
  -filter_complex "[0][1]overlay=x='mod(t*60,1000)':y=520[d];[d][2]concat=n=2:v=1:a=0[v]" -map "[v]" -map 3 -shortest \
  -c:v libx264 -preset veryfast -g 60 -pix_fmt yuv420p -b:v 2M -minrate 2M -maxrate 2M -bufsize 1M -x264-params nal-hrd=cbr -c:a aac -b:a 96k -muxrate 2500k -f mpegts dark.ts
python3 -I "$SERVE" "$G/dark.ts" 40 "$W/port2" & SRV2=$!
for _ in $(seq 50); do [[ -s "$W/port2" ]] && break; sleep 0.1; done
P2=$(cat "$W/port2")
cat > run.sh <<EOF
cd "$G"; export STUB_OUT="$G" STUB_URL="http://127.0.0.1:$P2/x.ts"; source "$W/lib.sh" glch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; GAME_LOST_CONFIRM_SECONDS=3; GAME_LOST_POLL=2
vision_check_game_lost() { echo "GAME_LOST_ASKED \$1" >> "\$STUB_OUT/vision"; echo GAME_LOST; }
vision_check_freeze() { echo "FREEZE_ASKED" >> "\$STUB_OUT/vision"; echo REAL_FREEZE; }
buffer_writer_loop & sleep 7
handle_event freeze
sleep 3
handle_event freeze      # второй фриз того же эпизода
sleep 30; kill 0
EOF
setsid bash run.sh > journal 2>&1
check "алерт «⬛ Пропала картинка игры» с долей тёмных пикселей" 'grep -qE "^TEXT ⬛ Пропала картинка игры \(видна только вебка\)\|Канал: glch\|.*Тёмных пикселей: 9[0-9]%" tg'
check "vision спросили про пропажу игры, а не про фриз" 'grep -q GAME_LOST_ASKED vision && ! grep -q FREEZE_ASKED vision'
check "папка события - game_lost_*, с отметкой алерта" '[[ -n "$(ls -d glitch_events/game_lost_* 2>/dev/null)" && -e "$(ls -d glitch_events/game_lost_* | head -1)/.alerted" ]]'
check "второй фриз того же эпизода - без повторного алерта" '[[ $(grep -c "Пропала картинка игры" tg) == 1 ]] && grep -q "уже пропала раньше\|freeze, пока пропала\|freeze - debounce" journal'
check "картинка вернулась - «✅ Картинка игры вернулась»" 'grep -qE "^TEXT ✅ Картинка игры вернулась\|Канал: glch\|Пропадала: [0-9]+с" tg'
check "маркер эпизода убран" '[[ ! -e glitch_events/.game_lost_active ]]'
kill $SRV2 2>/dev/null

echo "== тёмно, но коротко: обычный фриз"
H="$W/glost3"; mkdir -p "$H"; cd "$H" || exit 1
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:s=1280x720:r=60:d=8" -f lavfi -i "testsrc2=s=200x150:r=60:d=8" \
  -f lavfi -i "testsrc2=s=1280x720:r=60:d=30" -f lavfi -i "anullsrc=r=48000:cl=stereo" \
  -filter_complex "[0][1]overlay=x='mod(t*60,1000)':y=520[d];[d][2]concat=n=2:v=1:a=0[v]" -map "[v]" -map 3 -shortest \
  -c:v libx264 -preset veryfast -g 60 -pix_fmt yuv420p -b:v 2M -minrate 2M -maxrate 2M -bufsize 1M -x264-params nal-hrd=cbr -c:a aac -b:a 96k -muxrate 2500k -f mpegts short.ts
python3 -I "$SERVE" "$H/short.ts" 38 "$W/port3" & SRV3=$!
for _ in $(seq 50); do [[ -s "$W/port3" ]] && break; sleep 0.1; done
P3=$(cat "$W/port3")
cat > run.sh <<EOF
cd "$H"; export STUB_OUT="$H" STUB_URL="http://127.0.0.1:$P3/x.ts"; source "$W/lib.sh" shch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; GAME_LOST_CONFIRM_SECONDS=6
vision_check_game_lost() { echo "GAME_LOST_ASKED" >> "\$STUB_OUT/vision"; echo GAME_LOST; }
vision_check_freeze() { echo "FREEZE_ASKED" >> "\$STUB_OUT/vision"; echo REAL_FREEZE; }
buffer_writer_loop & sleep 6
handle_event freeze
sleep 16; kill 0
EOF
setsid bash run.sh > journal 2>&1
check "кадр стал светлым до подтверждения - проверка как обычного фриза" 'grep -q "уже не тёмный" journal && grep -q FREEZE_ASKED vision && ! grep -q GAME_LOST_ASKED vision'
check "ушёл «🥶 Фриз», а не «пропала картинка»" 'grep -q "^TEXT 🥶 Фриз" tg && ! grep -q "Пропала картинка" tg'
kill $SRV3 2>/dev/null

echo "== GLITCH только при двух ответах подряд"
r=$( cd "$W" && source "$W/lib.sh" vg 720p60 >/dev/null 2>&1
     q="$W/answers"; vision_check_low_fps_once() { local a; a=$(head -1 "$q"); sed -i 1d "$q"; echo "$a"; }
     printf 'GLITCH\nREAL_FREEZE\n' > "$q"; echo -n "$(vision_check_low_fps a.jpg 2>/dev/null) "
     printf 'GLITCH\nGLITCH\n' > "$q"; echo -n "$(vision_check_low_fps a.jpg 2>/dev/null) "
     printf 'GLITCH\nNO_GAME\n' > "$q"; echo -n "$(vision_check_low_fps a.jpg 2>/dev/null) "
     printf 'NO_GAME\n' > "$q"; echo -n "$(vision_check_low_fps a.jpg 2>/dev/null) "
     printf 'STATIC_OK\n' > "$q"; echo -n "$(vision_check_low_fps a.jpg 2>/dev/null)" )
check "GLITCH+REAL_FREEZE->REAL_FREEZE, GLITCH+GLITCH->GLITCH, GLITCH+NO_GAME->REAL_FREEZE, NO_GAME и STATIC_OK - без второго вопроса ($r)" '[[ "$r" == "REAL_FREEZE GLITCH REAL_FREEZE NO_GAME STATIC_OK" ]]'

echo "== запреты"
check "настоящие curl/streamlink не вызывались" '[[ ! -s "$W/forbidden" ]]'
check "процессов тестов не осталось" '! pgrep -f "$W/" > /dev/null'
echo
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
