#!/usr/bin/env bash
# 1.25.0: кадры события - по времени потока (PTS), общему у буфера и детектора. Поток с
# большим начальным PTS (как у Twitch, ~66370 с) и «часами» в картинке: полоса растёт на
# 40 пикселей в секунду, по ширине полосы видно, какой момент потока на кадре.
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
BAR="color=c=black:s=1280x720:r=60,format=yuv420p,geq=lum='if(lt(X\,T*40)\,235\,16)':cb=128:cr=128"
TONE="sine=frequency=440:sample_rate=48000"
# поток A: часы 36 с, чернота 20-25 с (середина 22,5)
ff -f lavfi -t 36 -i "$TONE" -f lavfi -t 36 -i "color=c=black:s=1280x720:r=60,format=yuv420p,geq=lum='if(between(T\,20\,25)\,16\,if(lt(X\,T*40)\,235\,16))':cb=128:cr=128" \
  -map 0:a -map 1:v "${ENC[@]}" "$W/a.ts"
# поток B: часы 12 с, потом кадр замирает на 5 с, потом часы идут дальше (из того же места)
ff -f lavfi -t 12 -i "$BAR" -c:v libx264 -preset ultrafast -crf 16 -g 60 -pix_fmt yuv420p "$W/b0.mp4"
ff -i "$W/b0.mp4" -vf "tpad=stop_mode=clone:stop_duration=5" -c:v libx264 -preset ultrafast -crf 16 -g 60 -pix_fmt yuv420p "$W/b1.mp4"
ff -i "$W/b1.mp4" -f lavfi -t 17 -i "$TONE" -map 1:a -map 0:v "${ENC[@]}" "$W/b.ts"
# поток C: часы 30 с и чёрная вспышка на 0,25 с в момент 20 с - короткий скачок кадров (scdet)
ff -f lavfi -t 30 -i "$TONE" -f lavfi -t 30 -i "color=c=black:s=1280x720:r=60,format=yuv420p,geq=lum='if(between(T\,20\,20.25)\,16\,if(lt(X\,T*40)\,235\,16))':cb=128:cr=128" \
  -map 0:a -map 1:v "${ENC[@]}" "$W/c.ts"
