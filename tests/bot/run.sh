#!/usr/bin/env bash
# Offline test of the bot worker: no network, no real Telegram, no service.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
mkdir -p "$W/detectors/.supervisor" "$W/shim"

# Safety: any real curl call is recorded as a failure.
printf '#!/bin/sh\necho "REAL CURL CALLED $*" >> "%s/realcurl"\nexit 99\n' "$W" > "$W/shim/curl"
chmod +x "$W/shim/curl"
export PATH="$W/shim:$PATH"

# Script without its entry point, so it can be sourced.
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

cd "$W" || exit 1
cat > channels.txt <<'EOF'
# комментарий сверху
dota2_paragon_ru
other_chan 720p # хвостовой комментарий
EOF
chmod 664 channels.txt

# HUP catcher standing in for the dispatcher.
bash -c 'trap "echo HUP >> '"$W"'/hups" HUP; while :; do sleep 0.2; done' &
HUPPID=$!
sleep 0.3

export TG_BOT_TOKEN="TEST_TOKEN" TG_CHAT_ID="-1" TG_ADMIN_IDS=" 100200300 , 111"
# shellcheck disable=SC1091
source "$W/lib.sh" --channels ./channels.txt
OUT_ROOT="$W/detectors/.supervisor"
SCRIPT_PATH="$SRC"
SUP_MAIN_PID=$HUPPID
BOT_OFFSET_FILE="$OUT_ROOT/bot_offset"
exec 9>"$OUT_ROOT/channels.lock"

