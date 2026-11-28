#!/usr/bin/env bash
# Алерты по выбранным каналам (ALERT_CHANNELS): с 1.26.0 по умолчанию пусто - шлют все; если
# список задан, остальные каналы молчат в Telegram, диспетчер (CHANNEL пуст) - нет. curl подменён и пишет вызовы в файл.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, W
mkdir -p "$W/shim"
printf '#!/bin/sh\necho "$*" >> "%s/curl_calls"\necho "{\\"ok\\":true}"\n' "$W" > "$W/shim/curl"; chmod +x "$W/shim/curl"
export PATH="$W/shim:$PATH"
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
sendfrom() {   # <канал> [ALERT_CHANNELS]: сколько вызовов curl дал notify_tg_text
  : > "$W/curl_calls"
  ( export TG_BOT_TOKEN=t TG_CHAT_ID=-1; [[ $# -ge 2 ]] && export GLITCH_ALERT_CHANNELS="$2"
    source "$W/lib.sh" "${1:-x}" 720p60 >/dev/null 2>&1; OUT_ROOT="$W"; [[ -z "$1" ]] && CHANNEL=""
    notify_tg_text "тест" )
  wc -l < "$W/curl_calls"
}
check "по умолчанию (1.26.0) шлют все: esl_dota2, eslcs, cs2_paragon_ru" '[[ $(sendfrom esl_dota2) == 1 && $(sendfrom eslcs) == 1 && $(sendfrom cs2_paragon_ru) == 1 ]]'
check "список задан: cs2_paragon_ru шлёт" '[[ $(sendfrom cs2_paragon_ru "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 1 ]]'
check "список задан: cs2_paragon_ru2 и ru3 шлют" '[[ $(sendfrom cs2_paragon_ru2 "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 1 && $(sendfrom cs2_paragon_ru3 "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 1 ]]'
check "регистр не важен" '[[ $(sendfrom CS2_Paragon_RU "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 1 ]]'
check "список задан: esl_dota2 молчит" '[[ $(sendfrom esl_dota2 "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 0 ]]'
check "список задан: eslcs молчит (не путается с cs2_...)" '[[ $(sendfrom eslcs "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 0 ]]'
check "список задан: диспетчер (канала нет) шлёт" '[[ $(sendfrom "" "cs2_paragon_ru cs2_paragon_ru2 cs2_paragon_ru3") == 1 ]]'
check "GLITCH_ALERT_CHANNELS= (пусто) - шлют все" '[[ $(sendfrom esl_dota2 "") == 1 ]]'
check "GLITCH_ALERT_CHANNELS=\"a, esl_dota2\" - запятые" '[[ $(sendfrom esl_dota2 "a, esl_dota2") == 1 ]]'
echo "итого: ok=$PASS fail=$FAIL"
(( FAIL == 0 ))
