#!/usr/bin/env bash
# Tests for CPU load logging. No network, no Telegram; streamlink/curl shimmed.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
mkdir -p "$W/shim"
# streamlink-заглушка: ~0.3 с CPU (как запуск python), потом "офлайн".
cat > "$W/shim/streamlink" <<'EOF'
#!/bin/bash
# Фиксированный объём работы (не по часам), чтобы CPU на запуск был постоянным.
echo "$(date +%s)" >> "${STREAMLINK_CALLS:-/dev/null}"
i=0; while (( i < ${BURN:-300000} )); do i=$((i+1)); done
exit 1
EOF
printf '#!/bin/sh\necho "REAL curl CALLED" >> "%s/forbidden"\nexit 99\n' "$W" > "$W/shim/curl"
chmod +x "$W/shim/streamlink" "$W/shim/curl"
export STREAMLINK_CALLS="$W/calls" PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

echo "== диспетчер с двумя офлайн-каналами, замер раз в 5 с, сводка раз в 15 с"
D="$W/sup"; mkdir -p "$D"; cd "$D" || exit 1
# LIVE_GQL_ENABLE=false: тест меряет запасной опрос streamlink, без Twitch API.
sed -e 's/^CPU_LOG_INTERVAL=60 /CPU_LOG_INTERVAL=5 /' -e 's/^CPU_LOG_JOURNAL_INTERVAL=600 /CPU_LOG_JOURNAL_INTERVAL=15 /' -e 's/^LIVE_GQL_ENABLE=true /LIVE_GQL_ENABLE=false /' -e 's/^LIVE_FALLBACK_INTERVAL=30 /LIVE_FALLBACK_INTERVAL=5 /' "$SRC" > "$D/gd.sh"
printf 'chan_a\nchan_b\n' > channels.txt
setsid bash "$D/gd.sh" --channels ./channels.txt > journal 2>&1 & SP=$!
sleep 33; kill -TERM "$SP"; sleep 3
CSV="$D/detectors/.supervisor/cpu.csv"
check "cpu.csv создан с заголовком" '[[ "$(head -1 "$CSV")" == "time,what,cpu_pct,state,speed,cores,load1,mem_avail_mb" ]]'
n=$(grep -c ',host,' "$CSV")
check "замеры раз в ~5 с ($n шт. за ~33 с)" '(( n >= 4 && n <= 7 ))'
check "строки host/steal/service и по каналу на каждый замер" '(( $(grep -c ",steal," "$CSV") == n && $(grep -c ",service," "$CSV") == n && $(grep -c ",chan_a," "$CSV") == n && $(grep -c ",chan_b," "$CSV") == n ))'
# Эталон: CPU одного запуска заглушки x число запусков / время, на два канала.
TIMEFORMAT='%U %S'; read -r u s < <( { time "$W/shim/streamlink"; } 2>&1 >/dev/null ); per=$(awk -v u="$u" -v s="$s" 'BEGIN{print u+s}')
# Окно: от снимка-базы (за CPU_LOG_INTERVAL до первой строки) до последней строки.
first=$(awk -F, '$2=="host"{print $1; exit}' "$CSV"); last=$(awk -F, '$2=="host"{l=$1} END{print l}' "$CSV")
w1=$(( $(date -d "${first:0:8} ${first:9:2}:${first:11:2}:${first:13:2}" +%s) - 5 )); w2=$(date -d "${last:0:8} ${last:9:2}:${last:11:2}:${last:13:2}" +%s)
calls=$(awk -v a="$w1" -v b="$w2" '$1>=a && $1<b' "$W/calls" | wc -l)
exp=$(awk -v c="$calls" -v p="$per" -v t=$(( w2 - w1 )) 'BEGIN{printf "%.1f", c*p/t*100/2}')
avg_a=$(awk -F, '$2=="chan_a"{s+=$3; c++} END{printf "%.1f", s/c}' "$CSV")
avg_b=$(awk -F, '$2=="chan_b"{s+=$3; c++} END{printf "%.1f", s/c}' "$CSV")
check "CPU канала с завершившимися streamlink: a=${avg_a}%, b=${avg_b}%, эталон ~${exp}% ($calls запусков по ${per} с в окне $(( w2 - w1 )) с)" 'awk -v a="$avg_a" -v b="$avg_b" -v e="$exp" "BEGIN{exit !(a > e*0.6 && a < e*1.5 && b > e*0.6 && b < e*1.5)}"'
svc_ok=$(awk -F, '$2=="service"{s[$1]=$3} $2 ~ /^chan_/{c[$1]+=$3} $2=="host"{h[$1]=$3} END{bad=0; for(t in s){ if(s[t]+3 < c[t] || h[t]+3 < s[t]) bad++ } print bad}' "$CSV")
check "сервис >= сумма каналов, сервер >= сервис (нарушений: $svc_ok)" '(( svc_ok == 0 ))'
check "состояние каналов DOWN, speed пустой" '! grep -E ",chan_[ab]," "$CSV" | grep -vqE ",chan_[ab],[0-9.]+,(DOWN|\?),,,,$"'
check "в host-строке ядра, load и память" 'grep ",host," "$CSV" | tail -1 | grep -qE ",host,[0-9.]+,,,[0-9]+,[0-9.]+,[0-9]+$"'
grep '\[cpu\]' journal | sed 's/^/    | /'
check "сводка в журнале: сервер, сервис, каналы по убыванию" 'grep -qE "\[cpu\] за [0-9]+ (с|мин): сервер [0-9]+% из [0-9]+% \(макс\. [0-9.]+%\), сервис [0-9]+%(, steal [0-9]+%)?; каналы: chan_[ab] [0-9]+%, chan_[ab] [0-9]+%" journal'

