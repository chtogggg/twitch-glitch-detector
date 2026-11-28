#!/usr/bin/env bash
# Tests for 1.20.0: "after" from the ring buffer, repeated freeze frames, recorded clips,
# measurements (freeze centre fps / duration, low FPS dynamics), stale tmp cleanup.
# No network/Telegram: curl and streamlink are forbidden shims, the stream is a local HTTP server.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
FREEZE_TS="$MEDIA_DIR/freeze.ts"; STILL="$MEDIA_DIR/still.png"
FREEZE_DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FREEZE_TS")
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
dur() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null | cut -d. -f1; }

python3 -I "$SERVE" "$FREEZE_TS" "$FREEZE_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
P=$(cat "$W/port")

echo "== поток с фризом 12-16 с: детектор, буфер, событие, склейка"
D="$W/e2e"; mkdir -p "$D"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$P/x.ts"; source "$W/lib.sh" e2ech 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=8; GLITCH_COOLDOWN_NO_GAME=0
vision_check_freeze() { echo REAL_FREEZE; }
vision_check_low_fps() { echo NO_GAME; }
buffer_writer_loop & detector_loop & sleep 31
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
EVD=$(ls -d "$D"/glitch_events/freeze_* 2>/dev/null | head -1); MP4="$EVD/full_before_after.mp4"
check "фриз пойман: событие freeze" '[[ -n "$EVD" ]] && grep -q "\[EVENT\] freeze ->" "$D/journal"'
check "ролик склеен: «до» и «после» (длина >= 20 с, было ~12 с без «после»)" '[[ -f "$MP4" ]] && (( $(dur "$MP4") >= 20 ))'
FZ=$(nice -n 19 ffmpeg -nostdin -hide_banner -i "$MP4" -an -vf "freezedetect=n=-60dB:d=2" -f null - 2>&1 | grep -oE 'freeze_duration: [0-9.]+' | head -1 | cut -d' ' -f2)
check "фриз виден в ролике (застывшая картинка ${FZ:-нет} с)" '[[ -n "$FZ" ]] && awk -v d="$FZ" "BEGIN{exit !(d >= 3)}"'
check "склейка без ошибок (нет ADTS / Error muxing в events.log)" '! grep -qE "ADTS|Error muxing" "$D/glitch_events/events.log" 2>/dev/null'
check "куски убраны: нет buf_/aft_ в папке события и .after.* в glitch_events" '! ls "$EVD"/buf_*.ts "$EVD"/aft_*.ts >/dev/null 2>&1 && ! ls -d "$D"/glitch_events/.after.* >/dev/null 2>&1'
check "в группу: текст, фото, видео до/после" 'grep -q "^TEXT 🥶" "$D/tg" && grep -q "^PHOTO" "$D/tg" && grep -q "^VIDEO .*видео до/после$" "$D/tg"'
check "журнал: длительность фриза ~4 с с привязкой к событию" 'grep -qE "фриз закончился, длился [3-5](\.[0-9]+)? с \(freeze_" "$D/journal"'
GAP=$(grep -oE "самый длинный промежуток без них [0-9.]+" "$D/journal" | head -1 | awk "{print \$NF}")
check "журнал: замер в центре кадра - фриз в окне (самый длинный промежуток ${GAP:-нет} с >= 2)" '[[ -n "$GAP" ]] && awk -v g="$GAP" "BEGIN{exit !(g >= 2)}"'
check "measure.txt: freeze_duration и center_max_gap" 'grep -q "^freeze_duration: " "$EVD/measure.txt" && grep -q "^center_max_gap: " "$EVD/measure.txt"'
check "отпечаток кадра записан" '[[ $(wc -l < "$D/glitch_events/freeze_prints.txt") -ge 1 ]]'

echo "== событие отклонено vision - сборщик «после» останавливается"
D="$W/cancel"; mkdir -p "$D"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$P/x.ts"; source "$W/lib.sh" cnch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=8; FREEZE_MOTION_DELAY=0
vision_check_freeze() { echo STATIC_OK; }
buffer_writer_loop & sleep 9
handle_event freeze; sleep 5
ls -d glitch_events/.after.* >> state 2>/dev/null; echo "after5 \$(ls -d glitch_events/.after.* 2>/dev/null | wc -l)" >> state
sleep 9; echo "aft \$(find glitch_events -name 'aft_*' | wc -l)" >> state
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
check "отклонено vision" 'grep -q "vision-проверка отклонила" "$D/journal"'
check "через 5 с папки .after.* нет" 'grep -q "^after5 0$" "$D/state"'
check "копий «после» нет, видео нет" 'grep -q "^aft 0$" "$D/state" && ! grep -q "^VIDEO" "$D/tg" 2>/dev/null'
kill $SRV 2>/dev/null; wait $SRV 2>/dev/null

