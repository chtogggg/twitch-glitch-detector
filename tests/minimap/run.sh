#!/usr/bin/env bash
# Фильтр по миникарте для низкого FPS (1.28.0, LOW_FPS_MINIMAP_RULE): после
# подтверждения REAL_FREEZE vision спрашивают про миникарту; «нет» -
# переспрос, два «нет» подряд - алерт не уходит (NO_MINIMAP). «есть» со
# второго раза, вердикт GLITCH - алерт уходит; пустой ответ vision - алерта нет
# (VISION_DOWN, с 12.11).
# Сеть и Telegram не трогаются: vision_ask и отправка подменены, curl и
# streamlink - запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, PR, FIXTURES, W
IMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_LOW_FPS_MINIMAP_RULE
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

# <папка> <вердикт low_fps> <ответы про миникарту по порядку через ;>
# vision_ask отдаёт ответы по очереди (файл-счётчик: зовётся через $(...)).
run_case() {
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  printf '%s\n' "$3" | tr ';' '\n' > "$D/answers"
  ( cd "$D" || exit 1
    export STUB_OUT="$D" IMG; source "$W/lib.sh" mmch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    eval "vision_check_low_fps() { echo $2; }"
    vision_ask() { local n; n=$(( $(cat "$STUB_OUT/asked_n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_OUT/asked_n"
                   sed -n "${n}p" "$STUB_OUT/answers"; }
    low_fps_dynamics() { :; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 4 ) > "$D/journal" 2>&1
}
asked() { cat "$W/$1/asked_n" 2>/dev/null || echo 0; }
mfile() { cat "$W/$1"/glitch_events/low_fps_*/measure.txt 2>/dev/null; }
vfile() { cat "$W/$1"/glitch_events/low_fps_*/vision_verdict.txt 2>/dev/null; }

echo "== два «нет» подряд - алерта нет"
run_case no2 REAL_FREEZE "NO NO YES;NO NO NO"
check "вопрос задан дважды" '[[ $(asked no2) == 2 ]]'
check "вердикт NO_MINIMAP, в журнале причина" '[[ "$(vfile no2)" == "vision_verdict: NO_MINIMAP" ]] && grep -q "vision-проверка отклонила (миникарты нет (два ответа подряд)" "$W/no2/journal"'
check "в Telegram ничего" '[[ ! -s "$W/no2/tg" ]]'
check "measure.txt: оба ответа" 'mfile no2 | grep -qx "minimap_answer: NO NO YES / NO NO NO" && mfile no2 | grep -qx "minimap: NO"'

echo "== «нет», потом «есть» - алерт уходит"
run_case noyes REAL_FREEZE "NO YES YES;YES YES YES"
check "вопрос задан дважды" '[[ $(asked noyes) == 2 ]]'
check "алерт «Низкий FPS» ушёл" 'grep -q "^TEXT 🐌 Низкий FPS" "$W/noyes/tg"'
check "измерение: YES, оба ответа" 'mfile noyes | grep -qx "minimap: YES" && mfile noyes | grep -qx "minimap_answer: NO YES YES / YES YES YES"'

echo "== «есть» с первого раза - один вопрос, алерт уходит"
run_case yes REAL_FREEZE "YES YES YES"
check "вопрос задан один раз" '[[ $(asked yes) == 1 ]]'
check "алерт ушёл, вердикт REAL_FREEZE" 'grep -q "^TEXT 🐌 Низкий FPS" "$W/yes/tg" && [[ "$(vfile yes)" == "vision_verdict: REAL_FREEZE" ]]'
check "в журнале - без «на алерт не влияет»" 'grep -q "миникарта YES (ответ vision: YES YES YES); на канале миникарта в 1/1 последних подтверждённых$" "$W/yes/journal"'

echo "== vision не ответила - алерта нет (VISION_DOWN)"
run_case empty REAL_FREEZE ""
check "алерта нет, вердикт VISION_DOWN" '[[ ! -s "$W/empty/tg" && "$(vfile empty)" == "vision_verdict: VISION_DOWN" ]]'
check "в журнале «нет ответа vision»" 'grep -q "замер миникарты - нет ответа vision" "$W/empty/journal"'
run_case noempty REAL_FREEZE "NO NO NO;"
check "«нет», потом пусто - тоже VISION_DOWN" '[[ ! -s "$W/noempty/tg" && $(asked noempty) == 2 && "$(vfile noempty)" == "vision_verdict: VISION_DOWN" ]]'

echo "== GLITCH и выключенное правило"
run_case glitch GLITCH "NO NO NO;NO NO NO"
check "GLITCH: про миникарту не спрашиваем, алерт ушёл" '[[ $(asked glitch) == 0 ]] && grep -q "Низкий FPS с повреждением" "$W/glitch/tg"'
check "выключатель GLITCH_LOW_FPS_MINIMAP_RULE=false" '( GLITCH_LOW_FPS_MINIMAP_RULE=false; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_MINIMAP_RULE" == false ]] )'
check "--vision-test считает NO_MINIMAP отказом" '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ $(vt_reject low_fps NO_MINIMAP) == 1 ]] )'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
