#!/usr/bin/env bash
# Локальная модель «брак / ок» для рассыпания (CORRUPTION_LOCAL_MODEL_RULE, 09.11):
# models/brak_cls.py на настоящих кадрах, local_model_brak / local_model_problem с
# подменённым python и путь события corruption_visual в handle_event: уверена, что
# порчи нет, - vision не спрашиваем и алерта нет, иначе - как раньше; не ответила -
# решает vision.
# Настоящая модель нужна python с onnxruntime и PIL: python3 или GLITCH_LOCAL_MODEL_PYTHON
# (venv); без них эти проверки пропускаются, остальные идут.
# Сеть и Telegram не трогаются: vision и отправка подменены, curl и streamlink -
# запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, FIXTURES, W, GLITCH_MODELS_DIR
LIVE="$FIXTURES/cs2_paragon_ru__freeze_20261102_092727.jpg"   # живой матч CS2 с HUD, 1280x720
CUT="$FIXTURES/cs2_paragon_ru__corruption_visual_20261104_131548.jpg"   # смена камеры, scdet сработал, vision: CUT
BRAK="$FIXTURES/brak__fissure_dota_ru_noise.jpg"     # кадр эфира, испорченный corrupt.py (шум в P-кадрах), канала нет в обучении
BRAK2="$FIXTURES/brak__cs2_paragon_ru_key.jpg"       # то же, шум в ключевом кадре
PY="${GLITCH_LOCAL_MODEL_PYTHON:-python3}"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_CORRUPTION_LOCAL_MODEL_RULE
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0; SKIP=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# Подменный python: печатает $FAKE_OUT, код выхода $FAKE_RC, спит $FAKE_SLEEP с.
cat > "$W/fakepy" <<'EOF'
#!/bin/bash
[[ -n "${FAKE_SLEEP:-}" ]] && sleep "$FAKE_SLEEP"
printf '%s' "${FAKE_OUT:-}"
exit "${FAKE_RC:-0}"
EOF
chmod +x "$W/fakepy"
p_brak() { "$PY" -I "$GLITCH_MODELS_DIR/brak_cls.py" "$GLITCH_MODELS_DIR/brak_cls.onnx" "$1" 2>/dev/null | awk '{ print $1 }'; }
le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a != "" && a != "-" && a + 0 <= b + 0) }'; }

echo "== модель в репозитории"
check "models/brak_cls.onnx и brak_cls.py на месте" '[[ -s "$GLITCH_MODELS_DIR/brak_cls.onnx" && -s "$GLITCH_MODELS_DIR/brak_cls.py" ]]'

echo "== brak_cls.py на настоящих кадрах"
if "$PY" -I -c 'import numpy, onnxruntime, PIL' >/dev/null 2>&1; then
  check "живой матч CS2 - не брак (p <= 0.01)" 'le "$(p_brak "$LIVE")" 0.01'
  check "смена камеры, на которую сработал scdet, - не брак (p <= 0.01)" 'le "$(p_brak "$CUT")" 0.01'
  check "испорченный кадр (шум в P-кадрах) - брак (p >= 0.9)" 'le 0.9 "$(p_brak "$BRAK")"'
  check "испорченный кадр (шум в ключевом кадре) - брак (p >= 0.9)" 'le 0.9 "$(p_brak "$BRAK2")"'
  check "нечитаемый кадр - «-», код 0" '[[ "$("$PY" -I "$GLITCH_MODELS_DIR/brak_cls.py" "$GLITCH_MODELS_DIR/brak_cls.onnx" "$W/nope.jpg" 2>/dev/null)" == "- $W/nope.jpg" ]]'
  check "нет модели - код 2" '"$PY" -I "$GLITCH_MODELS_DIR/brak_cls.py" "$W/nope.onnx" "$LIVE" >/dev/null 2>&1; [[ $? == 2 ]]'
  check "local_model_problem для «брака»: всё есть - пусто" '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$PY"; [[ -z "$(local_model_problem "$BRAK_MODEL_FILE" "$MODELS_DIR/brak_cls.py")" ]] )'
  check "local_model_brak: вероятность на испорченном кадре" 'le 0.9 "$( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$PY"; local_model_brak "$BRAK")"'
else
  echo "  пропуск: у $PY нет onnxruntime или PIL (sudo apt install python3-onnxruntime python3-pil или GLITCH_LOCAL_MODEL_PYTHON=<venv>/bin/python)"
  SKIP=1
fi