echo "== повторяющийся кадр"
D="$W/repeat"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" rpch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  AFTER_SECONDS=2; FREEZE_MOTION_DELAY=0; GLITCH_COOLDOWN_NO_GAME=0; GLITCH_COOLDOWN_IN_GAME=0
  buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
  vision_check_freeze() { echo x >> "$STUB_OUT/vision_calls"; echo REAL_FREEZE; }
  for IMG in "$FIXTURES/eslcs__freeze_20261019_142322.jpg" "$FIXTURES/eslcs__freeze_20261020_071903.jpg" "$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"; do
    export IMG; handle_event freeze; sleep 1.2
  done; sleep 6 ) > journal 2>&1
check "первый показ промо: vision и алерт" '[[ $(grep -c "^TEXT 🥶" tg) == 2 && $(wc -l < vision_calls) == 2 ]]'
check "второй показ (другой день, тот же кадр): «уже замирал раньше», без vision и алерта" 'grep -qE "этот кадр уже замирал раньше \(разница [0-9.]+ из 255, rpch freeze_" journal'
check "вердикт REPEAT в папке события" '[[ $(cat glitch_events/freeze_*/vision_verdict.txt | grep -c "REPEAT") == 1 ]]'
check "другой кадр (геймплей CS) - как обычно" 'grep -c "этот кадр уже замирал" journal | grep -qx 1'
check "отпечатков 3 (у повтора тоже)" '[[ $(wc -l < glitch_events/freeze_prints.txt) == 3 ]]'
cd "$W" || exit 1

echo "== отпечатки на реальных парах 18-20.10"
( source "$W/lib.sh" fpch 720p60 >/dev/null 2>&1; FREEZE_PRINTS_FILE="$W/fp.txt"
  pr() { frame_print "$FIXTURES/$1__$2.jpg"; }
  near() { : > "$FREEZE_PRINTS_FILE"; freeze_print_remember a "$(pr "$1" "$2")"; freeze_print_nearest "$(pr "$3" "$4")" | cut -d' ' -f1; }
  echo "promo $(near eslcs freeze_20261019_142322 eslcs freeze_20261020_071903)"
  echo "trailer $(near eslcs freeze_20261019_225607 eslcs freeze_20261018_225858)"
  echo "mathieu $(near eslcs freeze_20261020_091044 eslcs freeze_20261019_161504)"
  echo "promo_vs_trailer $(near eslcs freeze_20261019_142322 eslcs freeze_20261019_225607)"
  echo "promo_vs_cs $(near eslcs freeze_20261019_142322 cs2_paragon_ru freeze_20261010_190621)"
  echo "len $(pr eslcs freeze_20261019_142322 | wc -c)"
  now=$(date +%s); { echo "$((now - 40*86400)) old x $(pr eslcs freeze_20261019_142322)"; echo "$now new y $(pr cs2_paragon_ru freeze_20261010_190621)"; } > "$FREEZE_PRINTS_FILE"
  echo "old_ignored $(freeze_print_nearest "$(pr eslcs freeze_20261020_071903)" | cut -d' ' -f1)"
  freeze_prints_trim "$FREEZE_PRINTS_FILE" >/dev/null; echo "after_trim $(wc -l < "$FREEZE_PRINTS_FILE") $(cut -d' ' -f2 "$FREEZE_PRINTS_FILE")" ) > fp.out 2>&1
v() { awk -v k="$1" '$1==k{print $2}' fp.out; }
check "отпечаток - 1152 hex-символа" '[[ $(v len) == 1152 ]]'
check "промо 19.10/20.10: разница $(v promo) <= 8" 'awk -v d="$(v promo)" "BEGIN{exit !(d <= 8)}"'
check "трейлер 18.10/19.10: разница $(v trailer) <= 8" 'awk -v d="$(v trailer)" "BEGIN{exit !(d <= 8)}"'
check "«Désolé Mathieu» 19.10/20.10: разница $(v mathieu) <= 8" 'awk -v d="$(v mathieu)" "BEGIN{exit !(d <= 8)}"'
check "промо и трейлер - разные: $(v promo_vs_trailer) > 15" 'awk -v d="$(v promo_vs_trailer)" "BEGIN{exit !(d > 15)}"'
check "промо и геймплей CS - разные: $(v promo_vs_cs) > 15" 'awk -v d="$(v promo_vs_cs)" "BEGIN{exit !(d > 15)}"'
check "отпечаток старше 30 дней не учитывается" 'awk -v d="$(v old_ignored)" "BEGIN{exit !(d > 15)}"'
check "уборка убрала старый отпечаток, новый остался" 'grep -q "^after_trim 1 new$" fp.out'

