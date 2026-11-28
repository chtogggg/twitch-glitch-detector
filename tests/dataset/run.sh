#!/usr/bin/env bash
# Tests for dataset collection (stage 1). Real ffmpeg, no network, no Telegram.
# Never sources the entry point of the script; TG_BOT_TOKEN is empty;
# curl and streamlink are shimmed so nothing can leave the machine.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
mkdir -p "$W/shim"
printf '#!/bin/sh\necho "REAL $(basename "$0") CALLED $*" >> "%s/forbidden"\nexit 99\n' "$W" > "$W/shim/curl"
cp "$W/shim/curl" "$W/shim/streamlink"
chmod +x "$W/shim/curl" "$W/shim/streamlink"
export PATH="$W/shim:$PATH"
export TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---------------------------------------------------------------- e2e
echo "== e2e: настоящие buffer/detector/dataset_loop на потоке в реальном времени"
python3 -I "$SERVE" "$MEDIA" "$MEDIA_DUR" "$W/port" & SRV=$!
for _ in $(seq 50); do [[ -s "$W/port" ]] && break; sleep 0.1; done
PORT=$(cat "$W/port")
mkdir -p "$W/e2e"
cat > "$W/e2e/run_channel.sh" <<EOF
cd "$W/e2e" || exit 1
source "$W/lib.sh" testchan 720p60
stream_url() { echo "http://127.0.0.1:$PORT/live.ts"; }
handle_event() { echo "\$*" >> "$W/e2e/events_called"; }
DATASET_FRAME_INTERVAL=3
dataset_prepare
buffer_writer_loop & detector_loop & dataset_loop &
sleep 30
kill 0
EOF
setsid bash "$W/e2e/run_channel.sh" > "$W/e2e/journal.log" 2>&1
KILLED=$(date +%s)
sleep 1
kill "$SRV" 2>/dev/null
E="$W/e2e"
mapfile -t FR < <(ls "$E/dataset/frames" 2>/dev/null)
check "кадры появились (${#FR[@]} шт. за ~30 с)" '(( ${#FR[@]} >= 6 ))'
check "имена ГГГГММДД_ЧЧММСС.jpg" '! printf "%s\n" "${FR[@]}" | grep -vqE "^[0-9]{8}_[0-9]{6}\.jpg$"'
gaps=$(printf '%s\n' "${FR[@]}" | sed 's/\.jpg//' | while read -r n; do date -d "${n:0:8} ${n:9:2}:${n:11:2}:${n:13:2}" +%s; done | awk 'NR>1{print $1-p} {p=$1}' | sort -u | tr '\n' ' ')
check "интервал между кадрами ~3 с (есть: $gaps)" '[[ -n "$gaps" ]] && ! grep -qvE "^(2|3|4) ?$" <<< "$(tr " " "\n" <<< "$gaps" | grep .)"'
dims=$(ffprobe -v error -show_entries stream=width,height -of csv=p=0 "$E/dataset/frames/${FR[0]}" 2>/dev/null)
check "размер кадра 640x360 ($dims)" '[[ "$dims" == "640,360" ]]'
# kill 0 может застать ffmpeg посреди записи кадра: такой временный файл не в счёт,
# его уберёт уборка набора. Провал - только файлы, брошенные раньше.
check "временных файлов кадров не осталось" '[[ -z "$(find "$E/dataset/frames" -name ".*" ! -newermt "@$(( KILLED - 3 ))")" ]]'
P="$E/glitch_events/.detector_progress"
pts=$(awk -F= '/^out_time_us=/{if($2!="N/A" && $2>=0) print $2}' "$P" 2>/dev/null | sort -n -u | wc -l)
na=$(grep -c '^out_time_us=N/A' "$P" 2>/dev/null)
check "-progress пишется: frame= и out_time_us идут ($pts разных значений времени, N/A: $na)" '(( pts > 20 )) && grep -q "^frame=[1-9]" "$P"'
maxstep=$(awk -F= '/^out_time_us=/{if($2!="N/A" && $2>=0){ if(p!=""){ n++; if(n>1 && $2-p>m) m=$2-p }; p=$2 }} END{print int(m/1000)}' "$P")
check "out_time_us растёт плавно, без ступенек (макс. шаг после старта ${maxstep} мс)" '(( maxstep < 2500 ))'   # ступенька от второго выхода ffmpeg - 3000 мс (DATASET_FRAME_INTERVAL=3); под nice 19 на нагруженном сервере обычный шаг бывает до ~2 с
# Блок команды ffmpeg детектора; -err_detect explode снят намеренно (ROADMAP «Срочно» 21.10), -copyts добавлен в 1.25.0
det_cmd() { sed -n "/^detector_loop() {/,/^}/p" | sed -n "/^ *ffmpeg -hide_banner -loglevel info /,/-f null -/p" | sed "s/ -err_detect explode//; s/ \"\${det_copyts\[@\]}\"//"; }
check "команда ffmpeg детектора не изменилась относительно v1.13.0 (кроме снятого -err_detect explode и -copyts по времени потока)" 'diff <(git -C "$(dirname "$SRC")" show v1.13.0:twitch-glitch-detector.sh | det_cmd) <(det_cmd < "$SRC") > /dev/null && [[ -n "$(det_cmd < "$SRC")" ]]'
check "в detector_raw.log нет ошибок/упоминаний jpg" '! grep -qiE "image2|mjpeg|\.jpg|error opening|non full-range" "$E/glitch_events/detector_raw.log"'
check "команда детектора не изменилась (в журнале нет второго выхода)" '! grep -q "strftime" "$SRC"'
rows=$(tail -n +2 "$E/dataset/context.csv" 2>/dev/null | wc -l)
check "context.csv: заголовок и $rows строк UNKNOWN,0" '[[ "$(head -1 "$E/dataset/context.csv")" == "time,game_state,head_hand" ]] && (( rows >= 6 )) && ! tail -n +2 "$E/dataset/context.csv" | grep -vqE "^[0-9]{8}_[0-9]{6},UNKNOWN,0$"'
check "время в context.csv совпадает с именами кадров" '(( $(comm -12 <(tail -n +2 "$E/dataset/context.csv" | cut -d, -f1 | sort) <(printf "%s\n" "${FR[@]}" | sed "s/\.jpg//" | sort) | wc -l) >= ${#FR[@]} - 1 ))'
nclips=$(ls "$E/dataset/clips" 2>/dev/null | grep -c '\.ts$')
check "ровно один кусок потока за сессию (при интервале 7200 с)" '(( nclips == 1 ))'
check "журнал: кусок сохранён" 'grep -q "\[dataset\] сохранён кусок потока" "$E/journal.log"'

