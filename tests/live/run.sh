#!/usr/bin/env bash
# Tests for "who is live" via Twitch (Helix with keys, public site API without).
# No network: curl and streamlink are fakes.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, SERVE, MEDIA, MEDIA_DUR, FIXTURES, W
mkdir -p "$W/shim" "$W/api"
SECRET="s3cr3t_TEST_value"; CID="cid_TEST"; TOKEN_PREFIX="tok_TEST_"
PUBLIC_CID="kimne78kx3ncx6brgo4mv6wki5h1ko"

# Фальшивый Twitch. Режимы: api/mode (Helix: ok | 401once | 500), api/gql_mode (ok | 500).
# Кто в эфире - api/live_logins. Эфир у всех "начался" 40 с назад.
cat > "$W/shim/curl" <<'EOF'
#!/bin/bash
A="$FAKE_API"
printf '%s\n' "$*" >> "$A/argv"
url="" out="" fmt="" hdr="" data=""
while (( $# )); do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -H) if [[ "$2" == @* ]]; then hdr=$(cat "${2#@}"); else hdr="$2"; fi; shift ;;
    -d|--data-binary) if [[ "$2" == @- ]]; then data=$(cat); else data="$2"; fi; shift ;;
    --max-time|-X|--data-urlencode|-F) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
reply() { if [[ -n "$out" ]]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi; [[ -n "$fmt" ]] && printf '%s' "$1"; }
ca=$(date -u -d '-40 sec' +%Y-%m-%dT%H:%M:%SZ)
case "$url" in
  https://id.twitch.tv/oauth2/token)
    printf '%s\n' "$data" >> "$A/token_bodies"
    n=$(( $(cat "$A/token_n" 2>/dev/null || echo 0) + 1 )); echo $n > "$A/token_n"
    if [[ "$(cat "$A/mode" 2>/dev/null)" == 500 ]]; then echo '{"status":500,"message":"down"}'; exit 0; fi
    echo "{\"access_token\":\"tok_TEST_$n\",\"expires_in\":5000000,\"token_type\":\"bearer\"}" ;;
  https://api.twitch.tv/helix/streams*)
    printf '%s\n' "$hdr" >> "$A/headers"
    mode=$(cat "$A/mode" 2>/dev/null || echo ok)
    if [[ "$mode" == 500 ]]; then reply 500 '{"error":"x"}'
    elif [[ "$mode" == 401once && ! -e "$A/401done" ]]; then : > "$A/401done"; reply 401 '{"message":"Invalid OAuth token"}'
    else
      items=""
      while read -r l; do [[ -n "$l" ]] && items+="${items:+,}{\"user_login\":\"$l\",\"type\":\"live\",\"started_at\":\"$ca\"}"; done < "$A/live_logins"
      reply 200 "{\"data\":[$items]}"
    fi ;;
  https://gql.twitch.tv/gql)
    printf '%s\n' "$hdr" >> "$A/gql_headers"; printf '%s\n' "$data" >> "$A/gql_bodies"
    left=$(cat "$A/gql_fail_left" 2>/dev/null || echo 0)
    if (( left > 0 )); then echo $(( left - 1 )) > "$A/gql_fail_left"; echo "$(date +%s) fail" >> "$A/gql_log"; if [[ "$(cat "$A/gql_fail_kind" 2>/dev/null)" == timeout ]]; then exit 28; fi; reply 500 '{"errors":[{"message":"busy"}]}'; exit 0; fi
    echo "$(date +%s) ok" >> "$A/gql_log"
    if [[ "$(cat "$A/gql_mode" 2>/dev/null || echo ok)" == 500 ]]; then reply 500 '{"errors":[{"message":"service timeout"}]}'
    else
      reply 200 "$(jq -c --rawfile live "$A/live_logins" --arg ca "$ca" '{data:{users:[.variables.l[] as $l | if $l == "ghost_channel" then null else {login:$l, stream:(if ($live | split("\n") | index($l)) then {type:"live", createdAt:$ca} else null end)} end]}}' <<< "$data")"
    fi ;;
  *) echo "UNEXPECTED $url" >> "$A/unexpected"; exit 7 ;;
