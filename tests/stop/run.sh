#!/usr/bin/env bash
# Остановка фоновых процессов (stop_proc): bash 5.2.37 теряет TERM, пришедший,
# пока он разбирает $(...) - ловушка trap не срабатывает, процесс живёт дальше
# (02.11 так висел тест live). stop_proc повторяет TERM раз в секунду, потом KILL.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, FIXTURES, W
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
source "$W/lib.sh" stopch 720p60 >/dev/null 2>&1
STOP_KILL_AFTER=3
ms() { local t; printf -v t '%(%s)T' -1; echo "$t"; }
gone() { local st; st=$(ps -o stat= -p "$1" 2>/dev/null); [[ -z "$st" || "$st" == Z* ]]; }

echo "== один процесс"
( trap 'trap - TERM' TERM; while :; do sleep 0.1; done ) & P=$!
sleep 0.3; t0=$(ms); stop_proc "$P"; dt=$(( $(ms) - t0 ))
check "первый TERM потерян - второй через 1 с гасит (${dt} с)" 'gone "$P" && (( dt <= 2 ))'
( trap '' TERM; while :; do sleep 0.1; done ) & P=$!
sleep 0.3; t0=$(ms); stop_proc "$P"; dt=$(( $(ms) - t0 ))
check "TERM не берёт вовсе - KILL через STOP_KILL_AFTER (${dt} с)" 'gone "$P" && (( dt >= 2 && dt <= 5 ))'
sleep 100 & P=$!
t0=$(ms); stop_proc "$P"; dt=$(( $(ms) - t0 ))
check "обычный процесс - сразу (${dt} с)" 'gone "$P" && (( dt <= 1 ))'

echo "== группа процессов"
# setsid из фонового задания не форкается: $! - сам лидер новой группы, как у каналов диспетчера.
setsid bash -c 'sleep 100 & sleep 100 & trap "trap - TERM" TERM; while :; do sleep 0.1; done' & G=$!
sleep 0.5
check "группа запущена: в ней 3+ процесса" '(( $(pgrep -g "$G" | wc -l) >= 3 ))'
stop_proc "-$G"; sleep 0.3
check "-PID: гаснет вся группа" '[[ -z "$(pgrep -g "$G" 2>/dev/null)" ]]'

echo "== цикл с \$(...) и trap, как был у опросчика: 150 остановок"
hang=0; err=0
for ((i = 0; i < 150; i++)); do
  ( trap 'exit 0' TERM; while :; do x=$(echo 1); sleep 0.02; done ) 2>>"$W/trap_err" & P=$!
  sleep 0.0$((RANDOM % 9 + 1))
  t0=$(ms); stop_proc "$P"; (( $(ms) - t0 > 2 )) && hang=$((hang + 1))
  gone "$P" || hang=$((hang + 100))
done
err=$(grep -c 'unexpected EOF' "$W/trap_err" 2>/dev/null); err=${err:-0}
check "все остановлены не дольше 2 с (потерянных ловушек bash: $err)" '(( hang == 0 ))'

echo "== код"
check "у опросчика «кто в эфире» нет своей ловушки TERM" '! sed -n "/^live_poll_loop() {/,/^}/p" "$SRC" | grep -q "^ *trap "'
check "log без \$(date)" 'sed -n "/^log() {/p" "$SRC" | grep -q "printf -v ts" && ! sed -n "/^log() {/p" "$SRC" | grep -q "\$(date"'
check "bot_stop, live_stop и stop_channel через stop_proc" '[[ $(sed -n "/^\(bot_stop\|live_stop\|stop_channel\)() {/,/^}/p" "$SRC" | grep -c "stop_proc ") == 3 ]]'
OUT_ROOT="$W/out"; mkdir -p "$OUT_ROOT"; : > "$OUT_ROOT/.live_list.abc"; : > "$OUT_ROOT/.live_resp.def"
sleep 100 & LIVE_PID=$!; live_stop
check "live_stop гасит опросчик и убирает его временные файлы" 'gone "$!" && [[ -z "$LIVE_PID" ]] && ! ls "$OUT_ROOT"/.live_* >/dev/null 2>&1'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
