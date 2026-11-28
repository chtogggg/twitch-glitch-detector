#!/usr/bin/env bash
# 1.25.0: «Возможное рассыпание картинки» достижимо - порог scdet 40, vision решает,
# GLITCH только дважды подряд, первая неделя - замер без алерта (CORRUPTION_VISUAL_ALERT).
# 1.26.0: алерт включён по умолчанию, вопрос задаётся OPENAI_CORRUPTION_MODEL (gpt-5.4).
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
IMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"

echo "== порог и подтверждение"
check "порог scdet 40 (было 92 - недостижим)" 'grep -q "^SCDET_HARD_THRESHOLD=40 " "$SRC"'
check "по умолчанию (1.26.0) алерт включён" '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$CORRUPTION_VISUAL_ALERT" == true ]] )'
check "GLITCH_CORRUPTION_VISUAL_ALERT=false - снова замер" '( export GLITCH_CORRUPTION_VISUAL_ALERT=false; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$CORRUPTION_VISUAL_ALERT" == false ]] )'
md() {   # [GLITCH_CORRUPTION_MODEL]: модель вопроса про рассыпание и модель вопроса про фриз
  ( [[ $# -ge 1 ]] && export GLITCH_CORRUPTION_MODEL="$1"; source "$W/lib.sh" mdch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"
    vision_ask() { echo "$OPENAI_VISION_MODEL" >> "$W/models"; echo "CUT GAME"; }
    : > "$W/models"; vision_check_corruption /dev/null >/dev/null 2>&1; vision_check_freeze /dev/null >/dev/null 2>&1
    tr '\n' ' ' < "$W/models" )
}
check "рассыпание - gpt-5.4, фриз - прежняя gpt-5.4-nano ($(md))" '[[ "$(md)" == "gpt-5.4 gpt-5.4-nano "* ]]'
check "GLITCH_CORRUPTION_MODEL=gpt-5.4-mini - другая модель для рассыпания" '[[ "$(md gpt-5.4-mini)" == "gpt-5.4-mini gpt-5.4-nano "* ]]'
check "в вопросе оговорка про стилизованные эффекты" 'grep -q "Не путай с намеренными эффектами самой игры, ролика или оверлея" "$PR/corruption.txt"'
vc() {   # <ответы vision через |> [CORRUPTION_GLITCH_CONFIRM]: вердикт и число вопросов
  ( source "$W/lib.sh" vcch 720p60 >/dev/null 2>&1; OUT_ROOT="$W"; : > "$W/n"; CORRUPTION_GLITCH_CONFIRM="${2:-true}"
    printf '%s\n' ${1//|/ } > "$W/q"
    vision_ask() { echo x >> "$W/n"; local a; a=$(head -n1 "$W/q"); sed -i 1d "$W/q"; [[ "$a" == "-" ]] || echo "$a"; }
    echo "$(vision_check_corruption /dev/null 2>/dev/null) $(wc -l < "$W/n")" )
}
check "GLITCH, GLITCH -> GLITCH (2 вопроса)" '[[ "$(vc "GLITCH|GLITCH")" == "GLITCH 2" ]]'
check "GLITCH, CUT -> CUT (не подтвердилось)" '[[ "$(vc "GLITCH|CUT")" == "CUT 2" ]]'
check "CUT -> CUT без второго вопроса" '[[ "$(vc "CUT")" == "CUT 1" ]]'
check "нет ответа -> VISION_DOWN (алерта нет, с 12.11)" '[[ "$(vc "-")" == "VISION_DOWN 1" ]]'
check "CORRUPTION_GLITCH_CONFIRM=false - один вопрос" '[[ "$(vc "GLITCH" false)" == "GLITCH 1" ]]'

ev() {   # <папка> <CORRUPTION_VISUAL_ALERT> <ответы>: событие corruption_visual целиком
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ( export STUB_OUT="$D" IMG="$IMG"; source "$W/lib.sh" evch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; CORRUPTION_VISUAL_ALERT="$2"
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    eval "vision_check_corruption() { echo $3; }"
    handle_event corruption_visual "Скачок кадров (scdet): 57.3 (порог 40)"; sleep 4 ) > journal 2>&1
  cd "$W" || exit 1
}
echo "== замер: GLITCH без алерта"
ev meas false GLITCH
check "вердикт GLITCH_MEASURED, причина в журнале" 'grep -q "алерт выключен (CORRUPTION_VISUAL_ALERT=false) - замер" "$W/meas/journal" && grep -q "GLITCH_MEASURED" "$W"/meas/glitch_events/corruption_visual_*/vision_verdict.txt'
check "в группу ничего, скриншот остался" '! grep -q "^TEXT" "$W/meas/tg" 2>/dev/null && ls "$W"/meas/glitch_events/corruption_visual_*/screenshot.jpg >/dev/null 2>&1'
echo "== алерт включён"
ev live true GLITCH
check "GLITCH -> «🧩⚠️» со скачком scdet в тексте" 'grep -q "^TEXT 🧩⚠️ Возможное рассыпание картинки.*Скачок кадров (scdet): 57.3" "$W/live/tg"'
ev cut true CUT
check "CUT -> отклонено, алерта нет" 'grep -q "vision-проверка отклонила (похоже на обычный кат" "$W/cut/journal" && ! grep -q "^TEXT" "$W/cut/tg" 2>/dev/null'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