esac
EOF
# streamlink: записать канал и время, ссылку не дать (детектор не нужен).
cat > "$W/shim/streamlink" <<'EOF'
#!/bin/bash
for a in "$@"; do case "$a" in https://twitch.tv/*) ch="${a##*/}" ;; esac; done
echo "$(date +%s) $ch" >> "$FAKE_API/../sl_calls"
exit 1
EOF
chmod +x "$W/shim/curl" "$W/shim/streamlink"
export FAKE_API="$W/api" PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
sed -e 's/^LIVE_POLL_INTERVAL=15 /LIVE_POLL_INTERVAL=3 /' -e 's/^LIVE_FALLBACK_INTERVAL=30 /LIVE_FALLBACK_INTERVAL=8 /' "$SRC" > "$W/gd.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
calls() { awk -v c="$1" -v from="${2:-0}" -v to="${3:-9999999999}" '$2==c && $1>=from && $1<to' "$W/sl_calls" 2>/dev/null | wc -l; }
reset_api() { rm -f "$W/api/"*; : > "$W/sl_calls"; : > "$W/api/live_logins"; echo ok > "$W/api/mode"; echo ok > "$W/api/gql_mode"; }
# TERM раз в секунду, через 20 с - KILL: bash 5.2 теряет сигнал, пришедший, пока он
# разбирает $(...) (см. stop_proc в скрипте), и тест висел бесконечно.
stop_wait() {   # PID
  local i st
  for ((i = 0; i < 100; i++)); do
    (( i % 5 == 0 )) && kill -TERM "$1" 2>/dev/null
    st=$(ps -o stat= -p "$1" 2>/dev/null); [[ -n "$st" && "$st" != Z* ]] || break   # зомби - уже вышел
    sleep 0.2
  done
  kill -KILL "$1" 2>/dev/null; wait "$1" 2>/dev/null
}
run_sup() {   # папка, секунды, [переменные окружения...]
  local d="$1" sec="$2"; shift 2
  # Без setsid: тогда $! - сам диспетчер, и TERM гасит его вместе с каналами.
  ( cd "$d" && exec env "$@" bash "$W/gd.sh" --channels ./channels.txt > journal 2>&1 ) &
  local sp=$!
  sleep "$sec"; stop_wait "$sp"; sleep 1
}
status_of() { ( cd "$1" && bash "$W/gd.sh" --status "$1/channels.txt" 2>&1 ); }

echo "== без ключей: публичный API сайта"
D="$W/gql"; mkdir -p "$D"; printf 'chan_live\nchan_off\n' > "$D/channels.txt"
reset_api; echo chan_live > "$W/api/live_logins"
T0=$(date +%s)
( sleep 18; echo chan_off >> "$W/api/live_logins" ) &
run_sup "$D" 30 TWITCH_CLIENT_ID="" TWITCH_CLIENT_SECRET=""
TF=$(( T0 + 18 ))
off_before=$(calls chan_off 0 "$TF"); live_cnt=$(calls chan_live 0 "$TF")
check "офлайн-канал за 18 с: streamlink $off_before раз (только до первой отметки, ≤2)" '(( off_before <= 2 ))'
check "онлайн-канал: streamlink дёргается ($live_cnt раз)" '(( live_cnt >= 3 ))'
first_after=$(awk -v t="$TF" '$2=="chan_off" && $1>=t {print $1; exit}' "$W/sl_calls")
check "эфир начался - streamlink через $(( ${first_after:-9999} - TF )) с (≤ опрос 3 с + 2 с)" '[[ -n "$first_after" ]] && (( first_after - TF <= 7 ))'
check "запрос с публичным Client-ID сайта" 'grep -qx "Client-ID: $PUBLIC_CID" "$W/api/gql_headers"'
check "логины - в переменных запроса, а не вставкой в текст" 'jq -e ".variables.l == [\"chan_live\",\"chan_off\"] and (.query | contains(\"chan_\") | not)" <<< "$(head -1 "$W/api/gql_bodies")" > /dev/null'
check "к Helix и id.twitch.tv без ключей не ходим" '! grep -qE "api.twitch.tv/helix|id.twitch.tv" "$W/api/argv"'
check "журнал: «публичный API сайта (без ключей) работает»" 'grep -q "\[live\] Twitch: публичный API сайта (без ключей) работает" "$D/journal"'
check "журнал: время начала и задержка Twitch («узнали через 40с»)" 'grep -qE "\[live\] chan_off: в эфире \(Twitch\), эфир идёт с [0-9]{2}:[0-9]{2}:[0-9]{2} - узнали через 4[0-9]с" "$D/journal"'
check "уже шедший при старте эфир - без «узнали через»" 'grep -qE "\[live\] chan_live: в эфире \(Twitch\), эфир идёт с [0-9:]{8}$" "$D/journal"'
check "--status: «работает (публичный API сайта, без ключей…»" 'grep -q "^Twitch API: работает (публичный API сайта, без ключей; проверено" <<< "$(status_of "$D")"'

