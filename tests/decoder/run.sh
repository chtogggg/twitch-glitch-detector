#!/usr/bin/env bash
# Ошибки декодера и сторож детектора (ROADMAP «Срочно» 21.10): детектор без
# -err_detect explode, потеря кадров даёт «Ошибку декодера», после неё детектор
# работает дальше; вставший ffmpeg детектора сторож убивает и переподключается,
# а на неподвижной картинке не трогает.
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены, поток -
# локальный HTTP-сервер.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, W
REF="$TESTS/../head_hand_ref.jpg"
FREEZE_TS="$MEDIA_DIR/freeze.ts"; STILL="$MEDIA_DIR/still.png"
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
vision_check_freeze() { echo REAL_FREEZE; }
vision_check_low_fps() { echo NO_GAME; }
EOF
ff() { nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }

echo "== команда детектора и шаблоны ошибок"
check "детектор без -err_detect explode" '! grep -qE "^ +ffmpeg .*-err_detect explode" "$SRC"'
check "сторож: DETECTOR_STALL_SECONDS и detector_watchdog в цикле детектора" \
  'grep -q "^DETECTOR_STALL_SECONDS=" "$SRC" && grep -q "detector_watchdog \"\$det_pid\" &" "$SRC"'
RE=$(sed -n "s/^DECODER_ERROR_RE='\(.*\)'\$/\1/p" "$SRC")
check "шаблон DECODER_ERROR_RE прочитан из скрипта" '[[ -n "$RE" ]]'
# Настоящие строки ffmpeg 7.1: порча P-кадров шумом, выброшенные P-кадры, explode
while IFS= read -r l; do
  check "ошибка декодера: ${l:0:70}" '[[ "$l" =~ $RE ]]'
