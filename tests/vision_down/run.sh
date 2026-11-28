#!/usr/bin/env bash
# Vision недоступна - не слать непроверенное (решение 03.11): не ответила
# и на второй заход - вердикт VISION_DOWN, алерт не уходит; админам в личку одно
# сообщение на эпизод (общий на все каналы) и одно - когда vision снова ответила;
# нераспознанный ответ - тоже сбой; --status показывает эпизод.
# Сеть и Telegram не трогаются: curl - подмена, которая только записывает
# аргументы; OpenAI не вызывается (vision_ask_once подменена).
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, PR, FIXTURES, W
IMG="$FIXTURES/cs2_paragon_ru2__low_fps_20261102_144720.jpg"
mkdir -p "$W/shim"
cat > "$W/shim/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$W/curl.log"
exit 0
EOF
printf '#!/bin/sh\necho "REAL streamlink CALLED" >> "%s/forbidden"\nexit 99\n' "$W" > "$W/shim/streamlink"
chmod +x "$W/shim/curl" "$W/shim/streamlink"
# Ненастоящие токен и id: подмена curl никуда их не отправляет.
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="TESTTOKEN" TG_CHAT_ID="999" TG_ADMIN_IDS="111, 222"
unset GLITCH_SHARED_DIR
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
# Ответы vision по очереди из $STUB_OUT/q, «-» - сбой (ошибка OpenAI); каждый заход - строка в calls.
vision_ask_once() {
  local a; a=$(head -n1 "$STUB_OUT/q" 2>/dev/null); sed -i 1d "$STUB_OUT/q" 2>/dev/null
  echo x >> "$STUB_OUT/calls"
  if [[ -z "$a" || "$a" == "-" ]]; then vision_err "ошибка OpenAI (модель $OPENAI_VISION_MODEL): You exceeded your current quota"; return 0; fi
  echo "$a"
}
EOF
admin_msgs() { grep -c 'chat_id=111 ' "$W/curl.log" 2>/dev/null || echo 0; }
q() { printf '%s\n' "$@" > "$W/u/q"; : > "$W/u/calls"; }

echo "== два захода, эпизод, сообщения админам"
mkdir -p "$W/u/glitch_events"
( cd "$W/u" || exit 1; export STUB_OUT="$W/u"; source "$W/lib.sh" vdch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  q - -;            echo "a [$(vision_check_freeze "$IMG" 2>>"$W/u/err")] $(wc -l < "$W/u/calls")"
  cp "$VISION_DOWN_FILE" "$W/u/down.copy" 2>/dev/null
  q - -;            echo "b [$(vision_check_low_fps_once "$IMG" "$IMG" 2>>"$W/u/err")] $(wc -l < "$W/u/calls")"
  q - "CUT GAME";   echo "c [$(vision_check_corruption "$IMG" 2>>"$W/u/err")] $(wc -l < "$W/u/calls")"
  [[ -e "$VISION_DOWN_FILE" ]] && echo "d still-down" || echo "d closed"
  q "BANANA";       echo "e [$(vision_check_freeze "$IMG" 2>>"$W/u/err")] $(wc -l < "$W/u/calls")"
  q "NOT_LOST";     echo "f [$(vision_check_game_lost "$IMG" 2>>"$W/u/err")]"
  q "REAL_FREEZE NOGAME" -; echo "g [$(vision_check_freeze "$IMG" 2>>"$W/u/err")] $(wc -l < "$W/u/calls")"
) > "$W/u/out" 2>&1
check "оба захода не удались - VISION_DOWN, запросов 2" 'grep -qx "a \[VISION_DOWN\] 2" "$W/u/out"'
check "файл эпизода: время и причина (текст ошибки OpenAI)" 'grep -qE "^[0-9]+ ошибка OpenAI \(модель gpt-5.4-nano\): You exceeded your current quota$" "$W/u/down.copy"'
check "в журнале: «vision недоступна (…)» и «повторяю запрос»" 'grep -q "⚠️ vision недоступна (ошибка OpenAI" "$W/u/err" && grep -q "ответа нет - повторяю запрос" "$W/u/err"'
check "низкий FPS в том же эпизоде - тоже VISION_DOWN" 'grep -qx "b \[VISION_DOWN\] 2" "$W/u/out"'
check "первый заход не удался, второй ответил - обычный вердикт" 'grep -qx "c \[CUT\] 2" "$W/u/out"'
check "ответ по делу закрыл эпизод" 'grep -qx "d closed" "$W/u/out" && grep -q "vision снова отвечает (перерыв" "$W/u/err"'
check "нераспознанный ответ - VISION_DOWN, один запрос" 'grep -qx "e \[VISION_DOWN\] 1" "$W/u/out" && grep -q "нераспознанный ответ модели (freeze): BANANA" "$W/u/err"'
check "пропала картинка игры: ответ по делу" 'grep -qx "f \[NOT_LOST\]" "$W/u/out"'
check "фриз вне игры: второй вопрос (ролик?) не ответил - VISION_DOWN" 'grep -qx "g \[VISION_DOWN\] 3" "$W/u/out"'
check "админам: по сообщению на каждое начало и конец эпизода (5), в группе в те же моменты ничего" '[[ $(admin_msgs) == 5 ]] && [[ $(grep -c "chat_id=222 " "$W/curl.log") == 5 ]]'
check "в группу (chat_id=999) - ничего" '! grep -q "chat_id=999" "$W/curl.log"'
check "текст: причина и список приостановленных алертов" 'grep -q "Причина: ошибка OpenAI" "$W/curl.log" && grep -q "Пока она не ответит, не отправляются: «🥶 Фриз», «⬛ Пропала картинка игры», «🧩⚠️ Возможное рассыпание картинки», «🐌 Низкий FPS» и «🐌🧩 фриз+глитч»" "$W/curl.log"'
check "текст восстановления: «снова работает», перерыв" 'grep -q "✅ Проверка ИИ (vision) снова работает" "$W/curl.log" && grep -q "Перерыв: " "$W/curl.log"'