echo "== публичный API: несуществующий канал и сбой"
D="$W/gqlerr"; mkdir -p "$D"; printf 'ghost_channel\nchan_z\n' > "$D/channels.txt"
reset_api
( sleep 7; echo 500 > "$W/api/gql_mode" ) &
run_sup "$D" 26 TWITCH_CLIENT_ID="" TWITCH_CLIENT_SECRET=""
check "несуществующий канал - офлайн, без ошибки API до сбоя" 'grep -q "\[live\] ghost_channel: офлайн" "$D/journal"'
check "сбой: в журнале причина («публичный API: HTTP 500 - service timeout»)" 'grep -qE "Twitch не отвечает уже [0-9]+с \(публичный API: HTTP 500 - service timeout\)" "$D/journal"'
check "сбой: после 3 неудачных опросов отметка UNKNOWN и запасной опрос streamlink" 'grep -q "^UNKNOWN " "$D/detectors/chan_z/.live_hint" && (( $(awk -v t=$(( $(date +%s) - 20 )) "\$2==\"chan_z\" && \$1>=t" "$W/sl_calls" | wc -l) >= 2 ))'
check "--status: ошибка с причиной" 'grep -q "^Twitch API: ⚠️ ошибка публичный API: HTTP 500" <<< "$(status_of "$D")"'

echo "== короткий сбой, повтор, длинный сбой с таймаутом и восстановление (публичный API)"
D="$W/flap"; mkdir -p "$D"; printf 'chan_live\nchan_off\n' > "$D/channels.txt"
reset_api; echo chan_live > "$W/api/live_logins"; T0=$(date +%s)
# t=6: одна неудача - повтор в том же опросе спасает; t=12: 2 неудачи - короткий сбой (1 опрос);
# t=20: таймауты на 8 запросов подряд (4 опроса) - длинный сбой; потом восстановление
( sleep 6; echo 1 > "$W/api/gql_fail_left"; sleep 6; echo 2 > "$W/api/gql_fail_left"; sleep 8; echo timeout > "$W/api/gql_fail_kind"; echo 8 > "$W/api/gql_fail_left" ) &
run_sup "$D" 48 TWITCH_CLIENT_ID="" TWITCH_CLIENT_SECRET=""
check "короткие сбои в журнал не попали (одно сообщение о сбое - про длинный)" '(( $(grep -c "Twitch не отвечает" "$D/journal") == 1 ))'
check "длинный сбой: причина по коду curl («нет ответа за 10с»)" 'grep -qE "Twitch не отвечает уже [0-9]+с \(публичный API: нет ответа за 10с\)" "$D/journal"'
check "восстановление: «Twitch снова отвечает, сбой длился …»" 'grep -qE "Twitch снова отвечает, сбой длился [0-9]+с" "$D/journal"'
check "состояния каналов не забыты: «в эфире» по каналу - один раз" '(( $(grep -c "\[live\] chan_live: в эфире" "$D/journal") == 1 ))'
check "короткие сбои не включили запасной опрос: офлайн-канал до длинного сбоя дёргал streamlink ≤2 раз" '(( $(calls chan_off 0 $(( T0 + 19 ))) <= 2 ))'
check "длинный сбой включил запасной опрос (streamlink по офлайн-каналу во время сбоя)" '(( $(calls chan_off $(( T0 + 25 )) $(( T0 + 48 ))) >= 1 ))'
st=$(status_of "$D")
check "--status: «кратких сбоев за сутки: N»" 'grep -qE "^Twitch API: работает \(публичный API сайта, без ключей; проверено [0-9:]+\), кратких сбоев за сутки: [1-9]" <<< "$st"'

echo "== с ключами: Helix"
D="$W/helix"; mkdir -p "$D"; printf 'chan_live\nchan_off\n' > "$D/channels.txt"
reset_api; echo chan_live > "$W/api/live_logins"
run_sup "$D" 12 TWITCH_CLIENT_ID="$CID" TWITCH_CLIENT_SECRET="$SECRET"
check "офлайн-канал streamlink не дёргает (≤2 до первой отметки)" '(( $(calls chan_off) <= 2 ))'
check "токен получен один раз и переиспользуется" '[[ "$(cat "$W/api/token_n")" == 1 ]]'
check "заголовки Client-Id и Bearer" 'grep -q "^Client-Id: $CID$" "$W/api/headers" && grep -q "^Authorization: Bearer ${TOKEN_PREFIX}1$" "$W/api/headers"'
check "секрет передан в теле запроса токена" 'grep -q "client_secret=$SECRET&" "$W/api/token_bodies"'
check "секрет и токен НЕ в аргументах curl (видны в ps)" '! grep -qE "$SECRET|$TOKEN_PREFIX" "$W/api/argv"'
check "секрет и токен НЕ в журнале и файле состояния" '! grep -qE "$SECRET|$TOKEN_PREFIX" "$D/journal" "$D/detectors/.supervisor/live_api"'
check "с ключами публичный API не используется" '[[ ! -s "$W/api/gql_headers" ]]'
check "журнал: Helix работает" 'grep -q "\[live\] Twitch API (Helix, ключи приложения) работает" "$D/journal"'
check "--status: «работает (Helix, ключи приложения…»" 'grep -q "^Twitch API: работает (Helix, ключи приложения; проверено" <<< "$(status_of "$D")"'
check "ожидание пишется в журнал один раз" '(( $(grep -c "chan_off\] \[buffer\] канал офлайн по данным Twitch API" "$D/journal") == 1 ))'
check "offline_monitor знает, что канал офлайн (DOWN)" 'grep -q "chan_off\].*офлайн при старте монитора" "$D/journal"'