done <<'EOF'
[h264 @ 0x55d1] error while decoding MB 23 41, bytestream -7
[h264 @ 0x55d1] corrupt decoded frame in stream 1
[h264 @ 0x55d1] mmco: unref short failure
[h264 @ 0x55d1] illegal short term buffer state detected
[h264 @ 0x55d1] reference picture missing during reorder
[h264 @ 0x55d1] Missing reference picture, default is 65530
[vist#0:1/h264 @ 0x55d2] [dec:h264 @ 0x55d3] Error submitting packet to decoder: Invalid data found when processing input
EOF
while IFS= read -r l; do
  check "не ошибка: ${l:0:70}" '! [[ "$l" =~ $RE ]]'
done <<'EOF'
  Stream #0:1[0x101]: Video: h264 (High) ([27][0][0][0] / 0x001B), yuv420p(progressive), 1280x720 [SAR 1:1 DAR 16:9], 60 fps, 60 tbr, 90k tbn
frame= 1501 fps= 67 q=-0.0 size=N/A time=00:00:25.53 bitrate=N/A speed=1.13x
[freezedetect @ 0x7fb7] lavfi.freezedetect.freeze_start: 25.604667
[Parsed_ametadata_9 @ 0x55d4] lavfi.astats.Overall.RMS_level=-24.088726
[Parsed_metadata_6 @ 0x55d5] lavfi.ssim.All=0.214587
[in#0/mpegts @ 0x55d6] Error during demuxing: Input/output error
EOF

# Поток с выброшенными P-кадрами на 5-5,5 с; фриз 12-16 с остаётся
ff -i "$FREEZE_TS" -map 0 -c copy -bsf:v "noise=drop='between(pts*tb,5,5.5)*not(key)'" -muxdelay 0 -muxrate 6000k -f mpegts "$W/drop.ts"
DROP_DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$W/drop.ts")
python3 -I "$SERVE" "$W/drop.ts" "$DROP_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done

echo "== выброшенные кадры: «Ошибка декодера», детектор работает дальше"
D="$W/drop"; mkdir -p "$D"; cp "$REF" "$D/"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$W/port")/x.ts"; source "$W/lib.sh" dropch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=4; FREEZE_MOTION_DELAY=0; GLITCH_COOLDOWN_NO_GAME=0; DECODER_END_GRACE=2
detector_loop & sleep 24
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null; rm -f "$W/port"
RAW="$D/glitch_events/detector_raw.log"
check "в журнале детектора есть строки потери опорных кадров" 'grep -qE "mmco: unref|illegal short term buffer state|reference picture missing" "$RAW"'
check "событие corruption и «🧩 Ошибка декодера» в группу" 'grep -q "\[EVENT\] corruption ->" "$D/journal" && grep -q "^TEXT 🧩 Ошибка декодера" "$D/tg"'
check "после потери кадров детектор работает: фриз 12-16 с пойман" 'grep -q "\[EVENT\] freeze ->" "$D/journal"'
check "лавины «Decoding error» нет (explode)" '(( $(grep -c "Decoding error" "$RAW") < 10 ))'
check "сторож не срабатывал" '! grep -q "не выдаёт кадров" "$D/journal"'

echo "== два сбоя за 4 с - один алерт (24.11, cs2_paragon_ru3: 5 алертов за 30 с; не чаще раза в 5 мин)"
ff -i "$FREEZE_TS" -map 0 -c copy -bsf:v "noise=drop='(between(pts*tb,5,5.5)+between(pts*tb,9,9.5))*not(key)'" -muxdelay 0 -muxrate 6000k -f mpegts "$W/drop2.ts"
DROP2_DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$W/drop2.ts")
python3 -I "$SERVE" "$W/drop2.ts" "$DROP2_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
D="$W/drop2"; mkdir -p "$D"; cp "$REF" "$D/"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$W/port")/x.ts"; source "$W/lib.sh" ep2ch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=4; FREEZE_MOTION_DELAY=0; GLITCH_COOLDOWN_NO_GAME=0; DECODER_END_GRACE=2; DECODER_EPISODE_GAP=6
detector_loop & sleep 26
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null; rm -f "$W/port"
check "ошибки декодера были в обоих местах (5 и 9 с потока)" '(( $(grep -cE "$RE" "$D/glitch_events/detector_raw.log") >= 2 ))'
check "одно событие corruption на два сбоя" '[[ $(grep -c "\[EVENT\] corruption ->" "$D/journal") == 1 ]]'
check "в группу одна «🧩 Ошибка декодера»" '[[ $(grep -c "^TEXT 🧩 Ошибка декодера" "$D/tg") == 1 ]]'
check "строк «debounce, пропуск» у corruption нет" '! grep -q "corruption - debounce" "$D/journal"'
check "конец эпизода в журнале с длительностью" 'grep -qE "ошибки декодера прекратились - эпизод длился [0-9]+ с" "$D/journal"'
check "учёт: corruption end с длительностью и папкой события" 'grep -qE ",ep2ch,corruption,end,,[0-9]+,corruption_[0-9_]+,d$" "$D/glitch_events/history.csv"'

echo "== не чаще раза в 5 минут (файл состояния)"
( source "$W/lib.sh" epch 720p60 >/dev/null 2>&1
  COOLDOWN_DIR="$W/epst"; mkdir -p "$COOLDOWN_DIR"; HISTORY_FILE="$W/epst/history.csv"
  DECODER_ALERT_INTERVAL=300; DECODER_EPISODE_GAP=30; f="$COOLDOWN_DIR/decoder_episode"
  r() { if decoder_episode_new >> "$W/ep.log" 2>&1; then echo new; else echo cont; fi; }
  echo "a $(r)"; echo "a2 $(r)"
  n=$EPOCHSECONDS; echo "$((n-100)) $((n-20)) 7" > "$f"; echo "b $(r) $(cat "$f")"
  n=$EPOCHSECONDS; echo "$((n-200)) $((n-60)) 7" > "$f"; echo "c $(r)"
  n=$EPOCHSECONDS; echo "$((n-301)) $((n-1)) 7" > "$f"; echo "d $(r)"
  echo "junk" > "$f"; echo "e $(r)" ) > "$W/ep.out" 2>&1
check "первая ошибка - алерт, та же секунда - нет" 'grep -qx "a new" "$W/ep.out" && grep -qx "a2 cont" "$W/ep.out"'
check "через 100 с после алерта - без алерта, время алерта то же, секунд с ошибками +1" 'grep -qE "^b cont [0-9]+ [0-9]+ 8$" "$W/ep.out"'
check "новая пачка через 200 с - без алерта, строка в журнал и skipped INTERVAL" 'grep -qx "c cont" "$W/ep.out" && grep -q "ошибки декодера снова - алерт был 200 с назад" "$W/ep.log" && grep -q ",epch,corruption,skipped,INTERVAL," "$W/epst/history.csv"'
check "продолжение без паузы - без строки в журнал" '[[ $(grep -c "ошибки декодера снова" "$W/ep.log") == 1 ]]'
check "через 301 с после алерта - снова алерт, даже без паузы" 'grep -qx "d new" "$W/ep.out"'
check "испорченный файл - алерт" 'grep -qx "e new" "$W/ep.out"'
check "нет файла состояния - без ошибок в журнале" '! grep -q "No such file" "$W/ep.out" "$W/ep.log"'

echo "== ошибки звукового декодера не считаются (15.11, blastpremier)"
( source "$W/lib.sh" rech 720p60 >/dev/null 2>&1
  m() { [[ "$1" =~ $DECODER_ERROR_RE && ! "$1" =~ $DECODER_AUDIO_RE ]] && echo yes || echo no; }
  echo "a $(m '[aist#0:0/aac @ 0x561f68e10a00] [dec:aac @ 0x561f692c8600] Error submitting packet to decoder: Invalid data found when processing input')"
  echo "b $(m '[aac @ 0x561f6931c240] Error submitting packet to decoder: Invalid data')"
  echo "c $(m '[vist#0:1/h264 @ 0x55] [dec:h264 @ 0x56] Error submitting packet to decoder: Invalid data found when processing input')"
  echo "d $(m '[h264 @ 0x5629c787a940] mmco: unref short failure')" ) > "$W/re.out" 2>&1
check "звук (aac) - не ошибка декодера" 'grep -qx "a no" "$W/re.out" && grep -qx "b no" "$W/re.out"'
check "видео (h264) - ошибка декодера" 'grep -qx "c yes" "$W/re.out" && grep -qx "d yes" "$W/re.out"'

echo "== ошибка декодера перед концом эфира - без алерта"
ev_case() {   # <папка> <состояние эфира через 1 с: DOWN / UP>
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  ( cd "$D" || exit 1; export STUB_OUT="$D"; source "$W/lib.sh" endch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    stream_url() { return 1; }; AFTER_SECONDS=2; DECODER_END_GRACE=3
    buffer_frames() { local f; for f in "$@"; do ff -f lavfi -i "color=c=gray:s=320x180" -frames:v 1 "$f"; done; }
    report_stream_state UP
    handle_event corruption; sleep 1; report_stream_state "$2"; sleep 5 ) > "$D/journal" 2>&1
}
ev_case enddown DOWN
check "эфир кончился за время ожидания - в группу ничего, в журнале причина" '! grep -q "^TEXT" "$W/enddown/tg" 2>/dev/null && grep -q "ошибка декодера перед концом эфира" "$W/enddown/journal"'
check "учёт: rejected STREAM_END" 'grep -q ",endch,corruption,rejected,STREAM_END," "$W/enddown/glitch_events/history.csv"'
ev_case endup UP
check "эфир идёт - «🧩 Ошибка декодера» после ожидания, время - момент события" 'grep -qE "^TEXT 🧩 Ошибка декодера \(потеря пакетов\)\|Канал: endch\|Время: 20[0-9-]+ [0-9:]+" "$W/endup/tg"'

# «Замолчавший» поток: отдаёт первые 6 с со скоростью эфира и держит соединение
cat > "$W/stall.py" <<'EOF'
import http.server, socketserver, sys, time
path, duration, upto, wdir = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
data = open(path, "rb").read(); rate = len(data) / duration
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(wdir + "/gets", "a").write("GET\n")
        self.send_response(200); self.send_header("Content-Type", "video/mp2t"); self.end_headers()
        t0, sent, stop = time.monotonic(), 0, int(upto * rate)
        try:
            while sent < stop:
                self.wfile.write(data[sent:sent + 16384]); sent += 16384
                ahead = sent / rate - (time.monotonic() - t0)
                if ahead > 0: time.sleep(ahead)
            self.wfile.flush(); time.sleep(3600)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *a): pass
class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
srv = S(("127.0.0.1", 0), H); open(wdir + "/port", "w").write(str(srv.server_address[1])); srv.serve_forever()
EOF

stall_case() {   # <папка> <с эталоном «Головы руки»: 1/0>
  local D="$1"; mkdir -p "$D"; (( $2 )) && cp "$REF" "$D/"
  python3 -I "$W/stall.py" "$MEDIA" "$MEDIA_DUR" 6 "$D" & local srv=$!
  for _ in $(seq 50); do [[ -s "$D/port" ]] && break; sleep 0.1; done
  cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$D/port")/x.ts"; source "$W/lib.sh" stallch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
DETECTOR_STALL_SECONDS=8
detector_loop & sleep 27
kill 0
EOF
  ( cd "$D" && setsid bash run.sh > journal 2>&1 )
  kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null
}

echo "== поток замолчал (соединение висит): сторож по пульсу «Головы руки»"
stall_case "$W/stall_ssim" 1
D="$W/stall_ssim"
check "«Голова рука» включена - пульс по SSIM" 'grep -q "lavfi.ssim.All=" "$D/glitch_events/detector_raw.log"'
check "сторож: «не выдаёт кадров», ffmpeg остановлен" 'grep -qE "ffmpeg детектора не выдаёт кадров [0-9]+ с" "$D/journal"'
check "детектор переподключился (второй запрос к потоку)" '(( $(wc -l < "$D/gets") >= 2 ))'
check "в журнале нет отчёта bash «Killed» с текстом цикла (1.27.1)" '! grep -qE "[0-9]+ Killed|while IFS= read -r line" "$D/journal"'

echo "== то же без эталона «Головы руки»: пульс по звуку"
stall_case "$W/stall_audio" 0
D="$W/stall_audio"
check "«Голова рука» выключена (SSIM нет)" '! grep -q "lavfi.ssim.All=" "$D/glitch_events/detector_raw.log"'
check "сторож сработал по звуку" 'grep -qE "ffmpeg детектора не выдаёт кадров [0-9]+ с" "$D/journal"'
check "детектор переподключился" '(( $(wc -l < "$D/gets") >= 2 ))'
check "в журнале нет отчёта bash «Killed» с текстом цикла (1.27.1)" '! grep -qE "[0-9]+ Killed|while IFS= read -r line" "$D/journal"'

echo "== неподвижная картинка 24 с: время детектора стоит, сторож молчит"
ff -loop 1 -framerate 60 -t 24 -i "$STILL" -f lavfi -t 24 -i "sine=frequency=440:sample_rate=48000" \
  -map 1:a -map 0:v -c:v libx264 -preset veryfast -b:v 3000k -minrate 3000k -maxrate 3000k -bufsize 3000k \
  -g 120 -keyint_min 120 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -b:a 128k -muxdelay 0 -muxrate 4000k -f mpegts "$W/static.ts"
python3 -I "$SERVE" "$W/static.ts" 24 "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
D="$W/static"; mkdir -p "$D"; cp "$REF" "$D/"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$W/port")/x.ts"; source "$W/lib.sh" statch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
DETECTOR_STALL_SECONDS=8
detector_loop & sleep 22
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null
check "картинка неподвижна (фриз пойман)" 'grep -q "\[EVENT\] freeze ->" "$D/journal"'
check "сторож не сработал" '! grep -q "не выдаёт кадров" "$D/journal"'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
rm -f "$W/drop.ts" "$W/drop2.ts" "$W/static.ts"   # /tmp - в памяти; журналы остаются для разбора
echo "итого: $PASS ok, $FAIL FAIL ($W)"
(( FAIL == 0 ))
