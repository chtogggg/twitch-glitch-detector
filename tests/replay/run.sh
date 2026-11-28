#!/usr/bin/env bash
# Низкий FPS на повторе или хайлайте: vision отвечает REPLAY (шаг 2 вопроса),
# алерт не уходит, состояние «игра идёт» не сбрасывается.
# Сеть и Telegram не трогаются: vision_ask и отправка подменены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, FIXTURES, W
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cat > "$W/stubs.sh" <<'STUB'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1" >> "$STUB_OUT/tg"; }
stream_url() { return 1; }
STUB
IMG="$FIXTURES/cs2_paragon_ru2__low_fps_20261102_144720.jpg"   # плашка ESL «REPLAY», алерт 02.11 14:47

echo "== вопрос"
check "шаг про повтор в обоих вопросах (кадр и ролик)" '[[ $(cat "$PR"/low_fps_{frame,clip}.txt | grep -c "Шаг 2 - ПОВТОР ЛИ ЭТО") == 2 ]]'
check "перерыв трансляции и игра в маленьком окошке - NO_GAME в обоих вопросах (1.27.2)" '[[ $(cat "$PR"/low_fps_{frame,clip}.txt | grep -c "«ПРОДОЛЖИМ ЧЕРЕЗ 05:03»") == 2 && $(cat "$PR"/low_fps_{frame,clip}.txt | grep -c "Таймер раунда на табло счёта, тактический таймаут и пауза в игре - не перерыв трансляции") == 2 && $(cat "$PR"/low_fps_{frame,clip}.txt | grep -c "картинка игры занимает меньше половины экрана") == 2 ]]'
check "REPLAY в списке ответов обоих вопросов" '[[ $(grep -l "Только одно слово: NO_GAME, REPLAY, STATIC_OK, GLITCH или REAL_FREEZE." "$PR"/low_fps_{frame,clip}.txt | wc -l) == 2 ]]'
q() {   # <ответ vision> [кадров]: вердикт и состояние игры
  ( source "$W/lib.sh" qch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"
    write_game_state() { echo "$1" > "$W/gs"; }; : > "$W/gs"
    eval "vision_ask() { echo '$1'; }"
    local -a fr=(); local i; for ((i = 0; i < ${2:-5}; i++)); do fr+=("$IMG"); done
    echo "$(vision_check_low_fps "${fr[@]}" 2>/dev/null) $(cat "$W/gs")" )
}
check "REPLAY -> REPLAY, игра идёт" '[[ "$(q REPLAY)" == "REPLAY GAME" ]]'
check "REPLAY по одному кадру" '[[ "$(q REPLAY 1)" == "REPLAY GAME" ]]'
check "«REPLAY.» с точкой" '[[ "$(q "REPLAY.")" == "REPLAY GAME" ]]'
check "NO_GAME по-прежнему NO_GAME" '[[ "$(q NO_GAME)" == "NO_GAME NOGAME" ]]'
check "REAL_FREEZE по-прежнему REAL_FREEZE" '[[ "$(q REAL_FREEZE)" == "REAL_FREEZE GAME" ]]'

ev() {   # <папка> <вердикт>: событие low_fps целиком
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ( export STUB_OUT="$D" IMG="$IMG"; source "$W/lib.sh" evch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_MINIMAP_CHECK=false
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    eval "vision_check_low_fps() { echo $2; }"
    low_fps_dynamics() { :; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 6 ) > journal 2>&1
  cd "$W" || exit 1
}
echo "== событие"
ev rep REPLAY
check "REPLAY -> отклонено, причина в журнале" 'grep -q "vision-проверка отклонила (идёт повтор или хайлайт" "$W/rep/journal"'
check "REPLAY -> в группу ничего, вердикт записан" '! grep -q "^TEXT" "$W/rep/tg" 2>/dev/null && grep -q "vision_verdict: REPLAY" "$W"/rep/glitch_events/low_fps_*/vision_verdict.txt'
ev live REAL_FREEZE
check "REAL_FREEZE -> алерт уходит как раньше" 'grep -q "^TEXT" "$W/live/tg"'
echo "== --vision-test"
check "REPLAY считается отклонением" '( source "$W/lib.sh" vt 720p60 >/dev/null 2>&1; [[ "$(vt_reject low_fps REPLAY)" == 1 ]] )'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
