#!/usr/bin/env bash
# Проверка ключа OpenAI при старте диспетчера (решение 15.11, openai_startup_check):
# по короткому вопросу каждой модели vision; все ответили - ключ рабочий, открытый эпизод
# «vision недоступна» закрывается (админам «снова работает»); не ответила - эпизод
# открывается или в нём обновляется причина; 401 - остальные модели не спрашиваются;
# ключ - не в аргументах curl, куски ключа в ошибке OpenAI замаскированы. Плюс
# --vision-test: LOCAL_NO_GAME / LOCAL_NO_BRAK считаются отказом.
# Сеть и Telegram не трогаются: curl - подмена (ответ OpenAI - из файлов набора),
# ключ в копии скрипта заменён ненастоящим.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, W
mkdir -p "$W/shim"
cat > "$W/shim/curl" <<SHIM
#!/bin/bash
W="$W"
SHIM
cat >> "$W/shim/curl" <<'SHIM'
printf '%s\n' "$*" >> "$W/curl.log"
case "$*" in
  *api.openai.com*) ;;
  *api.telegram.org*) printf '%s\n' "$*" >> "$W/tg.log"; exit 0 ;;
  *) exit 0 ;;
esac
out="" hdr=""
while (( $# )); do
  case "$1" in -o) out="$2"; shift ;; -H) [[ "$2" == @* ]] && hdr="${2#@}"; shift ;; esac
  shift
done
if [[ -n "$hdr" ]] && grep -q '^Authorization: Bearer TESTKEY-not-real$' "$hdr"; then echo ok >> "$W/auth.log"; else echo bad >> "$W/auth.log"; fi
jq -r .model >> "$W/models.log"
code=$(head -n1 "$W/codes" 2>/dev/null); sed -i 1d "$W/codes" 2>/dev/null
[[ -n "$out" && -f "$W/body" ]] && cat "$W/body" > "$out"
printf '%s' "${code:-000}"
SHIM
chmod +x "$W/shim/curl"
printf '#!/bin/sh\necho "REAL streamlink CALLED" >> "%s/forbidden"\nexit 99\n' "$W" > "$W/shim/streamlink"; chmod +x "$W/shim/streamlink"
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="TESTTOKEN" TG_CHAT_ID="999" TG_ADMIN_IDS="111"
unset GLITCH_SHARED_DIR GLITCH_CORRUPTION_MODEL GLITCH_LOW_FPS_CONFIRM_MODEL
# Копия скрипта с ненастоящим ключом (настоящий не должен попасть ни в подмену, ни в файлы набора).
sed -E 's/^OPENAI_API_KEY=.*/OPENAI_API_KEY="TESTKEY-not-real"/' "$SRC" > "$W/glitch.sh"
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$W/glitch.sh" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# <папка> <коды ответов через пробел> [тело ответа] [содержимое файла эпизода]
run_case() {
  local D="$W/$1"; mkdir -p "$D"
  rm -f "$W/codes" "$W/body" "$W/models.log" "$W/tg.log" "$W/auth.log"
  printf '%s\n' $2 > "$W/codes"
  [[ -n "${3:-}" ]] && printf '%s' "$3" > "$W/body"
  [[ -n "${4:-}" ]] && printf '%s\n' "$4" > "$D/vision_down"
  ( cd "$D" || exit 1; source "$W/lib.sh" ochk 720p60 >/dev/null 2>&1
    VISION_DOWN_FILE="$D/vision_down"; openai_startup_check; echo "rc=$?" ) > "$D/journal" 2>&1
  cp "$W/models.log" "$D/models" 2>/dev/null; cp "$W/tg.log" "$D/tg" 2>/dev/null; cp "$W/auth.log" "$D/auth" 2>/dev/null
}

echo "== все модели ответили"
run_case good "200 200" '{"choices":[{"message":{"content":"OK"}}]}' "1700000000 ошибка OpenAI: quota"
check "спрошены обе модели по умолчанию, gpt-5.4 один раз (каскад FPS и рассыпание - одна модель)" '[[ "$(tr "\n" " " < "$W/good/models")" == "gpt-5.4-nano gpt-5.4 " ]]'
check "ключ - заголовком из файла, не в аргументах curl" '[[ "$(sort -u "$W/good/auth")" == ok ]] && ! grep -q "Bearer" "$W/curl.log"'
check "журнал: ключ рабочий, rc=0" 'grep -q "Ключ OpenAI: рабочий (при старте ответили модели: gpt-5.4-nano gpt-5.4)" "$W/good/journal" && grep -q "^rc=0" "$W/good/journal"'
check "открытый эпизод закрыт, админам «снова работает»" '[[ ! -e "$W/good/vision_down" ]] && grep -q "снова работает" "$W/good/tg"'
run_case clean "200 200" '{}'
check "эпизода не было - админам ничего" '[[ ! -s "$W/clean/tg" && ! -e "$W/clean/vision_down" ]]'