echo "== vision фриза: второй вопрос «ролик или эфир» только для «не игра»"
( source "$W/lib.sh" vsch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"
  vision_ask() { local a; a=$(head -n1 "$W/q"); sed -i 1d "$W/q"; echo x >> "$W/calls"; [[ "$a" == "-" ]] || echo "$a"; }
  t() { printf '%s\n' "${@:2}" > "$W/q"; : > "$W/calls"; echo "$1 $(vision_check_freeze /dev/null 2>/dev/null) $(wc -l < "$W/calls")"; }
  t a "REAL_FREEZE NOGAME" CLIP CLIP
  t b "REAL_FREEZE NOGAME" CLIP LIVE
  t c "REAL_FREEZE NOGAME" LIVE
  t d "REAL_FREEZE GAME"
  t e "STATIC_OK NOGAME"
  t f -
  FREEZE_CLIP_CHECK=false; t g "REAL_FREEZE NOGAME"
  echo "vt $(vt_reject freeze CLIP)$(vt_reject freeze REPEAT)$(vt_reject freeze REAL_FREEZE)" ) > vs.out 2>&1
check "NOGAME, CLIP, CLIP -> CLIP (3 вопроса)" 'grep -qx "a CLIP 3" vs.out'
check "NOGAME, CLIP, LIVE -> REAL_FREEZE (одного CLIP мало)" 'grep -qx "b REAL_FREEZE 3" vs.out'
check "NOGAME, LIVE -> REAL_FREEZE (2 вопроса)" 'grep -qx "c REAL_FREEZE 2" vs.out'
check "GAME -> REAL_FREEZE без второго вопроса" 'grep -qx "d REAL_FREEZE 1" vs.out'
check "STATIC_OK -> STATIC_OK без второго вопроса" 'grep -qx "e STATIC_OK 1" vs.out'
check "vision недоступна -> VISION_DOWN (алерта нет, с 12.11)" 'grep -qx "f VISION_DOWN 1" vs.out'
check "FREEZE_CLIP_CHECK=false - второго вопроса нет" 'grep -qx "g REAL_FREEZE 1" vs.out'
check "--vision-test: CLIP и REPEAT - отклонения" 'grep -qx "vt 110" vs.out'
D="$W/clip"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" clch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"; AFTER_SECONDS=2; FREEZE_MOTION_DELAY=0
  buffer_frames() { local f; for f in "$@"; do cp "$FIXTURES/esl_dota2__freeze_20261019_070020.jpg" "$f"; done; }
  vision_check_freeze() { echo CLIP; }
  handle_event freeze; sleep 5 ) > journal 2>&1
check "CLIP: алерт не отправлен, причина в журнале" 'grep -q "отклонила (записанный ролик вне игры" journal && ! grep -q "^TEXT" tg 2>/dev/null'
cd "$W" || exit 1

echo "== замеры по буферу: застывшая картинка и живой поток"
mk_buf() {   # папка источник [длительность]
  local d="$1" src="$2" i=0 f; mkdir -p "$d/_buffer" "$d/glitch_events"
  if [[ "$src" == *.png ]]; then
    nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y -loop 1 -framerate 60 -t 12 -i "$src" -f lavfi -t 12 -i anullsrc=r=48000:cl=stereo \
      -map 1:a -map 0:v -c:v libx264 -preset veryfast -crf 18 -g 120 -keyint_min 120 -sc_threshold 0 -pix_fmt yuv420p -c:a aac "$d/src.ts"
  else
    nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y -i "$src" -t 12 -map 0:a -map 0:v -c copy "$d/src.ts"
  fi
  ( cd "$d/_buffer" && nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -i ../src.ts -c copy -map 0 -f segment -segment_time 2 -segment_format mpegts -reset_timestamps 1 buf_%03d.ts )
  for f in $(ls "$d/_buffer"/buf_*.ts | sort); do touch -d "-$(( 30 - i ))sec" "$f"; i=$((i+1)); done
}
mk_buf "$W/still" "$STILL"; mk_buf "$W/live" "$MEDIA_DIR/live.ts"
for k in still live; do
  ( cd "$W/$k" && source "$W/lib.sh" msch 720p60 >/dev/null 2>&1; echo "motion $(freeze_center_motion)"; echo "dyn $(low_fps_dynamics)" ) > "$W/$k.out" 2>&1
