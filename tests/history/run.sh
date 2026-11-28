#!/usr/bin/env bash
# Учёт событий (history.csv, 1.31.0): строка на исход каждого события, на смену
# состояния эфира и на отставание детектора; в режиме списка - общий файл в папке
# диспетчера; обрезка по размеру; перенос прошлых событий из журнала сервиса
# (tools/history_backfill.py). По учёту строится отчёт по каналам за месяц.
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены, vision и
# отправка подменены, поток для сквозных проверок - локальный HTTP-сервер.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
FREEZE_TS="$MEDIA_DIR/freeze.ts"
REF="$TESTS/../head_hand_ref.jpg"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_ALERT_CHANNELS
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
IMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
TS='[0-9]{8}_[0-9]{6}'                       # метка времени в имени папки события
NOW='20[0-9]{2}-[0-9]{2}-[0-9]{2} [0-9:]{8}' # время строки
row() { grep -qE "^$NOW,$2\$" "$1"; }        # <файл> <строка без времени, regex>
# Время строки события - то же, что в имени его папки.
time_matches_label() { awk -F, -v k="$2" '$3 == k && $7 != "" { t = $1; gsub(/[-: ]/, "", t); e = $7; sub(/^[a-z_]+_2/, "2", e); gsub(/_/, "", e); if (t != e) bad = 1; n++ } END { exit !(n > 0 && !bad) }' "$1"; }

echo "== строка учёта"
D="$W/add"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
H="$D/glitch_events/history.csv"
( source "$W/lib.sh" addch 720p60 >/dev/null 2>&1
  history_add freeze alert REAL_FREEZE "" freeze_20261110_101010 "2026-11-10 10:10:10"
  history_add low_fps end "" 42
  history_add stream down 'st,op x' '12s' '../evil,dir' ) > out 2>&1
check "файл - в папке событий канала, первая строка - заголовок" '[[ "$(head -n1 "$H")" == "time,channel,kind,result,reason,seconds,event,src" ]]'
check "заголовок один, строк три" '[[ $(grep -c "^time," "$H") == 1 && $(wc -l < "$H") == 4 ]]'
check "событие: время срабатывания, вердикт, папка" 'grep -qx "2026-11-10 10:10:10,addch,freeze,alert,REAL_FREEZE,,freeze_20261110_101010,d" "$H"'
check "без времени - текущее; длительность на месте" 'row "$H" "addch,low_fps,end,,42,,d"'
check "запятые, пробелы и пути в полях не ломают столбцы" 'row "$H" "addch,stream,down,stopx,12,evildir,d" && [[ -z "$(awk -F, "NF != 8" "$H")" ]]'
check "файл доступен на запись группе (664)" '[[ "$(stat -c %a "$H")" == 664 ]]'
( source "$W/lib.sh" addch 720p60 >/dev/null 2>&1; HISTORY_FILE="$D/no/such/dir/history.csv"; history_add freeze alert; echo "rc $?" ) > out2 2>&1
check "файл недоступен - молча, без ошибки в журнале" '[[ "$(cat out2)" == "rc 0" ]]'
check "в history_add и в ловушке остановки нет \$(...) (bash теряет сигнал при разборе)" \
  '! sed -n "/^history_add() {/,/^}/p" "$SRC" | grep -qF "\$(" && grep -q "^trap .log \"Остановка...\"; history_stream_stop; kill " "$SRC" && ! grep "^trap .log \"Остановка" "$SRC" | grep -qF "\$("'
cd "$W" || exit 1

echo "== режим списка: общий файл в папке диспетчера"
D="$W/shared"; mkdir -p "$D/sup" "$D/a/glitch_events" "$D/b/glitch_events"
for c in a b; do
  ( cd "$D/$c" && export GLITCH_SHARED_DIR="$D/sup" && source "$W/lib.sh" "ch$c" 720p60 >/dev/null 2>&1
    for i in $(seq 200); do history_add freeze rejected STATIC_OK "" "freeze_$i"; done ) &
done; wait
H="$D/sup/history.csv"
check "оба канала пишут в один файл, своего у каналов нет" '[[ $(grep -c ",cha,freeze," "$H") == 200 && $(grep -c ",chb,freeze," "$H") == 200 ]] && ! ls "$D"/[ab]/glitch_events/history.csv >/dev/null 2>&1'
check "одновременная запись не рвёт строки" '[[ -z "$(grep -v "^time," "$H" | awk -F, "NF != 8 || \$8 != \"d\"")" ]]'

ev() {   # <папка> <команды>: события канала evch, учёт - в $H
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ( export STUB_OUT="$D" IMG; source "$W/lib.sh" evch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; FREEZE_MOTION_DELAY=0; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_MINIMAP_CHECK=false
    GLITCH_COOLDOWN_NO_GAME=0; GLITCH_COOLDOWN_IN_GAME=0
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    low_fps_dynamics() { :; }
    eval "$2" ) > journal 2>&1
  cd "$W" || exit 1
  H="$D/glitch_events/history.csv"
}

echo "== события без vision"
ev black 'EVENT_SECONDS=4.27 handle_event blackscreen "Длительность: 4.3 с"; sleep 4'
check "чёрный экран: алерт, длительность черноты, папка события" 'row "$H" "evch,blackscreen,alert,,4.27,blackscreen_$TS,d"'
check "время строки - когда сработало (как в имени папки)" 'time_matches_label "$H" blackscreen'
check "одно событие - одна строка" '[[ $(grep -vc "^time," "$H") == 1 ]]'
ev muted 'ALERT_CHANNELS="other,more"; handle_event no_audio; sleep 4'
check "канал не в ALERT_CHANNELS - muted, а не alert" 'row "$H" "evch,no_audio,muted,,,no_audio_$TS,d" && ! grep -q ",alert," "$H"'
ev listed 'ALERT_CHANNELS="other,EvCh"; handle_event no_audio; sleep 4'
check "канал в ALERT_CHANNELS - alert" 'row "$H" "evch,no_audio,alert,,,no_audio_$TS,d"'