echo "== Helix: 401 и сбой"
D="$W/t401"; mkdir -p "$D"; printf 'chan_off\n' > "$D/channels.txt"
reset_api; echo 401once > "$W/api/mode"
run_sup "$D" 8 TWITCH_CLIENT_ID="$CID" TWITCH_CLIENT_SECRET="$SECRET"
check "после 401 взят новый токен (всего 2), отметка OFFLINE, без «не отвечает»" '[[ "$(cat "$W/api/token_n")" == 2 ]] && grep -q "^OFFLINE " "$D/detectors/chan_off/.live_hint" && ! grep -q "Twitch не отвечает" "$D/journal"'
D="$W/hdown"; mkdir -p "$D"; printf 'chan_x\n' > "$D/channels.txt"
reset_api; echo 500 > "$W/api/mode"
run_sup "$D" 26 TWITCH_CLIENT_ID="$CID" TWITCH_CLIENT_SECRET="$SECRET"
n=$(calls chan_x)
check "Helix упал: причина в журнале, один раз" '(( $(grep -c "Twitch не отвечает" "$D/journal") == 1 )) && grep -qE "Twitch не отвечает уже [0-9]+с \(токен не получен \(down\)\)" "$D/journal"'
check "Helix упал: запасной опрос ($n запусков за 26 с на 2 цикла, было бы ~10)" '(( n >= 3 && n <= 8 ))'
check "Helix упал: на публичный API не переключаемся молча" '[[ ! -s "$W/api/gql_headers" ]]'

echo "== без ключей и LIVE_GQL_ENABLE=false"
sed 's/^LIVE_GQL_ENABLE=true /LIVE_GQL_ENABLE=false /' "$W/gd.sh" > "$W/gd_off.sh"
D="$W/off"; mkdir -p "$D"; printf 'chan_y\n' > "$D/channels.txt"; reset_api
( cd "$D" && exec env TWITCH_CLIENT_ID="" TWITCH_CLIENT_SECRET="" bash "$W/gd_off.sh" --channels ./channels.txt > journal 2>&1 ) & OP=$!; sleep 7; stop_wait "$OP"
check "журнал: «нет ключей Twitch и LIVE_GQL_ENABLE=false»" 'grep -q "нет ключей Twitch и LIVE_GQL_ENABLE=false - офлайн-каналы опрашиваются через streamlink раз в 8с" "$D/journal"'
check "никуда не ходим" '[[ ! -s "$W/api/argv" ]]'
check "--status: «Twitch API: выключен»" 'grep -q "^Twitch API: выключен" <<< "$( cd "$D" && bash "$W/gd_off.sh" --status "$D/channels.txt" 2>&1 )"'

echo "== канал без диспетчера и устаревшая отметка"
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$W/gd.sh" > "$W/lib.sh"
L="$W/single"; mkdir -p "$L"; cd "$L" || exit 1
r=$( source "$W/lib.sh" one 720p60 >/dev/null 2>&1; echo "$(live_hint) $(live_retry_pause)"
     echo "OFFLINE $(( $(date +%s) - 100 ))" > .live_hint; echo "$(live_hint) $(live_retry_pause)"
     echo "LIVE $(date +%s)" > .live_hint; echo "$(live_hint) $(live_retry_pause)"
     echo "мусор" > .live_hint; echo "$(live_hint)" )
check "без отметки - как раньше, 5 с" '[[ "$(sed -n 1p <<< "$r")" == "NONE 5" ]]'
check "устаревшая отметка - UNKNOWN и запасной интервал" '[[ "$(sed -n 2p <<< "$r")" == "UNKNOWN 8" ]]'
check "свежая LIVE - 5 с" '[[ "$(sed -n 3p <<< "$r")" == "LIVE 5" ]]'
check "мусор в файле - UNKNOWN" '[[ "$(sed -n 4p <<< "$r")" == "UNKNOWN" ]]'

echo "== запреты"
check "curl ходил только на адреса Twitch из списка" '[[ ! -e "$W/api/unexpected" ]]'
check "временные файлы ответов убраны" '[[ -z "$(find "$W" -name ".live_resp.*")" ]]'
check "процессов тестов не осталось" '! pgrep -f "$W/gd" > /dev/null'
echo
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
