#!/usr/bin/env bash
# Локальная модель «игра / не игра» для низкого FPS (LOW_FPS_LOCAL_MODEL_RULE, 09.11):
# models/game_cls.py на настоящих кадрах, local_model_nogame / local_model_problem с
# подменённым python и путь события в handle_event: уверена «не игра» - vision не
# спрашиваем и алерта нет, иначе - как раньше; не ответила - решает vision.
# Настоящая модель нужна python с onnxruntime и PIL: python3 или GLITCH_LOCAL_MODEL_PYTHON
# (venv); без них эти проверки пропускаются, остальные идут.
# Сеть и Telegram не трогаются: vision и отправка подменены, curl и streamlink -
# запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, FIXTURES, W, GLITCH_MODELS_DIR
LIVE="$FIXTURES/cs2_paragon_ru__freeze_20261102_092727.jpg"     # живой матч CS2 с HUD
LIVE2="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
BREAK="$FIXTURES/cs2_paragon_ru2__low_fps_20261102_075346.jpg"  # перерыв с таймером, ложный алерт 02.11
TRAILER="$FIXTURES/cs2_paragon_ru__low_fps_20261102_082524.jpg" # заставка CS2, ложный алерт 02.11
PY="${GLITCH_LOCAL_MODEL_PYTHON:-python3}"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR GLITCH_LOW_FPS_MINIMAP_RULE GLITCH_LOW_FPS_CONFIRM_MODEL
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
p_game() { "$PY" -I "$GLITCH_MODELS_DIR/game_cls.py" "$GLITCH_MODELS_DIR/game_cls.onnx" "$1" 2>/dev/null | awk '{ print $1 }'; }
le() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a != "" && a != "-" && a + 0 <= b + 0) }'; }

echo "== модель в репозитории"
check "models/game_cls.onnx и game_cls.py на месте" '[[ -s "$GLITCH_MODELS_DIR/game_cls.onnx" && -s "$GLITCH_MODELS_DIR/game_cls.py" ]]'

echo "== game_cls.py на настоящих кадрах"
if "$PY" -I -c 'import numpy, onnxruntime, PIL' >/dev/null 2>&1; then
  check "живой матч CS2 - игра (p >= 0.9)" 'le 0.9 "$(p_game "$LIVE")" && le 0.9 "$(p_game "$LIVE2")"'
  check "перерыв с таймером - не игра (p <= 0.1)" 'le "$(p_game "$BREAK")" 0.1'
  check "заставка CS2 - не игра (p <= 0.1)" 'le "$(p_game "$TRAILER")" 0.1'
  check "нечитаемый кадр - «-», код 0" '[[ "$("$PY" -I "$GLITCH_MODELS_DIR/game_cls.py" "$GLITCH_MODELS_DIR/game_cls.onnx" "$W/nope.jpg" 2>/dev/null)" == "- $W/nope.jpg" ]]'
  check "нет модели - код 2" '"$PY" -I "$GLITCH_MODELS_DIR/game_cls.py" "$W/nope.onnx" "$LIVE" >/dev/null 2>&1; [[ $? == 2 ]]'
  echo "== вход 16:9: fit crop / pad / stretch (game_cls.py и tools/yolo/train.py)"
  cat > "$W/fit_check.py" <<'PYEOF'
import contextlib, os, shutil, sys
import numpy as np
from PIL import Image
repo, w = sys.argv[1], sys.argv[2]
sys.path[:0] = [os.path.join(repo, "models"), os.path.join(repo, "tools", "yolo")]
import game_cls, train
def frame(W, H):
    a = np.full((H, W, 3), 60, np.uint8)
    e = W * 100 // 640
    a[:, :e] = (255, 0, 0); a[:, W - e:] = (255, 0, 0)   # признак только на краях
    return Image.fromarray(a)
def red(x):  # x - 3xSxS 0..1
    return bool(((x[0] > 0.8) & (x[1] < 0.2)).any())