echo "== события с проверкой"
ev cut 'vision_check_corruption() { echo CUT; }; handle_event corruption_visual "Скачок кадров (scdet): 57.3 (порог 40)"; sleep 4'
check "рассыпание, vision: CUT - rejected с вердиктом" 'row "$H" "evch,corruption_visual,rejected,CUT,,corruption_visual_$TS,d"'
ev glitch 'CORRUPTION_VISUAL_ALERT=true; vision_check_corruption() { echo GLITCH; }; handle_event corruption_visual "Скачок кадров (scdet): 57.3 (порог 40)"; sleep 4'
check "рассыпание, vision: GLITCH - alert с вердиктом" 'row "$H" "evch,corruption_visual,alert,GLITCH,,corruption_visual_$TS,d" && grep -q "^TEXT 🧩" "$W/glitch/tg"'
ev replay 'vision_check_low_fps() { echo REPLAY; }; write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 6'
check "низкий FPS на повторе - rejected REPLAY" 'row "$H" "evch,low_fps,rejected,REPLAY,,low_fps_$TS,d"'
ev lowfps 'vision_check_low_fps() { echo REAL_FREEZE; }; write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 6'
check "низкий FPS подтверждён - alert" 'row "$H" "evch,low_fps,alert,REAL_FREEZE,,low_fps_$TS,d" && time_matches_label "$H" low_fps'
ev short 'LOW_FPS_MIN_ALERT_DURATION=4; vision_check_low_fps() { echo REAL_FREEZE; }; write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 1; rm -f "$LOW_FPS_STATE_FILE"; sleep 7'
check "просадка короче LOW_FPS_MIN_ALERT_DURATION - rejected SHORT, алерта нет" 'row "$H" "evch,low_fps,rejected,SHORT,,low_fps_$TS,d" && ! grep -q ",alert," "$H" && ! grep -q "^TEXT" "$W/short/tg" 2>/dev/null'
ev static 'vision_check_freeze() { echo STATIC_OK; }; handle_event freeze; sleep 5'
check "фриз на статичном экране - rejected STATIC_OK" 'row "$H" "evch,freeze,rejected,STATIC_OK,,freeze_$TS,d"'
ev repeat 'vision_check_freeze() { echo REAL_FREEZE; }; handle_event freeze; sleep 1.2; handle_event freeze; sleep 6'
check "фриз подтверждён - alert REAL_FREEZE" 'row "$H" "evch,freeze,alert,REAL_FREEZE,,freeze_$TS,d"'
check "тот же кадр замер снова - rejected REPEAT" 'row "$H" "evch,freeze,rejected,REPEAT,,freeze_$TS,d" && [[ $(grep -vc "^time," "$H") == 2 ]]'

echo "== пропала картинка игры"
ev glost 'GAME_LOST_CONFIRM_SECONDS=1; frame_dark_pct() { echo 97; }; vision_check_game_lost() { echo GAME_LOST; }; game_lost_watch() { :; }
  handle_event freeze; sleep 4; handle_event freeze; sleep 5'
check "первый тёмный фриз - строка game_lost alert с папкой game_lost_*" 'row "$H" "evch,game_lost,alert,,,game_lost_$TS,d"'
check "второй - freeze rejected GAME_LOST" 'row "$H" "evch,freeze,rejected,GAME_LOST,,freeze_$TS,d" && [[ $(grep -vc "^time," "$H") == 2 ]]'
ev glend 'GAME_LOST_POLL=1; frame_dark_pct() { echo 5; }; echo 1 > "$GAME_LOST_ACTIVE_FILE"; game_lost_watch $(( $(date +%s) - 30 ))'
check "картинка вернулась - game_lost end с длительностью" 'row "$H" "evch,game_lost,end,,3[0-9],,d"'

echo "== конец просадки FPS (fps_watch_loop на имитации -progress)"
F="$W/fw"; mkdir -p "$F/glitch_events"; cd "$F" || exit 1
( export STUB_OUT="$F"; source "$W/lib.sh" fwch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  FPS_POLL_INTERVAL=1; NOMINAL_FPS=60; LOW_FPS_THRESHOLD=54
  handle_event() { write_low_fps_alerted; }
  PF="$F/progress"; frame=0; us=1000000; printf 'frame=0\nout_time_us=1000000\n' > "$PF"
  ( for f in 30 30 30 30 60 60 60 60; do sleep 1; frame=$((frame+f)); us=$((us+1000000)); printf 'frame=%d\nout_time_us=%d\n' $frame $us >> "$PF"; done ) &
  fps_watch_loop "$PF" > log 2>&1 & wp=$!; sleep 11; kill $wp 2>/dev/null; wait 2>/dev/null )
H="$F/glitch_events/history.csv"
check "«FPS восстановился» - low_fps end с длительностью" 'grep -q "^TEXT ✅ FPS восстановился" tg && row "$H" "fwch,low_fps,end,,[0-9]+,,d"'
cd "$W" || exit 1
check "конец тишины, громкости и «Голова рука» тоже пишутся в учёт" \
  '[[ $(grep -cE "^ +history_add (no_audio|too_loud|head_hand) end( |\$)" "$SRC") == 4 ]]'

echo "== отставание детектора"
D="$W/lag"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
( source "$W/lib.sh" lagch 720p60 >/dev/null 2>&1
  DETECTOR_LAG_WINDOW=2; DETECTOR_LAG_CHECKS=2; DETECTOR_LAG_RECOVER_SECONDS=2; FPS_POLL_INTERVAL=5
  local_run() { local -a lag_hist=(); local lag_low=0 lag_ok_since=0 t=100 i step
    # 6 с поток идёт вдвое медленнее часов, потом - с обычной скоростью
    for i in $(seq 14); do
      step=1.1; (( i <= 6 )) && step=0.5
      t=$(awk -v t="$t" -v s="$step" 'BEGIN{print t + s}'); echo "$t" > "$DETECTOR_CLOCK_FILE"
      detector_speed_tick; sleep 1
    done
    [[ -f "$DETECTOR_LAG_FILE" ]] && echo "still lagging"
    stream_skip_mark 3; stream_skip_mark 2; }
  local_run ) > journal 2>&1
H="$D/glitch_events/history.csv"
check "скорость упала - lag start speed" 'row "$H" "lagch,lag,start,speed,,,d"'
check "догнал - lag end с длиной эпизода" 'row "$H" "lagch,lag,end,,[0-9]+,,d" && ! grep -q "still lagging" journal'
check "прыжок через куски потока - lag start skip, второй прыжок того же эпизода - без строки" '[[ $(grep -c ",lag,start,skip,,,d$" "$H") == 1 && $(grep -c ",lag,start," "$H") == 2 ]]'
check "порядок строк: start, end, start" '[[ "$(grep ",lag," "$H" | cut -d, -f4 | tr "\n" " ")" == "start end start " ]]'
cd "$W" || exit 1

echo "== эфир: начало, конец, состояние на старте и остановке"
D="$W/stream"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" stch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  STATE_POLL_INTERVAL=1
  report_stream_state UP; offline_monitor_loop > log 2>&1 & mp=$!
  sleep 2; report_stream_state DOWN; sleep 3; report_stream_state UP; sleep 2
  history_stream_stop; kill $mp; wait 2>/dev/null )
H="$D/glitch_events/history.csv"
check "эфир уже шёл при старте - stream up start" 'row "$H" "stch,stream,up,start,,,d"'
check "эфир закончился - stream down с папкой события" 'row "$H" "stch,stream,down,,,stream_down_$TS,d"'
check "эфир вернулся - stream up: сколько был офлайн и та же папка" \
  '[[ "$(awk -F, "\$3 == \"stream\" && \$4 == \"down\" && \$5 == \"\" {print \$7}" "$H")" == "$(awk -F, "\$3 == \"stream\" && \$4 == \"up\" && \$5 == \"\" {print \$7}" "$H")" ]] && row "$H" "stch,stream,up,,[1-6],stream_down_$TS,d"'