done
m() { awk -v k="$2" '$1==k{print $'"$3"'}' "$W/$1.out"; }
check "застывшая: в центре $(m still motion 2) кадров/с, промежуток $(m still motion 3) с - фриз" 'awk -v f="$(m still motion 2)" -v g="$(m still motion 3)" "BEGIN{exit !(f <= 1 && g >= 5)}"'
check "живой поток: в центре $(m live motion 2) кадров/с, промежуток $(m live motion 3) с - не фриз" 'awk -v f="$(m live motion 2)" -v g="$(m live motion 3)" "BEGIN{exit !(f >= 15 && g <= 1)}"'
check "застывшая: динамика $(m still dyn 2)% - малодинамичная" 'awk -v p="$(m still dyn 2)" "BEGIN{exit !(p != \"\" && p <= 5)}"'
check "живой поток: динамика $(m live dyn 2)% - движется" 'awk -v p="$(m live dyn 2)" "BEGIN{exit !(p >= 30)}"'
check "окно динамики - до 15 сегментов (~30 с, с доработки замеров), здесь весь буфер: $(m live dyn 4) с" 'awk -v w="$(m live dyn 4)" "BEGIN{exit !(w >= 8 && w <= 32)}"'
check "временные папки замеров убраны" '! ls -d "$W"/still/glitch_events/.motion.* "$W"/still/glitch_events/.dynamics.* >/dev/null 2>&1'

echo "== низкий FPS: замер динамики в журнал и measure.txt; картинка живая - решает vision"
D="$W/live"; cd "$D" || exit 1
i=0; for f in $(ls "$D/_buffer"/buf_*.ts | sort); do touch -d "-$(( 20 - i ))sec" "$f"; i=$((i+1)); done
( export STUB_OUT="$D"; source "$W/lib.sh" lfch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"; AFTER_SECONDS=2
  buffer_frames() { local f; for f in "$@"; do cp "$STILL" "$f"; done; }
  vision_check_low_fps() { echo NO_GAME; }
  write_low_fps_onset; handle_event low_fps "Измеренный fps: ~30"; sleep 8 ) > journal 2>&1
LEV=$(ls -d glitch_events/low_fps_* | head -1)
check "журнал: «замер - изменилось >=10% кадра в N% переходов»" 'grep -qE "замер - изменилось >=10% кадра в [0-9]+% переходов, настоящих кадров [0-9.]+/с" journal'
check "measure.txt: dynamics_pct" 'grep -q "^dynamics_pct: " "$LEV/measure.txt"'
check "алерт решает vision, как раньше (NO_GAME - отклонено)" 'grep -q "vision-проверка отклонила (игра не идёт" journal && ! grep -q "^TEXT" tg 2>/dev/null'
cd "$W" || exit 1

echo "== уборка временных папок и общий список отпечатков"
D="$W/hk"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
for n in .after.old .motion.old .dynamics.old .frames.old .after.new freeze_20200101_000000; do mkdir -p "glitch_events/$n"; done
for n in .after.old .motion.old .dynamics.old .frames.old freeze_20200101_000000; do touch -d '-20 min' "glitch_events/$n"; done
( source "$W/lib.sh" hkch 720p60 >/dev/null 2>&1; cleanup_stale_tmp ) > journal 2>&1
check "старые .after/.motion/.dynamics/.frames удалены" '[[ $(ls -d glitch_events/.after.old glitch_events/.motion.old glitch_events/.dynamics.old glitch_events/.frames.old 2>/dev/null | wc -l) == 0 ]]'
check "свежая .after и папки событий не тронуты" '[[ -d glitch_events/.after.new && -d glitch_events/freeze_20200101_000000 ]]'
check "GLITCH_SHARED_DIR - общий список отпечатков" '[[ "$(GLITCH_SHARED_DIR=/x/y bash -c "source \"$W/lib.sh\" a 720p60 >/dev/null 2>&1; echo \$FREEZE_PRINTS_FILE")" == /x/y/freeze_prints.txt ]]'
mkdir -p "$D/sup/detectors"; cd "$D/sup" || exit 1
printf '#!/bin/sh\nenv > "%s/env.out"\n' "$D" > fake.sh; chmod +x fake.sh
( source "$W/lib.sh" --channels x >/dev/null 2>&1; SCRIPT_PATH="$D/sup/fake.sh"; DETECTORS_DIR=./detectors; declare -gA SUP_PID SUP_QUALITY SUP_DIED_AT; start_channel spch 720p60 >/dev/null 2>&1; sleep 1 )
check "start_channel передаёт GLITCH_SHARED_DIR = detectors/.supervisor" 'grep -qx "GLITCH_SHARED_DIR=$D/sup/detectors/.supervisor" "$D/env.out"'
cd "$W" || exit 1

echo "== запреты"
check "настоящие curl/streamlink не вызывались" '[[ ! -s "$W/forbidden" ]]'
sleep 1
check "процессов тестов не осталось" '! pgrep -f "$W/" > /dev/null'
echo; echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