echo "== админов нет - только журнал"
mkdir -p "$W/na/glitch_events"; : > "$W/curl.log"
( cd "$W/na" || exit 1; export STUB_OUT="$W/na" TG_ADMIN_IDS=""; source "$W/lib.sh" vdch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
  printf '%s\n' - - > "$W/na/q"; vision_check_freeze "$IMG" ) > "$W/na/out" 2>&1
check "curl не вызывался, в журнале «админам не отправлено»" '[[ ! -s "$W/curl.log" ]] && grep -q "админам не отправлено (TG_ADMIN_IDS пуст или нет токена): ⚠️ Проверка ИИ (vision) недоступна" "$W/na/out"'

echo "== эпизод общий на все каналы"
mkdir -p "$W/sh/a/glitch_events" "$W/sh/b/glitch_events" "$W/sh/sup"; : > "$W/curl.log"
for c in a b; do
  ( cd "$W/sh/$c" || exit 1; export STUB_OUT="$W/sh/$c" GLITCH_SHARED_DIR="$W/sh/sup"; source "$W/lib.sh" "sh$c" 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    printf '%s\n' - - > "$W/sh/$c/q"; vision_check_freeze "$IMG" ) > "$W/sh/$c/out" 2>&1
done
check "второй канал сообщения не шлёт" '[[ $(admin_msgs) == 1 ]] && [[ -s "$W/sh/sup/vision_down" ]]'
check "в сообщении - канал, где заметили" 'grep -q "Заметил канал: sha" "$W/curl.log"'

echo "== событие целиком: алерта нет, событие сохранено"
ev() {   # <папка> <тип> <ответы через пробел>
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; printf '%s\n' $3 > "$D/q"
  ( cd "$D" || exit 1; export STUB_OUT="$D" IMG; source "$W/lib.sh" evch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    low_fps_dynamics() { :; }
    [[ "$2" == low_fps ]] && write_low_fps_onset
    handle_event "$2" "проверка"; sleep 4 ) > "$D/journal" 2>&1
}
: > "$W/curl.log"
ev lf low_fps "- -"
check "низкий FPS: в группу ничего" '[[ ! -s "$W/lf/tg" ]]'
check "вердикт VISION_DOWN, кадры на месте" '[[ "$(cat "$W"/lf/glitch_events/low_fps_*/vision_verdict.txt)" == "vision_verdict: VISION_DOWN" ]] && ls "$W"/lf/glitch_events/low_fps_*/screenshot.jpg >/dev/null 2>&1'
check "журнал: «vision недоступна - без её проверки алерт не отправляется, алерт не отправлен»" 'grep -q "vision недоступна - без её проверки алерт не отправляется, алерт не отправлен" "$W/lf/journal"'
check "учёт: rejected VISION_DOWN" 'grep -q ",evch,low_fps,rejected,VISION_DOWN," "$W/lf/glitch_events/history.csv"'
ev cv corruption_visual "- -"
check "рассыпание: в группу ничего, вердикт VISION_DOWN" '[[ ! -s "$W/cv/tg" && "$(cat "$W"/cv/glitch_events/corruption_visual_*/vision_verdict.txt)" == "vision_verdict: VISION_DOWN" ]]'
ev ok low_fps "REAL_FREEZE YES REAL_FREEZE"
check "vision отвечает - алерт уходит как раньше" 'grep -q "^TEXT 🐌 Низкий FPS" "$W/ok/tg"'

echo "== --status"
mkdir -p "$W/st/detectors/.supervisor"; echo "stch 720p60" > "$W/st/channels.txt"
echo "$(( $(date +%s) - 600 )) ошибка OpenAI (модель gpt-5.4-nano): You exceeded your current quota" > "$W/st/detectors/.supervisor/vision_down"
bash "$SRC" --status "$W/st/channels.txt" > "$W/st/out1" 2>&1
rm "$W/st/detectors/.supervisor/vision_down"
bash "$SRC" --status "$W/st/channels.txt" > "$W/st/out2" 2>&1
check "эпизод идёт - «недоступна с …» и причина" 'grep -q "^Проверка vision: ⚠️ недоступна с [0-9.]* [0-9:]* (ошибка OpenAI (модель gpt-5.4-nano): You exceeded your current quota)" "$W/st/out1"'
check "эпизода нет - «работает»" 'grep -qx "Проверка vision: работает" "$W/st/out2"'

check "настоящий streamlink не вызывался" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