check "канал остановлен посреди эфира - stream down stop" 'row "$H" "stch,stream,down,stop,,,d"'
check "порядок строк: up start, down, up, down stop" '[[ "$(grep ",stream," "$H" | cut -d, -f4,5 | tr "\n" " ")" == "up,start down, up, down,stop " ]]'
D="$W/offline"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
( export STUB_OUT="$D"; source "$W/lib.sh" ofch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  STATE_POLL_INTERVAL=1
  report_stream_state DOWN; offline_monitor_loop > log 2>&1 & mp=$!
  sleep 2; history_stream_stop; report_stream_state UP; sleep 2; kill $mp; wait 2>/dev/null )
H="$D/glitch_events/history.csv"
check "канал офлайн при старте - stream down start, остановка офлайн - без строки" 'row "$H" "ofch,stream,down,start,,,d" && ! grep -q ",stop," "$H"'
check "эфир начался после такого старта - stream up без длительности" 'row "$H" "ofch,stream,up,,,,d" && [[ $(grep -vc "^time," "$H") == 2 ]]'
cd "$W" || exit 1

echo "== обрезка"
D="$W/trim"; mkdir -p "$D/glitch_events"; cd "$D" || exit 1
H="$D/glitch_events/history.csv"
( source "$W/lib.sh" trch 720p60 >/dev/null 2>&1
  for i in $(seq 10); do history_add freeze alert "" "" "freeze_$i"; done
  history_trim "$HISTORY_FILE"; echo "small $(wc -l < "$HISTORY_FILE")"
  chmod 600 "$HISTORY_FILE"; HISTORY_MAX_MB=0; HISTORY_KEEP_LINES=3; history_trim "$HISTORY_FILE"
  echo "trimmed $(wc -l < "$HISTORY_FILE") $(stat -c %a "$HISTORY_FILE")"
  HISTORY_KEEP_LINES=1; cleanup_stale_tmp; echo "hk $(wc -l < "$HISTORY_FILE")" ) > out 2>&1
check "меньше HISTORY_MAX_MB - не трогается" 'grep -qx "small 11" out'
check "больше - заголовок и последние HISTORY_KEEP_LINES строк, права 664" 'grep -qx "trimmed 4 664" out'
check "обрезка - в журнал" 'grep -q "\[disk\] .*history.csv больше 0 МБ - оставлены последние 3 строк" out'
check "уборка диска обрезает учёт сама" 'grep -qx "hk 2" out && [[ "$(head -n1 "$H")" == time,* && "$(tail -n1 "$H")" == *,freeze_10,d ]]'
check "временных файлов не осталось" '[[ "$(ls -A "$D/glitch_events" | grep -c "^history")" == 1 ]]'
cd "$W" || exit 1

echo "== сквозная: поток с фризом 12-16 с - алерт и конец фриза связаны папкой события"
python3 -I "$SERVE" "$FREEZE_TS" "$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FREEZE_TS")" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
P=$(cat "$W/port")
D="$W/e2e"; mkdir -p "$D"
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$P/x.ts"; source "$W/lib.sh" e2ech 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
AFTER_SECONDS=4; GLITCH_COOLDOWN_NO_GAME=0
vision_check_freeze() { echo REAL_FREEZE; }
vision_check_low_fps() { echo NO_GAME; }
buffer_writer_loop & detector_loop & sleep 27
kill 0
EOF
( cd "$D" && setsid bash run.sh > journal 2>&1 )
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
H="$D/glitch_events/history.csv"
EV=$(awk -F, '$3 == "freeze" && $4 == "alert" {print $7; exit}' "$H" 2>/dev/null)
check "фриз - alert REAL_FREEZE (${EV:-строки нет})" '[[ "$EV" == freeze_2* ]] && row "$H" "e2ech,freeze,alert,REAL_FREEZE,,$EV,d"'
check "конец фриза - end ~4 с с той же папкой события" 'row "$H" "e2ech,freeze,end,,[3-5](\.[0-9]+)?,$EV,d"'

echo "== сквозная: перед фризом ffmpeg прыгнул через куски потока - фриз не проверяется"
SKIP_LINE='[hls @ 0x55f4651c56c0] skipping 3 segments ahead, expired from playlists'
D="$W/skip"; mkdir -p "$D/glitch_events"; cp "$REF" "$D/"
python3 -I "$SERVE" "$FREEZE_TS" "$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FREEZE_TS")" "$D/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$D/port" ]] && break; sleep 0.1; done
cat > "$D/run.sh" <<EOF
cd "$D"; export STUB_OUT="$D" STUB_URL="http://127.0.0.1:$(cat "$D/port")/x.ts"; source "$W/lib.sh" skch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
GLITCH_COOLDOWN_NO_GAME=0; FPS_POLL_INTERVAL=4; DETECTOR_LAG_WINDOW=8
vision_check_freeze() { echo REAL_FREEZE; }
# Построчно в bash: mawk копит ввод из канала блоками, и строки не доходили бы вовремя.
ffmpeg() {
  if [[ " \$* " == *" -progress "* ]]; then
    local l d=0
    command ffmpeg "\$@" 2>&1 | while IFS= read -r l; do
      [[ \$d == 0 && "\$l" == *freezedetect.freeze_start* ]] && { echo '$SKIP_LINE'; d=1; }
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
kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
H="$D/glitch_events/history.csv"
check "прыжок - lag start skip" 'row "$H" "skch,lag,start,skip,,,d"'
check "фриз за прыжком - freeze skipped LAG, без alert и rejected" 'row "$H" "skch,freeze,skipped,LAG,,,d" && ! grep -qE ",freeze,(alert|rejected)," "$H"'

echo "== канал целиком: остановка посреди эфира закрывает эфир в учёте"
R="$W/stop"; mkdir -p "$R/shim2" "$R/glitch_events"; cp "$REF" "$R/"; cd "$R" || exit 1
python3 -I "$SERVE" "$MEDIA" "$MEDIA_DUR" "$R/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$R/port" ]] && break; sleep 0.1; done
printf '#!/bin/sh\necho "http://127.0.0.1:%s/x.ts"\n' "$(cat "$R/port")" > shim2/streamlink; chmod +x shim2/streamlink
H="$R/glitch_events/history.csv"
PATH="$R/shim2:$PATH" setsid bash "$SRC" stopch 720p60 > journal 2>&1 & RP=$!
for _ in $(seq 40); do grep -q ",stream,up,start," "$H" 2>/dev/null && break; sleep 0.5; done
check "канал запущен, эфир идёт - stream up start" 'row "$H" "stopch,stream,up,start,,,d"'
kill -TERM "$RP" 2>/dev/null
for _ in $(seq 20); do kill -0 "$RP" 2>/dev/null || break; sleep 0.5; done
check "TERM - в учёте stream down stop последней строкой" '[[ "$(tail -n1 "$H")" =~ ,stopch,stream,down,stop,,,d$ ]]'
kill -TERM -- "-$RP" 2>/dev/null; sleep 1; kill -KILL -- "-$RP" 2>/dev/null
kill "$SRV" 2>/dev/null; wait 2>/dev/null
cd "$W" || exit 1