PTS0=$(ffprobe -v error -select_streams v -show_entries packet=pts_time -read_intervals %+#1 -of csv=p=0 "$W/a.ts" | head -1 | tr -d ',')
echo "PTS первого кадра: $PTS0"
bar_t() {   # <jpg>: момент потока на кадре по ширине светлой полосы, с (40 пикселей = 1 с)
  ffmpeg -nostdin -hide_banner -loglevel error -i "$1" -vf "scale=128:1:flags=area,format=gray" -f rawvideo - 2>/dev/null | od -An -v -tu1 | tr -s ' ' '\n' \
    | awk 'NF { n++; if ($1 > 120) b++ } END { printf "%.2f", b * 10 / 40 }'
}
black_pct() { ffmpeg -nostdin -hide_banner -nostats -i "$1" -vf "scale=320:-2,blackframe=amount=0:threshold=32" -f null - 2>&1 | grep -o 'pblack:[0-9]*' | head -1 | cut -d: -f2; }

python3 -I "$SERVE" "$W/a.ts" 36 "$W/porta" & SA=$!
python3 -I "$SERVE" "$W/b.ts" 22 "$W/portb" & SB=$!
python3 -I "$SERVE" "$W/c.ts" 30 "$W/portc" & SC=$!
for _ in $(seq 50); do [[ -s "$W/porta" && -s "$W/portb" && -s "$W/portc" ]] && break; sleep 0.1; done

run_ch() {   # <папка> <порт> <секунд>: буфер и детектор настоящего скрипта на потоке
  local D="$W/$1"; mkdir -p "$D"; cp "$T/../../head_hand_ref.jpg" "$D/"
  cat > "$D/run.sh" <<EOT
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$2/x.ts"; source "$W/lib.sh" syncch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=2; GLITCH_COOLDOWN_NO_GAME=0; FREEZE_MOTION_DELAY=0; FREEZE_REPEAT_ENABLE=false
vision_check_freeze() { echo REAL_FREEZE; }
vision_check_low_fps() { echo NO_GAME; }
vision_check_corruption() { echo CUT; }
buffer_writer_loop & detector_loop & sleep $3
cp _buffer/.index.csv index.copy 2>/dev/null
kill 0
EOT
  ( cd "$D" && setsid bash run.sh > journal 2>&1 )
}
echo "== чернота 20-25 с: скриншот из середины (22,5 с потока)"
run_ch pa "$(cat "$W/porta")" 34
EVA=$(ls -d "$W"/pa/glitch_events/blackscreen_* 2>/dev/null | head -1)
check "индекс буфера: строки «файл,начало,конец» в большом PTS (~$PTS0)" '[[ -s "$W/pa/index.copy" ]] && awk -F, "NF==3 && \$2 > 66000" "$W/pa/index.copy" | grep -q .'
check "детектор пишет время события: shot_at в measure.txt около $PTS0 + 22,5" '[[ -n "$EVA" ]] && awk -v a="$(sed -n "s/^shot_at: //p" "$EVA/measure.txt")" -v p="$PTS0" "BEGIN{exit !(a - p > 21.5 && a - p < 23.5)}"'
check "скриншот чёрного экрана - чёрный ($(black_pct "$EVA/screenshot.jpg")% тёмных)" '[[ -n "$EVA" ]] && (( $(black_pct "$EVA/screenshot.jpg") >= 95 ))'
check "без отката на последние сегменты" '! grep -q "кадры по времени потока .* не получились" "$W/pa/journal"'
echo "== замёрзший кадр 12-17 с: скриншот внутри фриза (на кадре 12 с потока)"
run_ch pb "$(cat "$W/portb")" 26
EVB=$(ls -d "$W"/pb/glitch_events/freeze_* 2>/dev/null | head -1)
SHB=$(ls "$EVB"/screenshot.jpg 2>/dev/null)
check "freeze_start пришёл в шкале потока: shot_at около $PTS0 + 13" '[[ -n "$EVB" ]] && awk -v a="$(sed -n "s/^shot_at: //p" "$EVB/measure.txt")" -v p="$PTS0" "BEGIN{exit !(a - p > 12.4 && a - p < 14.2)}"'
BT=$(bar_t "$SHB")
check "на скриншоте замершие часы: полоса $BT с (12 с, допуск 0,3)" 'awk -v b="$BT" "BEGIN{exit !(b > 11.6 && b < 12.4)}"'

echo "== чёрная вспышка 0,25 с на 20 с: скриншот скачка кадров - сама вспышка"
run_ch pc "$(cat "$W/portc")" 28
EVC=$(ls -d "$W"/pc/glitch_events/corruption_visual_* 2>/dev/null | head -1)
bright() { ffmpeg -nostdin -hide_banner -loglevel error -i "$1" -vf "scale=1:1:flags=area,format=gray" -f rawvideo - 2>/dev/null | od -An -tu1 | tr -d ' '; }
BC=$(bright "$EVC/screenshot.jpg")
check "скачок кадров пойман, shot_at около $PTS0 + 20" '[[ -n "$EVC" ]] && awk -v a="$(sed -n "s/^shot_at: //p" "$EVC/measure.txt")" -v p="$PTS0" "BEGIN{exit !(a - p > 19.8 && a - p < 20.6)}"'
check "на скриншоте сама вспышка - чёрный кадр (средняя яркость $BC; часы дали бы ~150)" '[[ -n "$BC" ]] && (( BC < 60 ))'

echo "== кадры по времени напрямую"
D="$W/direct"; mkdir -p "$D/_buffer"; cd "$D" || exit 1
cat > run.sh <<EOT
cd "$D"; export STUB_URL="http://127.0.0.1:$(cat "$W/porta")/x.ts"; source "$W/lib.sh" dirch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
BUFFER_PTS_WAIT=2
# поток A уже идёт; подключаемся с середины - как у Twitch
buffer_writer_loop & sleep 14
for want in 3 7; do
  at=\$(awk -v p=$PTS0 -v w=\$want 'BEGIN{printf "%.3f", p + w}')
  : > r\$want.jpg
  if buffer_frames_at "\$at" r\$want.jpg; then echo "got \$want" >> res; else echo "none \$want" >> res; fi
done
# момент старше буфера (до подключения): отказ, а не чужой кадр
buffer_frames_at "\$(awk -v p=$PTS0 'BEGIN{printf "%.3f", p + 0.5}')" old.jpg && echo "got old" >> res || echo "none old" >> res
# момент из будущего: ждём BUFFER_PTS_WAIT и отказ
buffer_frames_at "\$(awk -v p=$PTS0 'BEGIN{printf "%.3f", p + 200}')" fut.jpg && echo "got fut" >> res || echo "none fut" >> res
kill 0
EOT
( setsid bash run.sh > journal 2>&1 )
cd "$W" || exit 1
B3=$(bar_t "$W/direct/r3.jpg"); B7=$(bar_t "$W/direct/r7.jpg")
check "кадр на момент PTS0+3: часы $B3 с (допуск 0,3)" 'grep -qx "got 3" "$W/direct/res" && awk -v b="$B3" "BEGIN{exit !(b > 2.7 && b < 3.3)}"'
check "кадр на момент PTS0+7: часы $B7 с (допуск 0,3)" 'grep -qx "got 7" "$W/direct/res" && awk -v b="$B7" "BEGIN{exit !(b > 6.7 && b < 7.3)}"'
check "момент в первом сегменте после подключения (его начало ffmpeg пишет как 0) - отказ, а не чужой кадр" 'grep -qx "none old" "$W/direct/res"'
check "момент из будущего: отказ после ожидания" 'grep -qx "none fut" "$W/direct/res"'
kill $SA $SB $SC 2>/dev/null; wait $SA $SB $SC 2>/dev/null
check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
rm -f "$W"/a.ts "$W"/b.ts "$W"/c.ts "$W"/b0.mp4 "$W"/b1.mp4
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