# Fake curl: records sendMessage, serves getUpdates from files.
curl() {
  local url="" a text="" chat=""
  for a in "$@"; do
    case "$a" in https://*) url="$a" ;; text=*) text="${a#text=}" ;; chat_id=*) chat="${a#chat_id=}" ;; esac
  done
  case "$url" in
    */sendMessage) printf '%s\x1e%s\n' "$chat" "$text" >> "$W/sent"; echo '{"ok":true}' ;;
    */getUpdates)
      local n; n=$(( $(cat "$W/gu_n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$W/gu_n"
      if [[ -f "$W/gu_$n.json" ]]; then cat "$W/gu_$n.json"; else sleep 1; echo '{"ok":true,"result":[]}'; fi ;;
    *) echo "UNEXPECTED $url" >> "$W/realcurl"; return 99 ;;
  esac
}
last_reply() { sed "s/^[^$(printf '\x1e')]*$(printf '\x1e')//" "$W/sent" 2>/dev/null; }   # перед проверкой sent очищается: в нём один ответ
now=$(date +%s)
send() { : > "$W/sent"; bot_handle "$1" "$2" "$3" "${4:-$now}" "$5" > "$W/log" 2>&1; }

echo "== доступ"
send private 100200300 100200300 "" "/help"
check "админ в личке получает /help" '[[ "$(last_reply)" == *"/add <канал>"* ]]'
send private 222 222 "" "/list"
check "чужой id: без ответа" '[[ ! -s "$W/sent" ]]'
check "чужой id: в журнале отказ и id" 'grep -q "отказ: id 222" "$W/log"'
check "чужой id: текст не в журнале" '! grep -q "/list" "$W/log"'
send group -100 100200300 "" "/list"
check "админ в группе: без ответа и отказ" '[[ ! -s "$W/sent" ]] && grep -q "отказ: id 100200300" "$W/log"'
send group -100 333 "" "привет всем"
check "обычное сообщение в группе: журнал пуст" '[[ ! -s "$W/log" && ! -s "$W/sent" ]]'
send private 100200300 100200300 $((now-1000)) "/list"
check "старая команда не выполняется" '[[ ! -s "$W/sent" ]] && grep -q "старше" "$W/log"'
send private 111 111 "" "/list@my_bot"
check "второй админ из списка, /list@бот" '[[ "$(last_reply)" == *"dota2_paragon_ru (720p60,720p,best)"* && "$(last_reply)" == *"other_chan (720p)"* ]]'

echo "== /add"
before=$(cat channels.txt)
send private 100200300 100200300 "" "/add Bad-Name"
check "кривое имя отклонено" '[[ "$(last_reply)" == *"Не похоже"* && "$(cat channels.txt)" == "$before" ]]'
send private 100200300 100200300 "" "/add ab"
check "2 символа отклонено" '[[ "$(last_reply)" == *"Не похоже"* ]]'
send private 100200300 100200300 "" "/add newchan 4k"
check "качество не из списка" '[[ "$(last_reply)" == *"Неизвестное качество"* && "$(cat channels.txt)" == "$before" ]]'
send private 100200300 100200300 "" "/add newchan 720p60,,best"
check "пустой элемент качества" '[[ "$(last_reply)" == *"Неизвестное качество"* ]]'
send private 100200300 100200300 "" "/add DOTA2_paragon_ru"
check "дубликат (регистр не важен)" '[[ "$(last_reply)" == *"уже в списке"* && "$(cat channels.txt)" == "$before" ]]'
send private 100200300 100200300 "" "/add"
check "без аргумента - формат" '[[ "$(last_reply)" == *"Формат"* ]]'
: > "$W/hups"
send private 100200300 100200300 "" "/add NewChan 720p60,720p,best"
sleep 0.5
check "добавлен с качеством" 'tail -n1 channels.txt | grep -qx "newchan 720p60,720p,best"'
check "комментарии сохранены" 'grep -q "^# комментарий сверху" channels.txt && grep -q "хвостовой комментарий" channels.txt'
check "права 664 сохранены" '[[ "$(stat -c %a channels.txt)" == 664 ]]'
check "HUP диспетчеру" 'grep -q HUP "$W/hups"'
check "временных файлов не осталось" '! ls -A | grep -q "^\.channels\."'
send private 100200300 100200300 "" "/add third"
check "добавлен без качества" 'tail -n1 channels.txt | grep -qx third && [[ "$(last_reply)" == *"по умолчанию"* ]]'

echo "== лимит"
MAX_CHANNELS=4
send private 100200300 100200300 "" "/add fifth_one"
check "лимит MAX_CHANNELS" '[[ "$(last_reply)" == *"максимум"* ]] && ! grep -q fifth_one channels.txt'
MAX_CHANNELS=10

echo "== /del"
: > "$W/hups"
send private 100200300 100200300 "" "/del OTHER_CHAN"
sleep 0.5
check "убран канал с хвостовым комментарием" '! grep -q other_chan channels.txt && [[ "$(last_reply)" == *"Убран other_chan"* ]]'
check "остальное на месте" 'grep -q "^# комментарий сверху" channels.txt && grep -qx dota2_paragon_ru channels.txt && grep -qx third channels.txt'
check "HUP после /del" 'grep -q HUP "$W/hups"'
send private 100200300 100200300 "" "/del nosuch"
check "нет такого канала" '[[ "$(last_reply)" == *"нет в списке"* ]]'

echo "== /status"
send private 100200300 100200300 "" "/status"
check "/status отвечает выводом --status" '[[ "$(last_reply)" == *"Список:"* ]]'

echo "== обрезка длинного ответа"
: > "$W/sent"; bot_reply 1 "$(for i in $(seq 1 400); do echo "строка номер $i с текстом"; done)"
check "длинный ответ обрезан до лимита" '[[ "$(last_reply)" == *"обрезано"* ]] && (( $(last_reply | wc -c) < 4096 ))'

echo "== bot_start"
( TG_ADMIN_IDS=" , "; bot_start; echo "pid=[$BOT_PID] disabled=$BOT_DISABLED" ) > "$W/start" 2>&1
check "пустой TG_ADMIN_IDS: предупреждение, не запущен" 'grep -q "TG_ADMIN_IDS пуст" "$W/start" && grep -q "pid=\[\] disabled=1" "$W/start"'

echo "== bot_loop (первый запуск + разбор апдейтов)"
rm -f "$BOT_OFFSET_FILE" "$W/gu_n"; : > "$W/sent"
cat > "$W/gu_1.json" <<'EOF'
{"ok":true,"result":[{"update_id":100,"message":{"chat":{"type":"private","id":100200300},"from":{"id":100200300},"date":1,"text":"/add stale_cmd"}}]}
EOF
echo '{"ok":false,"error_code":502,"description":"Bad Gateway"}' > "$W/gu_2.json"
NOWJ=$(date +%s)
cat > "$W/gu_3.json" <<EOF
{"ok":true,"result":[
 {"update_id":101,"my_chat_member":{"chat":{"id":-5}}},
 {"update_id":102,"message":{"chat":{"type":"private","id":222},"from":{"id":222},"date":$NOWJ,"text":"/del dota2_paragon_ru"}},
 {"update_id":103,"message":{"chat":{"type":"private","id":100200300},"from":{"id":100200300},"date":$NOWJ,"text":"/add\tloop_chan"}},
 {"update_id":104,"message":{"chat":{"type":"private","id":100200300},"from":{"id":100200300},"date":$NOWJ}}
]}
EOF
BOT_RETRY_MIN=1
( bot_loop ) > "$W/looplog" 2>&1 &
LP=$!
sleep 5; kill "$LP" 2>/dev/null; wait "$LP" 2>/dev/null
check "старая очередь пропущена" '! grep -q stale_cmd channels.txt && grep -q "старые сообщения" "$W/looplog"'
check "ошибка API: пауза и повтор" 'grep -q "Bad Gateway" "$W/looplog"'
check "offset после последнего апдейта" '[[ "$(cat "$BOT_OFFSET_FILE")" == 105 ]]'
check "чужой /del отклонён" 'grep -qx dota2_paragon_ru channels.txt && grep -q "отказ: id 222" "$W/looplog"'
check "таб в тексте не ломает разбор" 'grep -qx loop_chan channels.txt'

kill "$HUPPID" 2>/dev/null
echo "== реальный curl"
check "настоящий curl ни разу не вызван" '[[ ! -s "$W/realcurl" ]]'
echo
echo "итого: ok=$PASS fail=$FAIL"
