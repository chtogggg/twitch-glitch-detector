#!/usr/bin/env bash
# Низкий FPS: отсечка по динамике до vision (решение 12.11,
# LOW_FPS_DYNAMICS_RULE) и перепроверка просадки после такой отсечки
# (LOW_FPS_RECHECK_CHECKS / LOW_FPS_RECHECK_MAX).
# Сеть и Telegram не трогаются: vision и отправка подменены, curl и streamlink -
# запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, PR, FIXTURES, W
IMG="$FIXTURES/cs2_paragon_ru2__low_fps_20261102_144720.jpg"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_LOW_FPS_DYNAMICS_RULE
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cat > "$W/stubs.sh" <<'EOF'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1 | $2" >> "$STUB_OUT/tg"; }
stream_url() { return 1; }
EOF

# <папка> <доля динамики, пусто - замер не посчитался> <вердикт vision> [LOW_FPS_DYNAMICS_RULE]
run_case() {
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  ( cd "$D" || exit 1
    export STUB_OUT="$D" IMG DYN="$2" V="$3"; source "$W/lib.sh" dych 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_DYNAMICS_RULE="${4:-true}"
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    low_fps_dynamics() { sleep 1; [[ -n "$DYN" ]] && echo "$DYN 40.0 30.0 10 1 46/1,49/1"; }
    vision_check_low_fps() { echo x >> "$STUB_OUT/asked"; echo "$V"; }
    vision_ask() { echo "YES YES YES"; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 5 ) > "$D/journal" 2>&1
}
asked() { [[ -s "$W/$1/asked" ]] && wc -l < "$W/$1/asked" || echo 0; }
vfile() { cat "$W/$1"/glitch_events/low_fps_*/vision_verdict.txt 2>/dev/null; }

echo "== динамика ниже 25% - отсечка без vision"
run_case low 10 REAL_FREEZE
check "vision не спрашивали, вердикт LOW_MOTION" '[[ $(asked low) == 0 && "$(vfile low)" == "vision_verdict: LOW_MOTION" ]]'
check "в Telegram ничего" '[[ ! -s "$W/low/tg" ]]'
check "в журнале причина с долей и порогом" 'grep -q "картинка почти не меняется: изменилось >=10% кадра только в 10% переходов за ~30 с (порог 25%)" "$W/low/journal"'
check "замер в журнале - без «на алерт не влияет»" 'grep -q "замер - изменилось >=10% кадра в 10% переходов" "$W/low/journal" && ! grep -q "из них живых 1 (на алерт не влияет)" "$W/low/journal"'
check "учёт: rejected LOW_MOTION" 'grep -q ",dych,low_fps,rejected,LOW_MOTION," "$W/low/glitch_events/history.csv"'
check "можно перепроверить просадку (файл .low_fps_recheck)" '[[ -e "$W/low/glitch_events/.low_fps_recheck" ]]'

echo "== динамика от 25% - решает vision"
run_case live 40 REAL_FREEZE
check "vision спросили, алерт ушёл" '[[ $(asked live) -ge 1 ]] && grep -q "^TEXT 🐌 Низкий FPS" "$W/live/tg"'
run_case edge 25 NO_GAME
check "ровно 25% - не отсекается; отказ vision перепроверку не разрешает" '[[ $(asked edge) == 1 && "$(vfile edge)" == "vision_verdict: NO_GAME" && ! -e "$W/edge/glitch_events/.low_fps_recheck" ]]'
run_case none "" REAL_FREEZE
check "замер не посчитался - решает vision, в журнале причина" '[[ $(asked none) -ge 1 ]] && grep -q "динамику картинки посчитать не удалось - решает vision" "$W/none/journal"'

echo "== правило выключено"
run_case off 10 REAL_FREEZE false
check "отсечки нет: vision спросили, алерт ушёл" '[[ $(asked off) -ge 1 ]] && grep -q "^TEXT 🐌 Низкий FPS" "$W/off/tg"'
check "замер снова «на алерт не влияет»" 'grep -q "из них живых 1 (на алерт не влияет)" "$W/off/journal"'
check "GLITCH_LOW_FPS_DYNAMICS_RULE=false выключает, по умолчанию включено, порог 25" \
  '( GLITCH_LOW_FPS_DYNAMICS_RULE=false; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_DYNAMICS_RULE" == false ]] ) && ( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_DYNAMICS_RULE" == true && "$LOW_FPS_DYNAMICS_MIN_PCT" == 25 ]] )'

echo "== перепроверка просадки (fps_watch_loop на имитации -progress)"
# <папка> <что делает подменённый handle_event>: fps 30 при номинале 60 около 12 замеров подряд
watch_case() {
  local F="$W/$1"; mkdir -p "$F/glitch_events"
  ( cd "$F" || exit 1; export STUB_OUT="$F"; source "$W/lib.sh" fwch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    FPS_POLL_INTERVAL=0.5; NOMINAL_FPS=60; LOW_FPS_THRESHOLD=45
    LOW_FPS_CONSECUTIVE_CHECKS=3; LOW_FPS_RECHECK_CHECKS=3; LOW_FPS_RECHECK_MAX=2
    eval "handle_event() { echo \"\$2\" >> \"$F/calls\"; $2; }"
    PF="$F/progress"; frame=0; us=1000000; printf 'frame=0\nout_time_us=1000000\n' > "$PF"
    ( for _ in $(seq 34); do sleep 0.5; frame=$((frame+15)); us=$((us+500000)); printf 'frame=%d\nout_time_us=%d\n' $frame $us >> "$PF"; done ) &
    fps_watch_loop "$PF" > log 2>&1 & wp=$!; sleep 17.5; kill $wp 2>/dev/null; wait 2>/dev/null )
}
calls() { [[ -s "$W/$1/calls" ]] && wc -l < "$W/$1/calls" || echo 0; }
watch_case motion ': > "$LOW_FPS_RECHECK_FILE"'
check "после отсечки по динамике - перепроверки, не больше LOW_FPS_RECHECK_MAX (2): всего 3 события" '[[ $(calls motion) == 3 ]]'
check "в событии - номер перепроверки" 'grep -q "перепроверка 1)$" "$W/motion/calls" && grep -q "перепроверка 2)$" "$W/motion/calls"'
check "журнал: перепроверка и предел" 'grep -q "после отсечки по динамике - перепроверка 1 из 2" "$W/motion/log" && grep -q "перепроверок этой просадки уже 2 - дальше до восстановления не проверяю" "$W/motion/log"'
watch_case vision ':'
check "отказ vision (файла перепроверки нет) - одно событие на просадку, как раньше" '[[ $(calls vision) == 1 ]]'
watch_case alerted ': > "$LOW_FPS_RECHECK_FILE"; write_low_fps_alerted'
check "алерт уже ушёл - перепроверок нет" '[[ $(calls alerted) == 1 ]]'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
