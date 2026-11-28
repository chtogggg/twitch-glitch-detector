#!/usr/bin/env bash
# Каскад для низкого FPS (1.28.0, LOW_FPS_CONFIRM_MODEL): подтверждённое
# первой моделью и фильтром миникарты переспрашивается сильной моделью; её
# отказ - алерта нет, её GLITCH - алерт «фриз+глитч», нет ответа - алерта нет
# (VISION_DOWN, с 12.11); без подтверждения первой моделью она не спрашивается.
# Сеть и Telegram не трогаются: vision_ask и отправка подменены, curl и
# streamlink - запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, PR, FIXTURES, W
IMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_LOW_FPS_MINIMAP_RULE GLITCH_LOW_FPS_CONFIRM_MODEL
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

# <папка> <вердикт первой модели> <вердикт сильной модели> [миникарта, YES] [LOW_FPS_CONFIRM_MODEL, gpt-5.4]
run_case() {
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  ( cd "$D" || exit 1
    export STUB_OUT="$D" IMG FIRST="$2" BIG="$3" MM="${4:-YES}"; source "$W/lib.sh" csch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_CONFIRM_MODEL="${5-gpt-5.4}"
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    vision_check_low_fps() { echo "$OPENAI_VISION_MODEL" >> "$STUB_OUT/models"
      if [[ "$OPENAI_VISION_MODEL" == "$LOW_FPS_CONFIRM_MODEL" ]]; then echo "$BIG"; else echo "$FIRST"; fi; }
    vision_ask() { echo "$MM YES YES"; }
    low_fps_dynamics() { :; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 4 ) > "$D/journal" 2>&1
}
big_asked() { grep -cx "gpt-5.4" "$W/$1/models" 2>/dev/null; }
mfile() { cat "$W/$1"/glitch_events/low_fps_*/measure.txt 2>/dev/null; }
vfile() { cat "$W/$1"/glitch_events/low_fps_*/vision_verdict.txt 2>/dev/null; }

echo "== сильная модель не подтвердила - алерта нет"
run_case static REAL_FREEZE STATIC_OK
check "сильная модель спрошена один раз" '[[ $(big_asked static) == 1 ]]'
check "вердикт её (STATIC_OK), причина в журнале" '[[ "$(vfile static)" == "vision_verdict: STATIC_OK" ]] && grep -q "отклонила (вторая модель gpt-5.4 ответила STATIC_OK (первая - подтвердила))" "$W/static/journal"'
check "в Telegram ничего" '[[ ! -s "$W/static/tg" ]]'
check "measure.txt: оба вердикта" 'mfile static | grep -qx "first_verdict: REAL_FREEZE" && mfile static | grep -qx "confirm_verdict: STATIC_OK" && mfile static | grep -qx "confirm_model: gpt-5.4"'
run_case nogame GLITCH NO_GAME
check "первая GLITCH, сильная NO_GAME - тоже без алерта" '[[ ! -s "$W/nogame/tg" && "$(vfile nogame)" == "vision_verdict: NO_GAME" ]]'

echo "== подтвердила - алерт уходит"
run_case real REAL_FREEZE REAL_FREEZE
check "алерт «Низкий FPS» ушёл, в журнале «gpt-5.4 подтвердила»" 'grep -q "^TEXT 🐌 Низкий FPS" "$W/real/tg" && grep -q "gpt-5.4 подтвердила (REAL_FREEZE)" "$W/real/journal"'
run_case glitch REAL_FREEZE GLITCH
check "сильная GLITCH - алерт «фриз+глитч»" 'grep -q "Низкий FPS с повреждением" "$W/glitch/tg" && [[ "$(vfile glitch)" == "vision_verdict: GLITCH" ]]'

echo "== сильная модель не ответила - алерта нет (VISION_DOWN)"
run_case empty REAL_FREEZE ""
check "алерта нет, вердикт VISION_DOWN, в журнале «не ответила»" '[[ ! -s "$W/empty/tg" && "$(vfile empty)" == "vision_verdict: VISION_DOWN" ]] && grep -q "gpt-5.4 не ответила (первая: REAL_FREEZE)" "$W/empty/journal"'
run_case empty2 REAL_FREEZE VISION_DOWN
check "то же, если сильная модель вернула VISION_DOWN" '[[ ! -s "$W/empty2/tg" && "$(vfile empty2)" == "vision_verdict: VISION_DOWN" ]]'

echo "== когда сильную модель не спрашиваем"
run_case first_no NO_GAME REAL_FREEZE
check "первая отказала - сильную не спрашиваем" '[[ $(big_asked first_no) == 0 && ! -s "$W/first_no/tg" ]]'
run_case mm_no REAL_FREEZE REAL_FREEZE NO
check "нет миникарты - сильную не спрашиваем" '[[ $(big_asked mm_no) == 0 && "$(vfile mm_no)" == "vision_verdict: NO_MINIMAP" ]]'
run_case off REAL_FREEZE STATIC_OK YES ""
check "каскад выключен (пусто) - один вопрос, алерт уходит" '[[ $(wc -l < "$W/off/models") == 1 ]] && grep -q "^TEXT 🐌 Низкий FPS" "$W/off/tg"'
check "выключатель GLITCH_LOW_FPS_CONFIRM_MODEL=" '( GLITCH_LOW_FPS_CONFIRM_MODEL=; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ -z "$LOW_FPS_CONFIRM_MODEL" ]] )'
check "по умолчанию - gpt-5.4" '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_CONFIRM_MODEL" == gpt-5.4 ]] )'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