echo "== перенос прошлых событий из журнала (tools/history_backfill.py)"
BF="$TESTS/../tools/history_backfill.py"
B="$W/backfill"; mkdir -p "$B/detectors/.supervisor"; cd "$B" || exit 1
HB="$B/detectors/.supervisor/history.csv"
# Строка журнала, как её отдаёт journalctl -o short-iso; тексты - из настоящего журнала.
j() { printf '2026-10-01T%s+05:00 host glitch-detector[1]: [2026-10-01 %s] %s\n' "$1" "$1" "$2"; }
{
  j 10:00:00 'twitch-glitch-detector v1.20.0 - список каналов: /x/channels.txt'
  j 10:00:00 '[диспетчер] запущен канал aaa (качество 720p60, папка ./detectors/aaa)'
  j 10:00:00 '[aaa] twitch-glitch-detector v1.20.0'
  j 10:00:01 '[диспетчер] запущен канал bbb (качество 720p60, папка ./detectors/bbb)'
  j 10:00:01 '[bbb] twitch-glitch-detector v1.20.0'
  j 10:00:02 '[aaa] [detect] обнаружен уже идущий стрим при старте монитора'
  j 10:00:03 '[bbb] [detect] канал офлайн при старте монитора (или уже был офлайн) - не считаем это концом трансляции'
  # фриз с алертом и его конец; конец фриза без папки события - строки нет
  j 10:01:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_100100'
  j 10:01:05 '[aaa] [detect] фриз закончился, длился 5.016 с (freeze_20261001_100100)'
  j 10:01:10 '[aaa] [EVENT] freeze_20261001_100100: vision-проверка подтвердила (REAL_FREEZE)'
  j 10:01:45 '[aaa] [EVENT] freeze_20261001_100100 склеен -> full_before_after.mp4'
  j 10:02:00 '[aaa] [detect] фриз закончился, длился 8.433 с'
  # отказы: vision, вторая модель, короткая просадка, повтор кадра
  j 10:03:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_100300'
  j 10:03:08 '[aaa] [EVENT] freeze_20261001_100300: vision-проверка отклонила (похоже на законно статичный экран (скорборд/меню/загрузка/баннер)), алерт не отправлен'
  j 10:04:00 '[aaa] [EVENT] low_fps -> ./glitch_events/low_fps_20261001_100400 (Измеренный fps: ~50 (номинал ~60, порог 54, 3 проверок подряд))'
  j 10:04:11 '[aaa] [EVENT] low_fps_20261001_100400: vision-проверка отклонила (вторая модель gpt-5.4 ответила REPLAY (первая - подтвердила)), алерт не отправлен'
  j 10:05:00 '[aaa] [EVENT] low_fps -> ./glitch_events/low_fps_20261001_100500 (Измеренный fps: ~50 (номинал ~60, порог 54, 3 проверок подряд))'
  j 10:05:09 '[aaa] [EVENT] low_fps_20261001_100500: vision-проверка подтвердила (GLITCH)'
  j 10:05:12 '[aaa] [EVENT] low_fps_20261001_100500: просадка длилась меньше 10с, алерт не отправлен (см. LOW_FPS_MIN_ALERT_DURATION)'
  j 10:06:00 '[aaa] [EVENT] low_fps -> ./glitch_events/low_fps_20261001_100600 (Измеренный fps: ~41 (номинал ~60, порог 54, 3 проверок подряд))'
  j 10:06:10 '[aaa] [EVENT] low_fps_20261001_100600: vision-проверка подтвердила (GLITCH)'
  j 10:06:20 '[aaa] [EVENT] low_fps_20261001_100600: видео отправлю вместе с «FPS восстановился»'
  j 10:08:05 '[aaa] [detect] low_fps восстановился, держался 2м 05с'
  j 10:09:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_100900'
  j 10:09:03 '[aaa] [EVENT] freeze_20261001_100900: этот кадр уже замирал раньше (разница 2.3 из 255, aaa freeze_20261001_100100) - повторяющийся ролик, алерт не отправлен'
  # фриз, переименованный в «пропала картинка игры», и фриз за ним
  j 10:10:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_101000'
  j 10:10:15 '[aaa] [EVENT] game_lost_20261001_101000: пропала картинка игры (тёмных пикселей 96%, vision подтвердила)'
  j 10:10:20 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_101020'
  j 10:10:25 '[aaa] [EVENT] freeze_20261001_101020: картинка игры уже пропала раньше - повторный алерт не шлю'
  j 10:10:40 '[aaa] [EVENT] game_lost_20261001_101000 склеен -> full_before_after.mp4'
  j 10:11:00 '[aaa] [detect] картинка игры вернулась, пропадала 45с'
  # события без проверки vision
  j 10:12:00 '[aaa] [EVENT] blackscreen -> ./glitch_events/blackscreen_20261001_101200 (Длительность: 4.7 с)'
  j 10:12:30 '[aaa] [EVENT] no_audio -> ./glitch_events/no_audio_20261001_101230'
  j 10:12:40 '[aaa] [EVENT] head_hand -> ./glitch_events/head_hand_20261001_101240 (Совпадение с эталоном (SSIM): 0.950944 (порог 0.80))'
  j 10:12:50 '[aaa] [EVENT] too_loud -> ./glitch_events/too_loud_20261001_101250 (Уровень (RMS): ~-5.676570дБ (порог -8дБ, 6 проверок подряд))'
  j 10:12:55 '[aaa] [EVENT] corruption -> ./glitch_events/corruption_20261001_101255'
  j 10:13:00 '[aaa] [EVENT] corruption_visual -> ./glitch_events/corruption_visual_20261001_101300 (Скачок кадров (scdet): 49.920 (порог 40))'
  j 10:13:02 '[aaa] [EVENT] corruption_visual_20261001_101300: отклонено без vision (локальная модель: порчи на кадре нет (вероятность брака 0.000, порог 0.01)), алерт не отправлен'
  # отставание; строка исходника, попавшая в журнал без метки времени, - не событие
  j 10:14:00 '[aaa] [detect] детектор отстаёт от эфира (скорость 0.87) - фризы и низкий FPS не шлём, пока не догонит'
  printf '2026-10-01T10:14:05+05:00 host glitch-detector[1]:                     log "[detect] freeze, пока детектор отстаёт от эфира (скорость x) - не шлём";\n'
  j 10:14:10 '[aaa] [detect] freeze, пока детектор отстаёт от эфира (скорость 0.69) - не шлём'
  j 10:14:20 '[aaa] [detect] fps ~23, пока детектор отстаёт от эфира - не считаем просадкой'
  j 10:15:30 '[aaa] [detect] детектор догнал эфир (скорость 1.06) - фризы и низкий FPS снова шлём'
  j 10:16:00 '[aaa] [detect] детектор отстаёт от эфира: поток не успевает скачиваться, ffmpeg пропустил 3 сегм. - фризы и низкий FPS не шлём, пока не догонит'
  # конец и начало эфира
  j 10:20:10 '[aaa] [EVENT] stream_down -> ./glitch_events/stream_down_20261001_102010 (закончилась ~2026-10-01 10:20:00, замечено 2026-10-01 10:20:10)'
  j 10:25:00 '[aaa] [EVENT] stream_up -> началась, перерыв был 5м 00с (./glitch_events/stream_down_20261001_102010)'
  # незнакомая причина отказа; событие без исхода (канал остановили посреди проверки)
  j 10:26:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_102600'
  j 10:26:05 '[aaa] [EVENT] freeze_20261001_102600: vision-проверка отклонила (совсем новая причина 42), алерт не отправлен'
  j 10:27:00 '[aaa] [EVENT] freeze -> ./glitch_events/freeze_20261001_102700'
  printf '2026-10-01T10:27:05+05:00 host glitch-detector[1]: [] [aaa] Остановка...\n'
  printf '2026-10-01T10:27:06+05:00 host glitch-detector[1]: Terminated\n'
  # bbb: эфир начался, канал упал без «Остановка...» и перезапущен, потом сервер перезагрузили
  j 10:30:00 '[bbb] [EVENT] stream_up -> началась, перерыв был 5с ()'
  j 10:40:00 '[cpu] загрузка 12%'
  j 10:40:07 '[диспетчер] запущен канал bbb (качество 720p60, папка ./detectors/bbb)'
  j 10:40:07 '[bbb] twitch-glitch-detector v1.20.0'
  j 10:40:09 '[bbb] [detect] обнаружен уже идущий стрим при старте монитора'
  j 10:50:00 '[bbb] [buffer] сегмент записан'
  printf -- '-- Boot 4280c49d827e4559baa3da0e05a9a1c0 --\n'
  # версия, где алерты по умолчанию шли только с трёх каналов: у остальных - muted
  j 11:00:00 'twitch-glitch-detector v1.24.0 - список каналов: /x/channels.txt'
  j 11:00:00 '[mmm] twitch-glitch-detector v1.24.0'
  j 11:00:01 '[cs2_paragon_ru] twitch-glitch-detector v1.24.0'
  j 11:00:02 '[mmm] [detect] обнаружен уже идущий стрим при старте монитора'
  j 11:00:03 '[cs2_paragon_ru] [detect] обнаружен уже идущий стрим при старте монитора'
  j 11:01:00 '[mmm] [EVENT] no_audio -> ./glitch_events/no_audio_20261001_110100'
  j 11:01:00 '[cs2_paragon_ru] [EVENT] no_audio -> ./glitch_events/no_audio_20261001_110100'
  j 11:02:00 '[mmm] [EVENT] freeze -> ./glitch_events/freeze_20261001_110200'
  j 11:02:00 '[mmm] [EVENT] blackscreen -> ./glitch_events/blackscreen_20261001_110200 (Длительность: 7 с)'
  j 11:02:09 '[mmm] [EVENT] freeze_20261001_110200: vision-проверка подтвердила (REAL_FREEZE)'
  j 11:02:40 '[mmm] [EVENT] freeze_20261001_110200 склеен -> full_before_after.mp4'
  j 11:10:00 '[диспетчер] канал mmm убран из списка - остановлен'
  j 11:10:00 '[mmm] Остановка...'
  j 11:59:58 '[bot] /status от 123'
  # версия, которая ведёт учёт сама: её строки из журнала не переносятся
  j 12:00:00 'twitch-glitch-detector v1.31.0 - список каналов: /x/channels.txt'
  j 12:00:00 '[nnn] twitch-glitch-detector v1.31.0'
  j 12:00:02 '[nnn] [detect] обнаружен уже идущий стрим при старте монитора'
  j 12:01:00 '[nnn] [EVENT] no_audio -> ./glitch_events/no_audio_20261001_120100'
  j 12:10:00 '[nnn] [buffer] сегмент записан'
} > journal.txt
cat > expected.csv <<'EOF'
2026-10-01 10:00:02,aaa,stream,up,start,,,j
2026-10-01 10:00:03,bbb,stream,down,start,,,j
2026-10-01 10:01:00,aaa,freeze,alert,REAL_FREEZE,,freeze_20261001_100100,j
2026-10-01 10:01:05,aaa,freeze,end,,5.016,freeze_20261001_100100,j
2026-10-01 10:03:00,aaa,freeze,rejected,STATIC_OK,,freeze_20261001_100300,j
2026-10-01 10:04:00,aaa,low_fps,rejected,REPLAY,,low_fps_20261001_100400,j
2026-10-01 10:05:00,aaa,low_fps,rejected,SHORT,,low_fps_20261001_100500,j
2026-10-01 10:06:00,aaa,low_fps,alert,GLITCH,,low_fps_20261001_100600,j
2026-10-01 10:08:05,aaa,low_fps,end,,125,,j
2026-10-01 10:09:00,aaa,freeze,rejected,REPEAT,,freeze_20261001_100900,j
2026-10-01 10:10:00,aaa,game_lost,alert,,,game_lost_20261001_101000,j
2026-10-01 10:10:20,aaa,freeze,rejected,GAME_LOST,,freeze_20261001_101020,j
2026-10-01 10:11:00,aaa,game_lost,end,,45,,j
2026-10-01 10:12:00,aaa,blackscreen,alert,,4.7,blackscreen_20261001_101200,j
2026-10-01 10:12:30,aaa,no_audio,alert,,,no_audio_20261001_101230,j
2026-10-01 10:12:40,aaa,head_hand,alert,,,head_hand_20261001_101240,j
2026-10-01 10:12:50,aaa,too_loud,alert,,,too_loud_20261001_101250,j
2026-10-01 10:12:55,aaa,corruption,alert,,,corruption_20261001_101255,j
2026-10-01 10:13:00,aaa,corruption_visual,rejected,LOCAL_NO_BRAK,,corruption_visual_20261001_101300,j
2026-10-01 10:14:00,aaa,lag,start,speed,,,j
2026-10-01 10:14:10,aaa,freeze,skipped,LAG,,,j
2026-10-01 10:14:20,aaa,low_fps,skipped,LAG,,,j
2026-10-01 10:15:30,aaa,lag,end,,90,,j
2026-10-01 10:16:00,aaa,lag,start,skip,,,j
2026-10-01 10:20:00,aaa,stream,down,,,stream_down_20261001_102010,j
2026-10-01 10:25:00,aaa,stream,up,,300,stream_down_20261001_102010,j
2026-10-01 10:26:00,aaa,freeze,rejected,,,freeze_20261001_102600,j
2026-10-01 10:27:05,aaa,stream,down,stop,,,j
2026-10-01 10:30:00,bbb,stream,up,,,,j
2026-10-01 10:40:00,bbb,stream,down,stop,,,j
2026-10-01 10:40:09,bbb,stream,up,start,,,j
2026-10-01 10:50:00,bbb,stream,down,stop,,,j
2026-10-01 11:00:02,mmm,stream,up,start,,,j
2026-10-01 11:00:03,cs2_paragon_ru,stream,up,start,,,j
2026-10-01 11:01:00,cs2_paragon_ru,no_audio,alert,,,no_audio_20261001_110100,j
2026-10-01 11:01:00,mmm,no_audio,muted,,,no_audio_20261001_110100,j
2026-10-01 11:02:00,mmm,blackscreen,muted,,7,blackscreen_20261001_110200,j
2026-10-01 11:02:00,mmm,freeze,muted,REAL_FREEZE,,freeze_20261001_110200,j
2026-10-01 11:10:00,mmm,stream,down,stop,,,j
2026-10-01 11:59:58,cs2_paragon_ru,stream,down,stop,,,j
EOF
bf() { python3 -I "$BF" --journal journal.txt "$@"; }
bf --dry-run > dry.out 2>&1
check "--dry-run: сводка есть, файл не создан" 'grep -q "^строк учёта из журнала: 40; новых 40, уже были 0" dry.out && [[ ! -e "$HB" ]]'
bf > run1.out 2>&1
check "файл создан в папке диспетчера: заголовок как у детектора, права 664" '[[ "$(head -n1 "$HB")" == "$(head -n1 "$W/add/glitch_events/history.csv")" && "$(stat -c %a "$HB")" == 664 ]]'
check "строки из журнала - ровно ожидаемые (каждый вид события, исход, эфир, отставание)" 'diff <(tail -n +2 "$HB" | sort) <(sort expected.csv) > diff.out'
[[ -s diff.out ]] && sed 's/^/       /' diff.out
check "строки идут по времени, столбцов восемь" 'tail -n +2 "$HB" | cut -d, -f1 | sort -c && [[ -z "$(awk -F, "NF != 8" "$HB")" ]]'
check "канал вне списка ALERT_CHANNELS на 1.23-1.25 - muted, канал из списка - alert" 'grep -q ",mmm,no_audio,muted," "$HB" && grep -q ",cs2_paragon_ru,no_audio,alert," "$HB"'
check "строка исходника в журнале и конец фриза без папки строк не дают" '[[ $(grep -c ",freeze,skipped," "$HB") == 1 && $(grep -c ",freeze,end," "$HB") == 1 ]]'
check "версия с собственным учётом не переносится, счётчик в сводке" '! grep -q ",nnn," "$HB" && grep -q "ведут учёт сами: 2$" run1.out'
check "событие без исхода пропущено и названо в сводке" '! grep -q "freeze_20261001_102700" "$HB" && grep -q "без исхода в журнале, пропущено: 1; например: aaa freeze_20261001_102700" run1.out'
check "незнакомая причина отказа - строка без кода и предупреждение" 'grep -q "незнакомая причина отказа (1), записана без кода: .*совсем новая причина N" run1.out'
cp "$HB" before.csv; bf > run2.out 2>&1
check "повторный запуск ничего не дописывает" 'grep -q "новых 0, уже были 40" run2.out && cmp -s "$HB" before.csv'