echo "== local_model_brak с подменённым python"
lmb() { ( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$W/fakepy"; LOCAL_MODEL_TIMEOUT=1; local_model_brak a.jpg ); }
check "вероятность «брака»" '[[ "$(FAKE_OUT=$'"'"'0.042 a.jpg\n'"'"' lmb)" == "0.042" ]]'
check "кадр не прочитался («-») - пусто" '[[ -z "$(FAKE_OUT=$'"'"'- a.jpg\n'"'"' lmb)" ]]'
check "модель упала (код 2) - пусто" '[[ -z "$(FAKE_OUT="" FAKE_RC=2 lmb)" ]]'
check "не успела за LOCAL_MODEL_TIMEOUT - пусто" '[[ -z "$(FAKE_OUT=$'"'"'0.000 a.jpg\n'"'"' FAKE_SLEEP=3 lmb)" ]]'

echo "== local_model_problem для «брака»"
lmp() { ( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$W/fakepy"; "$@"; local_model_problem "$BRAK_MODEL_FILE" "$MODELS_DIR/brak_cls.py" ); }
check "нет файла модели" 'lmp eval "BRAK_MODEL_FILE=$W/nope.onnx" | grep -q "^нет файла $W/nope.onnx"'
check "нет brak_cls.py" 'lmp eval "MODELS_DIR=$W/nomodels; BRAK_MODEL_FILE=$GLITCH_MODELS_DIR/brak_cls.onnx" | grep -q "^нет файла $W/nomodels/brak_cls.py"'
check "нет onnxruntime - подсказка apt" 'FAKE_RC=1 lmp true | grep -q "sudo apt install python3-onnxruntime python3-pil"'

echo "== путь события corruption_visual"
cat > "$W/stubs.sh" <<'EOF'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1 | $2" >> "$STUB_OUT/tg"; }
stream_url() { return 1; }
EOF
# <папка> <ответ local_model_brak или REAL - настоящая модель> [кадр, $LIVE] [правило, true] [ответ vision, GLITCH]
run_case() {
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  ( cd "$D" || exit 1
    export STUB_OUT="$D" IMG="${3:-$LIVE}" LB="$2"; source "$W/lib.sh" bmch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; CORRUPTION_VISUAL_ALERT=true; CORRUPTION_LOCAL_MODEL_RULE="${4:-true}"
    if [[ "$LB" == REAL ]]; then LOCAL_MODEL_PYTHON="$PY"
    else local_model_brak() { echo called >> "$STUB_OUT/lb_calls"; printf '%s' "$LB"; }; fi
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    eval "vision_check_corruption() { echo asked >> \"\$STUB_OUT/vision\"; echo ${5:-GLITCH}; }"
    handle_event corruption_visual "Скачок кадров (scdet): 57.3 (порог 40)"; sleep 4 ) > "$D/journal" 2>&1
}
asked() { [[ -s "$W/$1/vision" ]]; }
mfile() { cat "$W/$1"/glitch_events/corruption_visual_*/measure.txt 2>/dev/null; }
vfile() { cat "$W/$1"/glitch_events/corruption_visual_*/vision_verdict.txt 2>/dev/null; }

run_case cut "0.004"
check "уверена, что порчи нет, - vision не спрошена, в Telegram ничего" '! asked cut && ! grep -q "^TEXT" "$W/cut/tg" 2>/dev/null'
check "вердикт LOCAL_NO_BRAK, в журнале - «отклонено без vision» и причина" '[[ "$(vfile cut)" == "vision_verdict: LOCAL_NO_BRAK" ]] && grep -q "отклонено без vision (локальная модель: порчи на кадре нет (вероятность брака 0.004, порог 0.1))" "$W/cut/journal"'
check "measure.txt: ответ модели" 'mfile cut | grep -qx "local_model_brak: 0.004"'
run_case mid "0.050"
check "0.05 - с 12.11 тоже отсекается (порог 0.1)" '! asked mid && [[ "$(vfile mid)" == "vision_verdict: LOCAL_NO_BRAK" ]]'
run_case edge "0.100"
check "ровно BRAK_MODEL_OK_MAX (0.1) - решает vision" 'asked edge && grep -q "вероятность брака 0.100 - решает vision" "$W/edge/journal"'
run_case sure "0.970"
check "брак - решает vision, GLITCH - алерт «🧩⚠️»" 'asked sure && grep -q "^TEXT 🧩⚠️ Возможное рассыпание картинки" "$W/sure/tg" && mfile sure | grep -qx "local_model_brak: 0.970"'
run_case sure_cut "0.970" "$LIVE" true CUT
check "брак, но vision ответила CUT - отклонено vision, как раньше" 'grep -q "vision-проверка отклонила (похоже на обычный кат" "$W/sure_cut/journal" && ! grep -q "^TEXT" "$W/sure_cut/tg" 2>/dev/null'
run_case silent ""
check "модель не ответила - решает vision, алерт уходит" 'asked silent && grep -q "^TEXT 🧩⚠️" "$W/silent/tg" && grep -q "локальная модель «брак / ок» не ответила - решает vision" "$W/silent/journal"'
run_case off "0.010" "$LIVE" false
check "правило выключено - модель не вызывается, решает vision" '[[ ! -e "$W/off/lb_calls" ]] && asked off && grep -q "^TEXT 🧩⚠️" "$W/off/tg"'
if (( SKIP == 0 )); then
  run_case real_cut REAL "$CUT"
  check "настоящая модель: смена камеры - без vision и без алерта" '! asked real_cut && [[ "$(vfile real_cut)" == "vision_verdict: LOCAL_NO_BRAK" ]] && ! grep -q "^TEXT" "$W/real_cut/tg" 2>/dev/null'
  run_case real_brak REAL "$BRAK"
  check "настоящая модель: испорченный кадр - решает vision, алерт уходит" 'asked real_brak && grep -q "^TEXT 🧩⚠️" "$W/real_brak/tg"'
fi

echo "== настройки"
check "по умолчанию включено, порог 0.1" '( unset GLITCH_CORRUPTION_LOCAL_MODEL_RULE; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$CORRUPTION_LOCAL_MODEL_RULE" == true && "$BRAK_MODEL_OK_MAX" == 0.1 ]] )'
check "выключатель GLITCH_CORRUPTION_LOCAL_MODEL_RULE=false" '( GLITCH_CORRUPTION_LOCAL_MODEL_RULE=false; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$CORRUPTION_LOCAL_MODEL_RULE" == false ]] )'
check "без GLITCH_MODELS_DIR - models/ рядом с файлом скрипта" '( unset GLITCH_MODELS_DIR; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$BRAK_MODEL_FILE" == "$W/models/brak_cls.onnx" ]] )'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL$( (( SKIP )) && echo "   (настоящая модель пропущена: нет onnxruntime)")   (папка: $W)"
(( FAIL == 0 ))