echo "== --status"
before=$(find "$D" | sort)
out=$(bash "$SRC" --status "$D/channels.txt" 2>&1)
echo "$out" | sed 's/^/    | /'
check "--status: строка «Нагрузка (замер …): сервер X% из Y%, сервис Z%»" 'grep -qE "^Нагрузка \(замер [0-9]{2}:[0-9]{2}\): сервер [0-9.]+% из $(( $(nproc) * 100 ))%, сервис [0-9.]+%" <<< "$out"'
check "--status: CPU у каждого канала" 'grep -qE "^chan_a .* · CPU [0-9.]+%$" <<< "$out" && grep -qE "^chan_b .* · CPU [0-9.]+%$" <<< "$out"'
check "--status ничего не создал" '[[ "$(find "$D" | sort)" == "$before" ]]'

echo "== разбор /proc/*/stat: имя процесса с пробелами и скобками"
mkdir -p "$W/odd"; ln -sf "$(command -v sleep)" "$W/odd/x (y) z"
( setsid "$W/odd/x (y) z" 30 & echo $! > "$W/odd/pid"; wait ) &
sleep 0.5; OP=$(cat "$W/odd/pid")
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
res=$( cd "$W" && source "$W/lib.sh" --channels ./none.txt >/dev/null 2>&1; cpu_read_groups | awk -v g="$OP" '$1==g{print "FOUND"}' )
check "группа процесса «x (y) z» найдена по pgid" '[[ "$res" == FOUND ]]'
kill "$OP" 2>/dev/null

echo "== speed детектора и отставание"
E="$W/sp"; mkdir -p "$E/detectors/live1/glitch_events"; cd "$E" || exit 1
printf 'UP %s\n' "$(date +%s)" > detectors/live1/glitch_events/.stream_live_state
printf 'frame=10\nspeed=0.87x\nprogress=continue\n' > detectors/live1/glitch_events/.detector_progress
r=$( source "$W/lib.sh" --channels ./x.txt >/dev/null 2>&1; cpu_channel_state live1 )
check "speed из -progress ($r)" '[[ "$r" == "UP 0.87" ]]'
touch -d '-5 min' detectors/live1/glitch_events/.detector_progress
r=$( source "$W/lib.sh" --channels ./x.txt >/dev/null 2>&1; cpu_channel_state live1 )
check "устаревший -progress не используется ($r)" '[[ "$r" == "UP -" ]]'
touch detectors/live1/glitch_events/.detector_progress
jr=$( source "$W/lib.sh" --channels ./x.txt >/dev/null 2>&1
      mkdir -p detectors/.supervisor; CPU_LOG_FILE=detectors/.supervisor/cpu.csv; WANT_ORDER=(live1); CPU_LOG_JOURNAL_INTERVAL=0
      cpu_sample; sleep 1; cpu_sample )
check "в сводке «детектор отстаёт от эфира: live1»" 'grep -q "⚠️ детектор отстаёт от эфира: live1 (1 из 1 замеров)" <<< "$jr"'

echo "== обрезка cpu.csv и выключение"
H="$W/trim"; mkdir -p "$H/detectors/.supervisor"; cd "$H" || exit 1
{ echo "time,what,cpu_pct,state,speed,cores,load1,mem_avail_mb"; for i in $(seq 1 40000); do echo "20261017_$(printf %06d $i),host,12.3,,,2,0.5,3000"; done; } > detectors/.supervisor/cpu.csv
j=$( source "$W/lib.sh" --channels ./c.txt >/dev/null 2>&1; CPU_LOG_MAX_MB=1; CPU_LOG_KEEP_LINES=500; cpu_log_trim )
check "cpu.csv обрезан до заголовка + 500 строк" '[[ $(wc -l < detectors/.supervisor/cpu.csv) == 501 && "$(head -1 detectors/.supervisor/cpu.csv)" == time,* && "$(tail -1 detectors/.supervisor/cpu.csv)" == 20261017_040000,* ]] && grep -q "оставлены последние 500" <<< "$j"'
O="$W/off"; mkdir -p "$O"; cd "$O" || exit 1; : > channels.txt
sed -e 's/^CPU_LOG_ENABLE=true/CPU_LOG_ENABLE=false/' -e 's/^CPU_LOG_INTERVAL=60 /CPU_LOG_INTERVAL=2 /' -e 's/^LIVE_GQL_ENABLE=true /LIVE_GQL_ENABLE=false /' "$SRC" > off.sh
setsid bash off.sh --channels ./channels.txt > journal 2>&1 & OPID=$!; sleep 7; kill -TERM "$OPID"; sleep 1
check "CPU_LOG_ENABLE=false: cpu.csv нет" '[[ ! -e detectors/.supervisor/cpu.csv ]]'

echo "== запреты"
check "awk не насорил файлами в рабочих папках" '[[ -z "$(find "$W" -maxdepth 2 -type f -regex ".*/[0-9.]+")" ]]'
check "настоящий curl не вызывался" '[[ ! -s "$W/forbidden" ]]'
check "процессов тестов не осталось" '! pgrep -f "$W/(sup|off)/" > /dev/null'
echo
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