mkdir -p cut/detectors/.supervisor
printf '%s\n' "time,channel,kind,result,reason,seconds,event,src" "2026-10-01 10:12:45,aaa,no_audio,end,,15,,d" > cut/detectors/.supervisor/history.csv
( cd cut && python3 -I "$BF" --journal ../journal.txt > ../cut.out 2>&1 )
HC="$B/cut/detectors/.supervisor/history.csv"
check "позже первой строки детектора (d) журнал не переносится, раньше - переносится" 'grep -q "no_audio_20261001_101230,j$" "$HC" && ! grep -q "too_loud_20261001_101250" "$HC" && ! grep -q "^2026-10-01 1[12]:.*,j$" "$HC"'
check "строка детектора и заголовок на месте, заголовок один" '[[ "$(sed -n 2p "$HC")" == "2026-10-01 10:12:45,aaa,no_audio,end,,15,,d" && $(grep -c "^time," "$HC") == 1 ]]'

# Конец журнала: исход последних событий ещё не записан - они ждут следующего запуска.
mkdir -p tail/detectors/.supervisor
{
  j 09:00:00 'twitch-glitch-detector v1.20.0 - список каналов: /x/channels.txt'
  j 09:00:00 '[ppp] twitch-glitch-detector v1.20.0'
  j 09:00:02 '[ppp] [detect] обнаружен уже идущий стрим при старте монитора'
  j 09:10:00 '[ppp] [EVENT] no_audio -> ./glitch_events/no_audio_20261001_091000'
  j 09:12:00 '[ppp] [detect] low_fps восстановился, держался 19с'
} > tail.txt
HT="$B/tail/detectors/.supervisor/history.csv"
( cd tail && python3 -I "$BF" --journal - < ../tail.txt > ../tail1.out 2>&1 )
check "последние 5 минут журнала не переносятся (журнал со stdin)" '[[ $(wc -l < "$HT") == 2 ]] && grep -q ",ppp,stream,up,start,,,j$" "$HT" && grep -q "^ждут исхода (последние 300 с журнала): 1" tail1.out'
j 09:30:00 '[ppp] [buffer] сегмент записан' >> tail.txt
( cd tail && python3 -I "$BF" --journal - < ../tail.txt > ../tail2.out 2>&1 )
check "журнал вырос - дописано только новое" 'grep -q "новых 2, уже были 1" tail2.out && [[ $(wc -l < "$HT") == 4 ]] && grep -q "^2026-10-01 09:10:00,ppp,no_audio,alert,,,no_audio_20261001_091000,j$" "$HT" && grep -q "^2026-10-01 09:12:00,ppp,low_fps,end,,19,,j$" "$HT"'
# Журнал прочитан с более позднего места: строки о начале перерыва в нём уже нет, длина
# перерыва берётся из текста и расходится с записанной - та же строка второй раз не пишется.
grep -v "stream_down -> " journal.txt | sed 's/перерыв был 5м 00с/перерыв был 4м 50с/' > later.txt
cp "$HB" before.csv; python3 -I "$BF" --journal later.txt > later.out 2>&1
check "та же строка с другими секундами не дописывается" 'grep -q "новых 0, уже были 39" later.out && cmp -s "$HB" before.csv && [[ $(grep -c ",aaa,stream,up,,300,stream_down_20261001_102010,j$" "$HB") == 1 ]]'
( mkdir -p empty && cd empty && python3 -I "$BF" --journal ../journal.txt > ../nodir.out 2>&1 ); RC=$?
check "нет папки диспетчера - отказ, ничего не создано" '(( RC != 0 )) && grep -q "нет папки" nodir.out && [[ -z "$(ls -A empty)" ]]'
cd "$W" || exit 1