out = []
im = frame(640, 360); im.save(os.path.join(w, "edges.jpg"), quality=95)
x = {f: game_cls.prepare(os.path.join(w, "edges.jpg"), 320, f) for f in game_cls.FITS}
out.append("crop_hides_edges" if not red(x["crop"]) else "crop_sees")
out.append("pad_sees_edges" if red(x["pad"]) else "pad_blind")
out.append("stretch_sees_edges" if red(x["stretch"]) else "stretch_blind")
out.append("pad_bars" if abs(x["pad"][:, 0, :].mean() - 114 / 255) < 1e-6 and abs(x["pad"][:, -1, :].mean() - 114 / 255) < 1e-6 else "pad_nobars")
out.append("shapes_ok" if all(v.shape == (3, 320, 320) for v in x.values()) else "shapes_bad")
same = all(np.array_equal(np.asarray(game_cls.fit_image(frame(W, H), s, f)), np.asarray(train.fit_image(frame(W, H), s, f)))
           for f in ("pad", "stretch") for s in (320, 448) for W, H in ((640, 360), (1280, 720), (854, 480)))
out.append("train_same" if same else "train_differs")
# train.prepare: квадраты нужного размера в cls/, crop - копия как есть, boost - жёсткие ссылки
d = os.path.join(w, "data"); os.makedirs(os.path.join(d, "frames", "ch"), exist_ok=True)
for t in ("t1", "t2"):   # из двух кадров канала первый - train, последний - val
    frame(640, 360).save(os.path.join(d, "frames", "ch", t + ".jpg"))
for f, size in (("pad", 448), ("stretch", 320), ("crop", 320)):
    o = os.path.join(w, "cls_" + f)
    with contextlib.redirect_stdout(sys.stderr):
        train.prepare(d, [("ch", "t1", "game", True), ("ch", "t2", "not_game", False)], set(), o, 2, f, size)
    got = Image.open(os.path.join(o, "train", "game", "ch__t1.jpg")).size
    want = (640, 360) if f == "crop" else (size, size)
    two = os.path.isfile(os.path.join(o, "train", "game", "ch__t1__1.jpg"))
    out.append(f"prepare_{f}_ok" if got == want and two else f"prepare_{f}_bad{got}")
# метка fit в ONNX: дописать и прочитать
m = os.path.join(repo, "models", "game_cls.onnx")
out.append("repo_pad448" if game_cls.load(m)[2:] == (448, "pad") else "repo_other")
old = os.path.join(w, "old_v134.onnx")   # v8_final из v1.34.0 - без метки fit
if os.path.getsize(old) if os.path.exists(old) else 0:
    out.append("old_crop" if game_cls.load(old)[2:] == (320, "crop") else "old_not_crop")
else:
    out.append("old_skip")
for f in ("pad", "zzz"):
    shutil.copy(m, os.path.join(w, f"stamp_{f}.onnx")); train.stamp(os.path.join(w, f"stamp_{f}.onnx"), "fit", f)
out.append("stamp_pad" if game_cls.load(os.path.join(w, "stamp_pad.onnx"))[3] == "pad" else "stamp_bad")
print(" ".join(out))
PYEOF
  git -C "$(dirname "$SRC")" show v1.34.0:models/game_cls.onnx > "$W/old_v134.onnx" 2>/dev/null || rm -f "$W/old_v134.onnx"
  FIT="$("$PY" -I "$W/fit_check.py" "$(dirname "$SRC")" "$W" 2>"$W/fit_check.err")"
  has() { [[ " $FIT " == *" $1 "* ]]; }
  check "crop: признаки на краях 16:9 не видны" 'has crop_hides_edges'
  check "pad и stretch: края видны" 'has pad_sees_edges && has stretch_sees_edges'
  check "pad: серые (114) полосы сверху и снизу, вход 3x320x320" 'has pad_bars && has shapes_ok'
  check "fit_image в train.py и game_cls.py совпадают (pad, stretch; 320, 448; три размера кадра)" 'has train_same'
  check "train.py prepare: pad/stretch - квадрат --imgsz, crop - кадр как есть, boost - копии" 'has prepare_pad_ok && has prepare_stretch_ok && has prepare_crop_ok'
  check "модель в репозитории - fit=pad, вход 448 (с 19.11)" 'has repo_pad448'
  if has old_skip; then echo "  пропуск: нет git или тега v1.34.0 - модель без метки не проверена"
  else check "модель без метки fit (v8_final из v1.34.0) - crop, вход 320" 'has old_crop'; fi
  check "дописанная метка fit=pad читается" 'has stamp_pad'
  check "модель с меткой fit=pad считает кадр" '[[ "$("$PY" -I "$GLITCH_MODELS_DIR/game_cls.py" "$W/stamp_pad.onnx" "$LIVE" 2>/dev/null)" =~ ^[01]\.[0-9]{3}\  ]]'
  check "неизвестный fit - модель не загрузилась, код 2" '"$PY" -I "$GLITCH_MODELS_DIR/game_cls.py" "$W/stamp_zzz.onnx" "$LIVE" >/dev/null 2>&1; [[ $? == 2 ]]'
  check "local_model_problem: всё есть - пусто" '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$PY"; [[ -z "$(local_model_problem)" ]] )'
  check "local_model_nogame: перерыв и живой матч - средняя по двум кадрам" '[[ "$( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$PY"; local_model_nogame "$BREAK" "$LIVE")" == "0.500 1.000,0.000" ]]'
