#!/usr/bin/env bash
# Проверка фриза по отрезку буфера (FREEZE_STREAM_CHECK, 02.11): настоящие буфер и детектор
# скрипта на синтетических потоках с большим PTS, как у Twitch.
#   F - картинка идёт 12 с, потом весь кадр замирает на 5 с: фриз, алерт уходит;
#   M - неподвижная картинка, по которой ездит маленький «курсор» 16x16: freezedetect
#       (-60 дБ по всему кадру) курсора не замечает и засчитывает фриз, а на отрезке фриза
#       картинка шла - вердикт MOVING, алерта нет;
#   M с GLITCH_FREEZE_STREAM_CHECK=false - как раньше, алерт уходит (контраст).
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, W
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cat > "$W/stubs.sh" <<'STUB'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1" >> "$STUB_OUT/tg"; }
stream_url() { [[ -n "${STUB_URL:-}" ]] && echo "$STUB_URL"; }
STUB
ff() { nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
ENC=(-c:v libx264 -preset veryfast -b:v 3000k -minrate 3000k -maxrate 3000k -bufsize 3000k -g 120 -keyint_min 120 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k -muxdelay 0 -muxrate 4000k -output_ts_offset 66370.1 -f mpegts)
TONE="sine=frequency=440:sample_rate=48000"
# F: движущаяся картинка 12 с, затем 5 с стоп-кадр, затем снова движение
ff -f lavfi -t 12 -i "testsrc2=s=1280x720:r=60" -c:v libx264 -preset ultrafast -crf 16 -g 60 -pix_fmt yuv420p "$W/f0.mp4"
ff -i "$W/f0.mp4" -vf "tpad=stop_mode=clone:stop_duration=5:stop=-1" -c:v libx264 -preset ultrafast -crf 16 -g 60 -pix_fmt yuv420p "$W/f1.mp4"
ff -f lavfi -t 8 -i "testsrc2=s=1280x720:r=60" -c:v libx264 -preset ultrafast -crf 16 -g 60 -pix_fmt yuv420p "$W/f2.mp4"
printf "file '%s'\nfile '%s'\n" "$W/f1.mp4" "$W/f2.mp4" > "$W/f.txt"
ff -f concat -safe 0 -i "$W/f.txt" -f lavfi -t 25 -i "$TONE" -map 1:a -map 0:v "${ENC[@]}" "$W/f.ts"
# M: неподвижный градиент 30 с и «курсор» 16x16, проезжает 240 пикселей в секунду
# (overlay, а не drawbox: у drawbox координаты считаются один раз и курсор стоял бы)
ff -f lavfi -t 30 -i "$TONE" -f lavfi -t 30 -i "color=c=black:s=1280x720:r=60,format=yuv420p,geq=lum='40+X/8+Y/6':cb=128:cr=128" \
  -f lavfi -t 30 -i "color=c=white:s=16x16:r=60" \
  -filter_complex "[1][2]overlay=x='mod(t*240\,1200)':y=300,format=yuv420p[v]" -map 0:a -map "[v]" "${ENC[@]}" "$W/m.ts"

python3 -I "$SERVE" "$W/f.ts" 25 "$W/portf" & SF=$!
python3 -I "$SERVE" "$W/m.ts" 30 "$W/portm" & SM=$!
python3 -I "$SERVE" "$W/m.ts" 30 "$W/portm2" & SM2=$!
for _ in $(seq 50); do [[ -s "$W/portf" && -s "$W/portm" && -s "$W/portm2" ]] && break; sleep 0.1; done

run_ch() {   # <папка> <порт> <секунд> [присваивания]: буфер и детектор настоящего скрипта на потоке
  local D="$W/$1"; mkdir -p "$D"; cp "$T/../../head_hand_ref.jpg" "$D/"
  cat > "$D/run.sh" <<EOT
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$2/x.ts"; source "$W/lib.sh" fzch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; GLITCH_COOLDOWN_NO_GAME=0; FREEZE_MOTION_DELAY=0; FREEZE_REPEAT_ENABLE=false; ${4:-}
vision_check_freeze() { echo REAL_FREEZE; }
vision_check_low_fps() { echo NO_GAME; }
vision_check_corruption() { echo CUT; }
game_state_now() { echo GAME; }
buffer_writer_loop & detector_loop & sleep $3
kill 0
EOT
  ( cd "$D" && setsid bash run.sh > journal 2>&1 )
}
mget() { sed -n "s/^$2: //p" "$1/measure.txt" 2>/dev/null | tail -1; }

echo "== F: весь кадр замер на 5 с"
run_ch fz "$(cat "$W/portf")" 24
EF=$(ls -d "$W"/fz/glitch_events/freeze_* 2>/dev/null | head -1)
GF=$(mget "$EF" stream_max_gap)
check "фриз пойман" '[[ -n "$EF" ]]'
check "на отрезке фриза промежуток без кадров ${GF:-нет} с (не меньше 1,5)" 'awk -v g="$GF" "BEGIN{exit !(g != \"\" && g >= 1.5)}"'
check "алерт ушёл (vision подтвердила, MOVING нет)" 'grep -q "vision-проверка подтвердила" "$W/fz/journal" && ! grep -q MOVING "$W/fz/journal"'

echo "== M: неподвижная картинка, едет курсор"
run_ch mv "$(cat "$W/portm")" 28
EM=$(ls -d "$W"/mv/glitch_events/freeze_* 2>/dev/null | head -1)
GM=$(mget "$EM" stream_max_gap)
check "freezedetect засчитал фриз (курсор тонет в средней разнице)" '[[ -n "$EM" ]]'
check "на отрезке фриза картинка шла: промежуток ${GM:-нет} с (меньше 0,5)" 'awk -v g="$GM" "BEGIN{exit !(g != \"\" && g < 0.5)}"'
check "алерта нет: вердикт MOVING" 'grep -q "vision-проверка отклонила (на отрезке фриза картинка шла" "$W/mv/journal" && grep -qx "vision_verdict: MOVING" "$EM/vision_verdict.txt"'

echo "== M, проверка выключена (GLITCH_FREEZE_STREAM_CHECK=false)"
run_ch off "$(cat "$W/portm2")" 28 "FREEZE_STREAM_CHECK=false"
EO=$(ls -d "$W"/off/glitch_events/freeze_* 2>/dev/null | head -1)
check "как раньше: алерт ушёл, отрезок не проверялся" '[[ -n "$EO" ]] && grep -q "vision-проверка подтвердила" "$W/off/journal" && [[ -z "$(mget "$EO" stream_max_gap)" ]]'

kill $SF $SM $SM2 2>/dev/null; wait $SF $SM $SM2 2>/dev/null
check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
rm -f "$W"/*.ts "$W"/*.mp4
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