echo "== отчёт по каналам (tools/history_report.py)"
RP="$TESTS/../tools/history_report.py"
R="$W/report"; mkdir -p "$R/detectors/.supervisor"; cd "$R" || exit 1
# Учёт за три дня: aaa в списке алертов, mmm - нет, old был в эфире только до периода.
cat > detectors/.supervisor/history.csv <<'CSV'
time,channel,kind,result,reason,seconds,event,src
2026-10-30 10:00:00,aaa,freeze,alert,REAL_FREEZE,,freeze_20261030_100000,j
2026-11-05 09:00:00,old,stream,up,,,,j
2026-11-05 10:00:00,aaa,no_audio,alert,,,no_audio_20261105_100000,j
2026-11-05 11:00:00,old,stream,down,,,,j
2026-11-07 22:00:00,aaa,stream,up,,90000,,d
2026-11-07 23:50:00,aaa,low_fps,alert,REAL_FREEZE,,low_fps_20261107_235000,d
2026-11-08 00:10:00,aaa,low_fps,end,,1200,,d
2026-11-08 00:30:00,aaa,freeze,end,,4,freeze_20261108_003000,d
2026-11-08 00:30:00,aaa,freeze,alert,REAL_FREEZE,,freeze_20261108_003000,d
2026-11-08 00:40:00,aaa,freeze,rejected,STATIC_OK,,freeze_20261108_004000,d
2026-11-08 00:40:02,aaa,freeze,end,,2,freeze_20261108_004000,d
2026-11-08 00:50:00,aaa,freeze,rejected,REPEAT,,freeze_20261108_005000,d
2026-11-08 00:55:00,aaa,freeze,rejected,,,freeze_20261108_005500,d
2026-11-08 01:00:00,aaa,freeze,skipped,LAG,,freeze_20261108_010000,d
2026-11-08 01:10:00,aaa,low_fps,alert,REAL_FREEZE,,low_fps_20261108_011000,d
2026-11-08 01:11:00,aaa,low_fps,rejected,NO_GAME,,low_fps_20261108_011100,d
2026-11-08 01:15:00,aaa,low_fps,end,,300,,d
2026-11-08 01:30:00,aaa,low_fps,end,,60,,d
2026-11-08 01:40:00,aaa,blackscreen,alert,,48,blackscreen_20261108_014000,d
2026-11-08 02:00:00,aaa,stream,down,,,,d
time,channel,kind,result,reason,seconds,event,src
2026-11-08 02:05:00,aaa,stream,up,,300,,d
2026-11-08 03:00:00,aaa,stream,down,stop,,,d
2026-11-08 03:00:30,aaa,stream,up,start,,,d
2026-11-08 03:10:00,aaa,low_fps,alert,REAL_FREEZE,,low_fps_20261108_031000,d
2026-11-08 04:00:00,aaa,low_fps,end,,30,,d
2026-11-08 04:00:30,aaa,stream,down,,,,d
обрывок строки,aaa,freeze
не время,aaa,freeze,alert,REAL_FREEZE,,freeze_x,d
2026-11-08 23:00:00,aaa,stream,up,,68370,,d
2026-11-08 23:30:00,aaa,lag,start,,,,d
2026-11-08 23:40:00,aaa,lag,end,,600,,d
2026-11-09 00:30:00,aaa,lag,start,,,,d
2026-11-09 01:00:00,aaa,stream,down,,,,d
2026-11-09 00:10:00,aaa,head_hand,alert,,,head_hand_20261109_001000,d
2026-11-09 10:00:00,mmm,stream,up,start,,,d
2026-11-09 10:20:00,mmm,freeze,muted,REAL_FREEZE,,freeze_20261109_102000,d
2026-11-09 10:20:06,mmm,freeze,end,,6,freeze_20261109_102000,d
2026-11-09 10:30:00,mmm,corruption_visual,rejected,CUT,,corruption_visual_20261109_103000,d
2026-11-09 10:30:00,mmm,stream,down,,,,d
2026-11-09 10:36:00,mmm,stream,up,,360,,d
2026-11-09 11:00:00,mmm,stream,down,,,,d
2026-11-10 11:00:00,aaa,stream,up,,122400,,d
2026-11-10 11:30:00,aaa,too_loud,alert,,,too_loud_20261110_113000,d
2026-11-10 12:30:00,aaa,freeze,alert,REAL_FREEZE,,freeze_20261110_123000,d
CSV
python3 -I "$RP" --out out --days 3 --now "2026-11-10 12:00:00" > run.out 2>&1; RC=$?
check "отчёт собран из учёта в папке диспетчера, пять файлов" '(( RC == 0 )) && [[ "$(ls out | tr "\n" " ")" == "alerts.json channels.json daily.json kinds.json reasons.json " ]]'
check "сводка: период, эфир, проблемы" 'grep -q "^период: 2026-11-08 - 2026-11-10, каналов: 2$" run.out && grep -q "^эфир 7.8 ч, проблем 7 (в группу 6, без отправки 1), отклонено 5, пропущено 1, обрывов 2$" run.out'
# Проверки таблиц: строка "ok|FAIL <название>" на каждую; t - таблицы, one() - поля единственной строки.
rep_checks() { python3 -I - "$1" <<'PY'
import json, sys
t = {n: json.load(open(f"{sys.argv[1]}/{n}.json", encoding="utf-8")) for n in ("channels", "daily", "kinds", "reasons", "alerts")}
def rows(name, **kw):
    return [x for x in t[name] if all(x[k] == v for k, v in kw.items())]
def one(name, fields, **kw):
    r = rows(name, **kw)
    assert len(r) == 1, f"строк {len(r)}"
    return [r[0][f] for f in fields.split()]
checks = [
    ("каналы: строка `all` первая, канала вне периода нет",
     lambda: [x["channel"] for x in t["channels"]], ["all", "aaa", "mmm"]),
    ("эфир: начало до периода обрезано, незакрытый интервал идёт до момента отчёта",
     lambda: one("channels", "air_hours", channel="aaa"), [6.9]),
    ("трансляции: обрыв и перезапуск канала не начинают новую",
     lambda: one("channels", "broadcasts breaks", channel="aaa"), [3, 1]),
    ("исходы событий: в группу, без отправки, отклонено, пропущено",
     lambda: one("channels", "confirmed alerts muted rejected skipped", channel="aaa"), [6, 6, 0, 4, 1]),
    ("события после момента отчёта не считаются; неделя и неделя до неё - шире периода",
     lambda: one("channels", "confirmed_7d confirmed_prev7d", channel="aaa"), [8, 1]),
    ("на 100 часов эфира; эфира меньше часа - без оценки",
     lambda: one("channels", "per_100h", channel="aaa") + one("channels", "air_hours per_100h", channel="mmm"), [87.0, 0.9, None]),
    ("канал не в списке алертов: проблема без отправки, обрыв эфира",
     lambda: one("channels", "confirmed alerts muted rejected broadcasts breaks", channel="mmm"), [1, 0, 1, 1, 1, 1]),
    ("строка `all` - сумма по каналам",
     lambda: one("channels", "air_hours broadcasts breaks confirmed alerts muted rejected skipped per_100h confirmed_7d", channel="all"),
     [7.8, 4, 2, 7, 6, 1, 5, 1, 89.7, 9]),
    ("период и момент отчёта в каждой строке каналов",
     lambda: sorted({(x["period_from"], x["period_to"], x["generated"]) for x in t["channels"]}),
     [("2026-11-08", "2026-11-10", "2026-11-10 12:00")]),
    ("отставание детектора: с концом и без него (до конца эфира)",
     lambda: one("channels", "lag_min", channel="aaa") + one("channels", "lag_min", channel="all"), [40.0, 40.0]),
    ("длительность проблем: конец с папкой (до и после исхода), без папки, чёрный экран",
     lambda: [one("kinds", "problem_min", channel="aaa", kind=k)[0] for k in ("freeze", "low_fps", "blackscreen")], [0.1, 5.0, 0.8]),
    ("конец отклонённого события, чужой эпизод и проблема до периода длительность не дают",
     lambda: one("channels", "problem_min", channel="aaa") + one("channels", "problem_min", channel="all"), [5.9, 6.0]),
    ("по дням: эфир через полночь делится между днями",
     lambda: [one("daily", "air_hours", channel="aaa", day=d)[0] for d in ("2026-11-08", "2026-11-09", "2026-11-10")], [4.9, 1.0, 1.0]),
    ("по дням: исходы и проблемы по типам",
     lambda: one("daily", "confirmed rejected skipped breaks freeze low_fps blackscreen head_hand", channel="aaa", day="2026-11-08"),
     [4, 4, 1, 1, 1, 2, 1, 0]),
    ("по дням: у `all` есть каждый день, у канала - только дни с эфиром или событиями",
     lambda: [len(rows("daily", channel=c)) for c in ("all", "aaa", "mmm")], [3, 3, 1]),
    ("по дням: `all` за день - сумма каналов",
     lambda: one("daily", "air_hours confirmed alerts muted rejected breaks freeze head_hand", channel="all", day="2026-11-09"),
     [1.9, 2, 1, 1, 1, 1, 1, 1]),
    ("типы событий: исходы по типу, пустых строк нет",
     lambda: one("kinds", "confirmed alerts muted rejected skipped problem_min", channel="all", kind="freeze")
             + [len(rows("kinds", channel=c)) for c in ("all", "aaa", "mmm")], [2, 1, 1, 3, 1, 0.2, 6, 5, 2]),
    ("вердикты отказов: по убыванию, пустой вердикт - UNKNOWN",
     lambda: [(x["kind"], x["reason"], x["count"]) for x in rows("reasons", channel="aaa")],
     [("freeze", "REPEAT", 1), ("freeze", "STATIC_OK", 1), ("freeze", "UNKNOWN", 1), ("low_fps", "NO_GAME", 1)]),
    ("вердикты отказов по всем каналам",
     lambda: sum(x["count"] for x in rows("reasons", channel="all")), 5),
    ("список проблем: только за период, новые сверху, с длительностью и папкой события",
     lambda: [(x["time"][5:16], x["channel"], x["kind"], x["result"], x["seconds"]) for x in t["alerts"]],
     [("11-10 11:30", "aaa", "too_loud", "alert", None), ("11-09 10:20", "mmm", "freeze", "muted", 6.0),
      ("11-09 00:10", "aaa", "head_hand", "alert", None), ("11-08 03:10", "aaa", "low_fps", "alert", None),
      ("11-08 01:40", "aaa", "blackscreen", "alert", 48.0), ("11-08 01:10", "aaa", "low_fps", "alert", 300.0),
      ("11-08 00:30", "aaa", "freeze", "alert", 4.0)]),
    ("в списке проблем - поля учёта без служебных",
     lambda: sorted(t["alerts"][0]), ["channel", "event", "kind", "reason", "result", "seconds", "time"]),
]
for name, got, want in checks:
    try:
        g = got()
    except Exception as e:
        g = f"{type(e).__name__}: {e}"
    print("ok " + name if g == want else f"FAIL {name}: {g!r} вместо {want!r}")
PY
}
rep_checks out > checks.out 2>&1
while read -r res name; do if [[ "$res" == ok ]]; then ok "$name"; else bad "$name"; fi; done < checks.out
check "проверок таблиц отчёта - 21, все выполнены" '[[ $(grep -c "^ok \|^FAIL " checks.out) == 21 && $(wc -l < checks.out) == 21 ]]'
python3 -I "$RP" --out day --days 1 --now "2026-11-10 12:00:00" > day.out 2>&1
check "период в один день: только сегодняшнее" 'grep -q "^период: 2026-11-10 - 2026-11-10, каналов: 1$" day.out && grep -q "^эфир 1.0 ч, проблем 1 " day.out'
python3 -I "$RP" --history detectors/.supervisor/history.csv --out same --days 3 --now "2026-11-10 12:00:00" > /dev/null 2>&1
check "учёт можно задать путём; тот же учёт - те же файлы" 'diff -r out same > /dev/null'
head -n1 detectors/.supervisor/history.csv > empty.csv
python3 -I "$RP" --history empty.csv --out empty --now "2026-11-10 12:00:00" > empty.out 2>&1; RC=$?
check "пустой учёт: отчёт с нулями, без ошибок" '(( RC == 0 )) && grep -q "^эфир 0.0 ч, проблем 0 " empty.out && [[ "$(python3 -I -c "import json; print(len(json.load(open(\"empty/channels.json\"))), len(json.load(open(\"empty/daily.json\"))), len(json.load(open(\"empty/alerts.json\"))))")" == "1 30 0" ]]'
python3 -I "$RP" --history no.csv --out none > none.out 2>&1; RC=$?
check "нет файла учёта - отказ, папка отчёта не создана" '(( RC != 0 )) && grep -q "нет файла учёта" none.out && [[ ! -e none ]]'
python3 -I "$RP" --out zero --days 0 > zero.out 2>&1; RC=$?
check "период меньше дня - отказ" '(( RC != 0 )) && grep -q "нужен хотя бы один день" zero.out && [[ ! -e zero ]]'
cd "$W" || exit 1

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