echo "== неверный ключ"
run_case k401 "401 401" '{"error":{"message":"Incorrect API key provided: sk-proj-abcd****wxyz. You can find your API key at https://platform.openai.com/account/api-keys."}}'
check "401 - остальные модели не спрашиваются" '[[ $(wc -l < "$W/k401/models") == 1 ]]'
check "эпизод открыт с причиной, rc=1" 'grep -q "^[0-9]* при старте: модель gpt-5.4-nano: HTTP 401 - Incorrect API key provided: sk-…" "$W/k401/vision_down" && grep -q "^rc=1" "$W/k401/journal"'
check "кусок ключа из ошибки замаскирован - ни в журнале, ни у админов, ни в файле" '! grep -q "abcd" "$W/k401/journal" "$W/k401/vision_down" "$W/k401/tg"'
check "админам «недоступна» с причиной" 'grep -q "Проверка ИИ (vision) недоступна" "$W/k401/tg" && grep -q "HTTP 401" "$W/k401/tg"'

echo "== эпизод уже идёт"
run_case upd "200 429" '{"error":{"message":"You exceeded your current quota"}}' "1700000000 старая причина"
check "вторая модель не ответила - причина обновлена, начало эпизода прежнее" '[[ "$(cat "$W/upd/vision_down")" == "1700000000 при старте: модель gpt-5.4: HTTP 429 - You exceeded your current quota" ]]'
check "повторного сообщения админам нет" '[[ ! -s "$W/upd/tg" ]]'

echo "== нет сети"
run_case net "000"
check "«нет ответа от OpenAI», дальше не спрашиваем" 'grep -q "при старте: нет ответа от OpenAI (сеть или таймаут)" "$W/net/vision_down" && [[ $(wc -l < "$W/net/models") == 1 ]]'

echo "== диспетчер при старте"
S="$W/sup"; mkdir -p "$S/detectors/.supervisor"; cp "$W/glitch.sh" "$S/"; cp -r "$PR" "$S/prompts"; : > "$S/channels.txt"
echo "1700000000 старая причина" > "$S/detectors/.supervisor/vision_down"
printf '200\n200\n' > "$W/codes"; echo '{}' > "$W/body"; rm -f "$W/tg.log"
( cd "$S" && GLITCH_OPENAI_STARTUP_CHECK=true timeout 6 bash glitch.sh --channels "$S/channels.txt" > "$S/journal" 2>&1 )
check "диспетчер проверил ключ и закрыл общий эпизод в detectors/.supervisor" 'grep -q "Ключ OpenAI: рабочий" "$S/journal" && [[ ! -e "$S/detectors/.supervisor/vision_down" ]]'
S2="$W/sup2"; mkdir -p "$S2"; cp "$W/glitch.sh" "$S2/"; cp -r "$PR" "$S2/prompts"; : > "$S2/channels.txt"
( cd "$S2" && timeout 4 bash glitch.sh --channels "$S2/channels.txt" > "$S2/journal" 2>&1 )
check "GLITCH_OPENAI_STARTUP_CHECK=false - не проверяет, строка в журнале" 'grep -q "Ключ OpenAI: при старте не проверяется (GLITCH_OPENAI_STARTUP_CHECK=false)" "$S2/journal"'

echo "== --vision-test: локальные вердикты"
check "LOCAL_NO_GAME и LOCAL_NO_BRAK - отказ, как NO_GAME и CUT" \
  '( source "$W/lib.sh" x 720p60 >/dev/null 2>&1; [[ "$(vt_reject low_fps LOCAL_NO_GAME)$(vt_reject corruption_visual LOCAL_NO_BRAK)$(vt_reject low_fps REAL_FREEZE)" == 110 ]] )'

echo "== секреты и закрытые ссылки - не в репозитории (2.0.0, выкладка на git)"
R="$(cd "$T/../.." && pwd)"
check "ключ OpenAI берётся из окружения, а не вписан в скрипт" \
  'grep -qx "OPENAI_API_KEY=\"\\\${OPENAI_API_KEY:-}\"" "$SRC" && ! grep -qE "sk-[A-Za-z0-9_-]{20,}" "$SRC"'
check "env.example перечисляет все секреты, без значений" \
  'for v in TG_BOT_TOKEN TG_CHAT_ID TG_ADMIN_IDS OPENAI_API_KEY TWITCH_CLIENT_ID TWITCH_CLIENT_SECRET; do grep -qE "^#? ?$v=\"\"$" "$R/env.example" || exit 1; done'
check "в файлах репо нет ключей и ссылок на артефакты claude.ai" \
  '! git -C "$R" grep -qIE "sk-[A-Za-z0-9_-]{20,}|claude\.ai/artifact/|[0-9]{8,10}:[A-Za-z0-9_-]{35}" -- . ":!tests/openai_check/run.sh"'
check "local/ (закрытые ссылки) - в .gitignore" 'git -C "$R" check-ignore -q local/links.json'
# Слова, которых в публичном репо быть не должно (имена, каналы, сервер) - список у каждой
# установки свой и сам в git не лежит: local/private-words.txt, по слову на строку.
PW="$R/local/private-words.txt"; [[ -f "$PW" ]] || PW=/opt/glitch-detector/local/private-words.txt
if [[ -f "$PW" ]]; then
  check "в файлах и именах файлов репо нет слов из local/private-words.txt" \
    '! git -C "$R" grep -qiIF -f "$PW" && ! git -C "$R" ls-files | grep -qiF -f "$PW"'
fi

check "настоящий streamlink не вызывался" '[[ ! -e "$W/forbidden" ]]'
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