# ---------------------------------------------------------------- куски
echo "== куски потока"
C="$W/clip"; mkdir -p "$C"; cd "$C" || exit 1
ffmpeg -hide_banner -loglevel error -i "$MEDIA" -c copy -map 0 -f segment -segment_time 2 -segment_format mpegts -reset_timestamps 1 "$C/s_%03d.ts"
mapfile -t SEG < <(ls "$C"/s_*.ts)
(
  source "$W/lib.sh" clipchan 720p60 > /dev/null 2>&1
  BUF_DIR="$C/_buffer"; mkdir -p "$BUF_DIR"
  now=$(date +%s)
  # Имена по кругу (segment_wrap): хронология не совпадает с алфавитом.
  n=${#SEG[@]}
  for i in "${!SEG[@]}"; do
    name=$(printf 'buf_%03d.ts' $(( (i + 7) % n )))
    cp "${SEG[$i]}" "$BUF_DIR/$name"
    touch -d "@$(( now - 2 * (n - i) ))" "$BUF_DIR/$name"
    echo "$BUF_DIR/$name" >> "$C/order"
  done
  # Старый сегмент прошлой сессии - не должен попасть.
  cp "${SEG[0]}" "$BUF_DIR/buf_099.ts"; touch -d "@$(( now - 3600 ))" "$BUF_DIR/buf_099.ts"
  DATASET_DIR="$C/dataset"; dataset_prepare
  dataset_save_clip 20261016_120000 > /dev/null 2>&1
  exp=$(tail -n 4 "$C/order" | head -n 3 | xargs cat | md5sum | cut -d' ' -f1)
  got=$(md5sum < "$DATASET_DIR/clips/20261016_120000.ts" | cut -d' ' -f1)
  [[ "$exp" == "$got" ]] && echo "MD5_OK" || echo "MD5_BAD"
  dur=$(ffmpeg -hide_banner -i "$DATASET_DIR/clips/20261016_120000.ts" -map 0:v -f null - 2>&1 | grep -o 'time=[0-9:.]*' | tail -1)
  echo "DUR $dur"
  [[ -z "$(find "$DATASET_DIR/clips" -name '*.part')" ]] && echo "NOPART"
  # Мало сегментов: 3 файла, свежий пропускается -> 2 готовых.
  rm -f "$BUF_DIR"/*; for i in 0 1 2; do cp "${SEG[$i]}" "$BUF_DIR/buf_00$i.ts"; touch -d "@$(( now - 6 + 2 * i ))" "$BUF_DIR/buf_00$i.ts"; done
  dataset_save_clip 20261016_130000 > /dev/null 2>&1 || echo "FEW_REFUSED"
  # Недописанный сегмент среди трёх перед свежим - не сохраняем.
  for i in 3 4; do cp "${SEG[$i]}" "$BUF_DIR/buf_00$i.ts"; touch -d "@$(( now - 6 + 2 * i ))" "$BUF_DIR/buf_00$i.ts"; done
  head -c 1000 "${SEG[2]}" > "$BUF_DIR/buf_002.ts"; touch -d "@$(( now - 2 ))" "$BUF_DIR/buf_002.ts"
  dataset_save_clip 20261016_140000 > /dev/null 2>&1 || echo "SMALL_REFUSED"
  ls "$DATASET_DIR/clips"
) > "$C/result" 2>&1
check "md5 куска = 3 сегмента перед самым свежим (по mtime, не по имени)" 'grep -q MD5_OK "$C/result"'
d=$(grep -o 'time=[0-9:.]*' "$C/result" | cut -d: -f3)
check "длительность куска ~6 с ($d)" 'awk -v d="$d" "BEGIN{exit !(d>5.5 && d<6.6)}"'
check "без .part после записи" 'grep -q NOPART "$C/result"'
check "мало сегментов - не сохраняет" 'grep -q FEW_REFUSED "$C/result" && ! grep -q 20261016_130000 "$C/result"'
check "недописанный сегмент - не сохраняет" 'grep -q SMALL_REFUSED "$C/result" && ! grep -q 20261016_140000 "$C/result"'

# ---------------------------------------------------------------- dataset_loop
echo "== dataset_loop"
L="$W/loop"; mkdir -p "$L"; cd "$L" || exit 1
(
  source "$W/lib.sh" loopchan 720p60 > /dev/null 2>&1
  DATASET_FRAME_INTERVAL=1
  # Буфер с готовыми сегментами (для кадра).
  now=$(date +%s); for i in 0 1 2 3 4; do cp "${SEG[$i]}" "$BUF_DIR/buf_00$i.ts"; touch -d "@$(( now - 10 + 2 * i ))" "$BUF_DIR/buf_00$i.ts"; done
  dataset_prepare
  report_stream_state DOWN
  dataset_loop & p=$!; sleep 2.5; kill $p; wait $p 2>/dev/null
  echo "OFF_CSV=$( [[ -e "$DATASET_DIR/context.csv" ]] && echo yes || echo no) OFF_FRAMES=$(ls "$DATASET_DIR/frames" | wc -l)"
  report_stream_state UP; write_game_state GAME; : > "$HEAD_HAND_ACTIVE_FILE"
  for i in 0 1 2 3 4; do touch -d "@$(( $(date +%s) - 10 + 2 * i ))" "$BUF_DIR/buf_00$i.ts"; done
  dataset_loop & p=$!; sleep 1.6; kill $p; wait $p 2>/dev/null
  echo "CSV:"; cat "$DATASET_DIR/context.csv"; echo "FRAMES=$(ls "$DATASET_DIR/frames" | wc -l)"
) > "$L/result" 2>&1
check "офлайн: ничего не пишет" 'grep -q "OFF_CSV=no OFF_FRAMES=0" "$L/result"'
check "в эфире: заголовок + строка с GAME и заглушкой" 'grep -A1 "^CSV:" "$L/result" | grep -qx "time,game_state,head_hand" && grep -qE "^[0-9]{8}_[0-9]{6},GAME,1$" "$L/result"'
check "в эфире: кадр из буфера сохранён" 'grep -qE "^FRAMES=[1-9]" "$L/result"'

# ---------------------------------------------------------------- уборка
echo "== уборка (диспетчер, два канала)"
H="$W/hk"; mkdir -p "$H"; cd "$H" || exit 1
old=$(( $(date +%s) - 50 * 86400 ))
for ch in ch1 ch2; do mkdir -p "detectors/$ch/dataset/frames" "detectors/$ch/dataset/clips" "detectors/$ch/glitch_events/freeze_x"; done
# старые свои
touch -d "@$old" detectors/ch1/dataset/frames/20261001_000000.jpg detectors/ch2/dataset/clips/20261001_000000.ts detectors/ch1/dataset/clips/20261001_000001.ts.part
# чужие, тоже старые
for f in detectors/ch1/dataset/notes.txt detectors/ch1/dataset/frames/readme.txt detectors/ch2/dataset/clips/x.mp4 detectors/ch2/dataset/other.jpg; do echo foreign > "$f"; touch -d "@$old" "$f"; done
touch -d "@$old" detectors/ch1/glitch_events/freeze_x
# по 400 КБ свежих файлов вперемешку по каналам: всего 2 МБ при лимите 1 МБ
base=$(( $(date +%s) - 1000 ))
for i in 0 1 2 3 4; do
  ch=$([[ $((i % 2)) == 0 ]] && echo ch1 || echo ch2)
  f="detectors/$ch/dataset/frames/20261016_10000$i.jpg"; head -c 409600 /dev/zero > "$f"; touch -d "@$(( base + i * 10 ))" "$f"
done
# context.csv > 1 МБ
{ echo "time,game_state,head_hand"; for i in $(seq 1 60000); do echo "20261016_$(printf %06d $i),GAME,0"; done; } > detectors/ch1/dataset/context.csv
(
  source "$W/lib.sh" --channels ./channels.txt > /dev/null 2>&1
  DATASET_MAX_MB=1; DATASET_CONTEXT_MAX_MB=1; DATASET_CONTEXT_KEEP_LINES=1000
  cleanup_dataset
) > "$H/journal" 2>&1
check "старые свои удалены (jpg, ts, .part)" '[[ ! -e detectors/ch1/dataset/frames/20261001_000000.jpg && ! -e detectors/ch2/dataset/clips/20261001_000000.ts && ! -e detectors/ch1/dataset/clips/20261001_000001.ts.part ]]'
check "чужие файлы целы" '[[ -e detectors/ch1/dataset/notes.txt && -e detectors/ch1/dataset/frames/readme.txt && -e detectors/ch2/dataset/clips/x.mp4 && -e detectors/ch2/dataset/other.jpg ]]'
check "папки событий не тронуты" '[[ -d detectors/ch1/glitch_events/freeze_x ]]'
left=$(find detectors/*/dataset/frames -name '20261016_10*.jpg' | sort | tr '\n' ' ')
check "общий лимит на два канала: удалены 3 самых старых, остались 2 свежих" '[[ "$left" == *100003.jpg* && "$left" == *100004.jpg* ]] && (( $(wc -w <<< "$left") == 2 ))'
check "context.csv: заголовок + 1000 последних строк" '[[ "$(head -1 detectors/ch1/dataset/context.csv)" == "time,game_state,head_hand" && $(wc -l < detectors/ch1/dataset/context.csv) == 1001 && "$(tail -1 detectors/ch1/dataset/context.csv)" == "20261016_060000,GAME,0" ]]'
check "удаления записаны в журнал" 'grep -q "старше 45 дн.: 3" "$H/journal" && grep -q "удалено самых старых файлов: 3" "$H/journal" && grep -q "context.csv больше" "$H/journal"'

# ---------------------------------------------------------------- --status и диспетчер
echo "== --status и диспетчер"
S="$W/st"; mkdir -p "$S/detectors/withds/dataset/frames" "$S/detectors/withds/dataset/clips"; cd "$S" || exit 1
printf 'withds\nnods\n' > channels.txt
cp "$E/dataset/frames/${FR[0]}" "$S/detectors/withds/dataset/frames/"; cp "$E/dataset/frames/${FR[1]}" "$S/detectors/withds/dataset/frames/"
cp "$E"/dataset/clips/*.ts "$S/detectors/withds/dataset/clips/"
before=$(find "$S" | sort)
out=$(bash "$SRC" --status "$S/channels.txt" 2>&1)
echo "$out" | sed 's/^/    | /'
check "--status: счётчик у канала с данными" 'grep -qE "^withds .*собрано: кадров 2, кусков 1 \([0-9]+ МБ\)" <<< "$out"'
check "--status: у канала без данных - нули" 'grep -qE "^nods .*собрано: кадров 0, кусков 0 \(0 МБ\)" <<< "$out"'
check "--status ничего не создал" '[[ "$(find "$S" | sort)" == "$before" ]]'
D="$W/sup"; mkdir -p "$D"; cd "$D" || exit 1; : > channels.txt
timeout 5 bash "$SRC" --channels ./channels.txt > journal 2>&1
check "диспетчер не создаёт папок dataset" '[[ -z "$(find "$D" -name dataset)" ]]'
check "--vision-test не трогает dataset (по коду)" '! sed -n "/^vt_main() {/,/^}/p" "$SRC" | grep -q dataset_'

# ---------------------------------------------------------------- весь скрипт: строка старта и остановка
echo "== весь скрипт в режиме канала: строка при старте, остановка"
F="$W/full"; mkdir -p "$F/shim2"; cd "$F" || exit 1
printf '#!/bin/sh\nexit 1\n' > shim2/streamlink; chmod +x shim2/streamlink
PATH="$F/shim2:$PATH" setsid bash "$SRC" fullchan 720p60 > journal 2>&1 & FP=$!
sleep 3; kill -TERM "$FP"; sleep 2
check "строка «Сбор кадров: вкл - кадр раз в 60 с ...»" 'grep -q "Сбор кадров: вкл - кадр раз в 60 с (640 px), кусок потока ~6 с раз в 2ч 00м эфира, папка ./dataset" journal'
check "после TERM фоновых процессов не осталось" '! pgrep -f "twitch-glitch-detector.sh fullchan" > /dev/null'
sed 's/^DATASET_ENABLE=true /DATASET_ENABLE=false/' "$SRC" > "$F/off.sh"
mkdir -p "$F/off"; cd "$F/off" || exit 1
PATH="$F/shim2:$PATH" setsid bash "$F/off.sh" offchan 720p60 > journal 2>&1 & FP=$!
sleep 3; kill -TERM "$FP"; sleep 1
check "DATASET_ENABLE=false: «Сбор кадров: выкл», папки нет" 'grep -q "Сбор кадров: выкл" journal && [[ ! -e dataset ]]'

echo "== запреты"
check "настоящий curl/streamlink ни разу не вызван" '[[ ! -s "$W/forbidden" ]]'
check "секреты не попали в журналы тестов" '! grep -rqE "sk-proj-|bot[0-9]+:" "$W" --include=journal* --include=*.log'
echo
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