else
  echo "  пропуск: у $PY нет onnxruntime или PIL (sudo apt install python3-onnxruntime python3-pil или GLITCH_LOCAL_MODEL_PYTHON=<venv>/bin/python)"
  SKIP=1
fi

echo "== local_model_nogame с подменённым python"
lmn() { ( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$W/fakepy"; LOCAL_MODEL_TIMEOUT=1; local_model_nogame a.jpg b.jpg ); }
check "средняя «не игра» и по кадрам" '[[ "$(FAKE_OUT=$'"'"'0.000 a.jpg\n0.100 b.jpg\n'"'"' lmn)" == "0.950 1.000,0.900" ]]'
check "нечитаемый кадр («-») не считается" '[[ "$(FAKE_OUT=$'"'"'- a.jpg\n0.200 b.jpg\n'"'"' lmn)" == "0.800 0.800" ]]'
check "ни один кадр не прочитался - пусто" '[[ -z "$(FAKE_OUT=$'"'"'- a.jpg\n- b.jpg\n'"'"' lmn)" ]]'
check "модель упала (код 2) - пусто" '[[ -z "$(FAKE_OUT="" FAKE_RC=2 lmn)" ]]'
check "не успела за LOCAL_MODEL_TIMEOUT - пусто" '[[ -z "$(FAKE_OUT=$'"'"'0.000 a.jpg\n'"'"' FAKE_SLEEP=3 lmn)" ]]'

echo "== local_model_problem"
lmp() { ( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; LOCAL_MODEL_PYTHON="$W/fakepy"; "$@"; local_model_problem ); }
check "нет файла модели" 'lmp eval "LOCAL_MODEL_FILE=$W/nope.onnx" | grep -q "^нет файла $W/nope.onnx"'
check "нет onnxruntime - подсказка apt" 'FAKE_RC=1 lmp true | grep -q "sudo apt install python3-onnxruntime python3-pil"'
check "всё есть - пусто" '[[ -z "$(lmp true)" ]]'

echo "== путь события low_fps"
cat > "$W/stubs.sh" <<'EOF'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1 | $2" >> "$STUB_OUT/tg"; }
stream_url() { return 1; }
EOF
# <папка> <ответ local_model_nogame или REAL - настоящая модель> [кадр, $LIVE] [правило, true]
run_case() {
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"
  ( cd "$D" || exit 1
    export STUB_OUT="$D" IMG="${3:-$LIVE}" LM="$2"; source "$W/lib.sh" lmch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_CONFIRM_MODEL=""; LOW_FPS_LOCAL_MODEL_RULE="${4:-true}"
    if [[ "$LM" == REAL ]]; then LOCAL_MODEL_PYTHON="$PY"
    else local_model_nogame() { echo called >> "$STUB_OUT/lm_calls"; printf '%s' "$LM"; }; fi
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    vision_check_low_fps() { echo asked >> "$STUB_OUT/vision"; echo REAL_FREEZE; }
    vision_ask() { echo "YES YES YES"; }
    low_fps_dynamics() { :; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 4
    game_state_now > "$STUB_OUT/game_state" ) > "$D/journal" 2>&1
}
asked() { [[ -s "$W/$1/vision" ]]; }
mfile() { cat "$W/$1"/glitch_events/low_fps_*/measure.txt 2>/dev/null; }
vfile() { cat "$W/$1"/glitch_events/low_fps_*/vision_verdict.txt 2>/dev/null; }

run_case cut "0.950 1.000,0.900,0.950"
check "уверена «не игра» - vision не спрошена, в Telegram ничего" '! asked cut && [[ ! -s "$W/cut/tg" ]]'
check "вердикт LOCAL_NO_GAME, причина в журнале" '[[ "$(vfile cut)" == "vision_verdict: LOCAL_NO_GAME" ]] && grep -q "отклонено без vision (локальная модель: не игра (вероятность 0.950, по кадрам 1.000,0.900,0.950))" "$W/cut/journal"'
check "measure.txt: ответ модели" 'mfile cut | grep -qx "local_model_nogame: 0.950" && mfile cut | grep -qx "local_model_frames: 1.000,0.900,0.950"'
check "состояние игры - «не игра», как после NO_GAME от vision" '[[ "$(cat "$W/cut/game_state")" == NOGAME ]]'
run_case edge "0.500 0.500"
check "ровно LOCAL_MODEL_NOGAME_MIN (0.5, с 12.11) - тоже отсекается" '! asked edge && [[ "$(vfile edge)" == "vision_verdict: LOCAL_NO_GAME" ]]'
run_case unsure "0.499 0.499"
check "чуть ниже порога - решает vision, алерт уходит" 'asked unsure && grep -q "^TEXT 🐌 Низкий FPS" "$W/unsure/tg" && grep -q "вероятность «не игра» 0.499 (по кадрам 0.499) - решает vision" "$W/unsure/journal"'
check "measure.txt: ответ модели и при пропуске" 'mfile unsure | grep -qx "local_model_nogame: 0.499"'
run_case silent ""
check "модель не ответила - решает vision, алерт уходит" 'asked silent && grep -q "^TEXT 🐌 Низкий FPS" "$W/silent/tg" && grep -q "локальная модель не ответила - решает vision" "$W/silent/journal"'
run_case off "0.990 0.990" "$LIVE" false
check "правило выключено - модель не вызывается, решает vision" '[[ ! -e "$W/off/lm_calls" ]] && asked off && grep -q "^TEXT 🐌 Низкий FPS" "$W/off/tg"'
if (( SKIP == 0 )); then
  run_case real_break REAL "$BREAK"
  check "настоящая модель: перерыв 02.11 07:53 - без vision и без алерта" '! asked real_break && [[ "$(vfile real_break)" == "vision_verdict: LOCAL_NO_GAME" && ! -s "$W/real_break/tg" ]]'
  run_case real_live REAL "$LIVE"
  check "настоящая модель: живой матч - решает vision, алерт уходит" 'asked real_live && grep -q "^TEXT 🐌 Низкий FPS" "$W/real_live/tg"'
fi

echo "== настройки"
check "по умолчанию включено, порог 0.5" '( unset GLITCH_LOW_FPS_LOCAL_MODEL_RULE; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_LOCAL_MODEL_RULE" == true && "$LOCAL_MODEL_NOGAME_MIN" == 0.5 ]] )'
check "выключатель GLITCH_LOW_FPS_LOCAL_MODEL_RULE=false" '( GLITCH_LOW_FPS_LOCAL_MODEL_RULE=false; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOW_FPS_LOCAL_MODEL_RULE" == false ]] )'
check "без GLITCH_MODELS_DIR - models/ рядом с файлом скрипта" '( unset GLITCH_MODELS_DIR; source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$LOCAL_MODEL_FILE" == "$W/models/game_cls.onnx" ]] )'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL$( (( SKIP )) && echo "   (настоящая модель пропущена: нет onnxruntime)")   (папка: $W)"
(( FAIL == 0 ))
