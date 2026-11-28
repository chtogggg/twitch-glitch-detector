#!/usr/bin/env bash
# Стенд с метриками: эталонные потоки (corpus.py) идут «живым эфиром» через
# настоящий скрипт канала, алерты сверяются с разметкой (score.py): Precision,
# Recall, время обнаружения.
#
#   bash tests/bench/run.sh [--vision script|off|real] [--jobs N] [--save-baseline] [эталон ...]
#
#   --vision script  (по умолчанию) vision отвечает по разметке эталона - как
#                    ответила бы модель, видя, что на кадре (shims/curl);
#            off     vision «недоступна» - алерты, которым нужна проверка, не
#                    уходят (VISION_DOWN, с 12.11; раньше - fail-open);
#            real    настоящие запросы в OpenAI (платно) - только с BENCH_REAL=1.
#   --jobs N         эталонов одновременно (по умолчанию 2; каждый - детектор 720p60)
#   --save-baseline  записать итог в tests/bench/baseline.json (полный прогон, vision script)
#
# Ничего не уходит наружу: curl и streamlink подменены (shims/), Telegram -
# журнал tg.jsonl. Сервис не трогается. Под nice - боевой детектор важнее; если
# детектор стенда не успевал за эфиром, это видно в отчёте («отставал»). Если
# видео или звук в ffmpeg детектора встали (10 с нет их строк при идущем эфире) -
# в отчёте «ЗАВИСАНИЕ» с моментом и длительностью.
# Эталоны собираются при первом запуске (~15 мин) и лежат в
# ${BENCH_WORK:-~/glitch-bench}/corpus, прогоны - в .../runs/<время>-<vision>/.
set -u
B="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$B/../.." && pwd)"
SRC="${SRC:-$REPO/twitch-glitch-detector.sh}"
WORK="${BENCH_WORK:-$HOME/glitch-bench}"
CORPUS="$WORK/corpus"
VISION=script JOBS=2 SAVE=0 TAIL=25 NICE=10
NAMES=()
while (( $# )); do
  case "$1" in
    --vision) VISION="${2:-}"; shift 2 ;;
    --jobs) JOBS="${2:-2}"; shift 2 ;;
    --save-baseline) SAVE=1; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    -*) echo "неизвестный ключ $1"; exit 2 ;;
    *) NAMES+=("$1"); shift ;;
  esac
done
case "$VISION" in
  script|off) ;;
  real) [[ "${BENCH_REAL:-}" == 1 ]] || { echo "--vision real - платные запросы в OpenAI: запускать с BENCH_REAL=1"; exit 2; } ;;
  *) echo "--vision: script, off или real"; exit 2 ;;
esac
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || { echo "--jobs: число"; exit 2; }
if (( SAVE )) && [[ "$VISION" != script || ${#NAMES[@]} -gt 0 ]]; then
  echo "--save-baseline - только для полного прогона с --vision script"; exit 2
fi
for t in ffmpeg ffprobe jq python3 setsid; do
  command -v "$t" >/dev/null || { echo "нет $t"; exit 2; }
done
[[ "$(PATH="$B/shims:$PATH" command -v curl)" == "$B/shims/curl" ]] || { echo "подмена curl не встаёт первой в PATH"; exit 2; }

python3 -I "$B/corpus.py" "$CORPUS" --jobs "$JOBS" "${NAMES[@]}" \
  || echo "внимание: не все эталоны собрались или прошли проверку - см. выше (такие в итог не идут)"
mapfile -t ALL < <(python3 -I "$B/corpus.py" --list | awk '{print $1}')
(( ${#NAMES[@]} )) || NAMES=("${ALL[@]}")

RUN="$WORK/runs/$(date +%Y%m%d-%H%M%S)-$VISION"
mkdir -p "$RUN"
# Хранятся 6 последних прогонов, считая этот (имена папок идут по времени).
mapfile -t OLD_RUNS < <(printf '%s\n' "$WORK"/runs/*/ | sort -r | tail -n +7)
for old in "${OLD_RUNS[@]}"; do
  [[ -d "$old" && "$old" == "$WORK/runs/"* ]] && rm -rf -- "${old:?}"
done
{
  echo "script=$SRC"
  echo "version=$(grep -m1 -oE '^VERSION="[^"]+"' "$SRC" | cut -d'"' -f2)"
  echo "git=$(git -C "$(dirname "$SRC")" describe --tags --always --dirty 2>/dev/null)"
  echo "vision=$VISION"
  echo "corpus=$CORPUS"
  echo "jobs=$JOBS"
  echo "started=$(date +%s)"
  echo "cases=${NAMES[*]}"
} > "$RUN/meta.txt"
echo "прогон: $RUN (${#NAMES[@]} эталонов, vision: $VISION, по $JOBS одновременно)"

# Один эталон: эфир, скрипт канала в своей сессии (setsid - вся группа процессов
# убивается разом), сторож зависания, хвост TAIL с после конца эфира.
run_case() {
  local name="$1" d="$RUN/$1" dur srv pid t0 now live_end end_at hang="" raw sz n vb ab lv=0 la=0 vat aat \
    vstall=0 astall=0 vstall_at=0 astall_at=0
  mkdir -p "$d/work"
  cp "$REPO/head_hand_ref.jpg" "$d/work/"
  dur=$(jq -r .duration "$CORPUS/$name.json")
  python3 -I "$B/live_server.py" "$CORPUS/$name.ts" "$dur" "$d" 2>"$d/server.err" &
  srv=$!
  for _ in $(seq 100); do [[ -s "$d/port" ]] && break; sleep 0.2; done
  [[ -s "$d/port" ]] || { echo "  $name: сервер эфира не поднялся"; kill "$srv" 2>/dev/null; return; }
  # Локальная модель «игра / не игра» выключена: картинка «игры» в эталонах - тестовая
  # таблица, для модели это не игра; vision здесь отвечает по разметке эталона, а модель
  # смотрит на саму картинку.
  ( cd "$d/work" && exec env PATH="$B/shims:$PATH" BENCH_DIR="$d" BENCH_CASE="$CORPUS/$name.json" \
      BENCH_DURATION="$dur" BENCH_VISION="$VISION" TG_BOT_TOKEN=bench-fake TG_CHAT_ID=-1 TG_ADMIN_IDS= GLITCH_ALERT_CHANNELS= GLITCH_CORRUPTION_VISUAL_ALERT=true GLITCH_LOW_FPS_REGIONS_RULE="${BENCH_REGIONS_RULE:-true}" GLITCH_LOW_FPS_LOCAL_MODEL_RULE=false \
      GLITCH_SUPERVISED=1 GLITCH_LOG_PREFIX= setsid nice -n "$NICE" bash "$SRC" bench 720p60 >"$d/script.log" 2>&1 ) &
  pid=$!
  t0=$(cut -d. -f1 "$d/t0")
  live_end=$(( t0 + ${dur%.*} - 2 ))
  end_at=$(( t0 + ${dur%.*} + TAIL ))
  raw="$d/work/glitch_events/detector_raw.log"
  vat=$(date +%s)
  aat=$vat
  while now=$(date +%s); (( now < end_at )); do
    sleep 2
    kill -0 "$pid" 2>/dev/null || { hang="скрипт завершился сам"; break; }
    sz=$(stat -c %s "$raw" 2>/dev/null || echo 0)
    if (( sz > 100 * 1024 * 1024 )); then hang="лог детектора вырос до $(( sz / 1048576 )) МБ - эталон остановлен"; break; fi
    (( now < live_end )) || continue
    # Пульс детектора - строки, которые он пишет 2 раза в секунду при любой картинке:
    # видео - сравнение с «Головой рукой» (lavfi.ssim.All, до mpdecimate - на
    # неподвижной картинке mpdecimate останавливает время видео), звук - громкость.
    # Пульса нет 10 с при идущем эфире - ffmpeg детектора встал (после выброшенных
    # кадров видеодекодер с explode не оживает, звук при этом может идти). Эталон не
    # останавливаем: видно, что детектор пропустит дальше. watch.log - для разбора.
    read -r vb ab < <(awk '/lavfi\.ssim\.All=/ {v++} /RMS_level/ {a++} END {print v + 0, a + 0}' "$raw" 2>/dev/null)
    printf '%s %s %s %s\n' "$(( now - t0 ))" "${vb:-0}" "${ab:-0}" "$sz" >> "$d/watch.log"
    if (( ${vb:-0} != lv )); then lv=${vb:-0}; vat=$now
    elif (( lv > 0 && now - vat > vstall )); then vstall=$(( now - vat )); vstall_at=$(( vat - t0 )); fi
    if (( ${ab:-0} != la )); then la=${ab:-0}; aat=$now
    elif (( la > 0 && now - aat > astall )); then astall=$(( now - aat )); astall_at=$(( aat - t0 )); fi
  done
  (( vstall >= 10 )) && hang="${hang:+$hang; }видео детектора встало на ${vstall_at}-й секунде эфира (${vstall}+ с без кадров)"
  (( astall >= 10 )) && hang="${hang:+$hang; }звук детектора встал на ${astall_at}-й секунде эфира (${astall}+ с)"
  kill -TERM -- "-$pid" 2>/dev/null
  sleep 3
  kill -KILL -- "-$pid" 2>/dev/null
  kill "$srv" 2>/dev/null
  wait "$pid" "$srv" 2>/dev/null
  [[ -n "$hang" ]] && printf '%s\n' "$hang" > "$d/hang.txt"
  # Для подсчёта и разбора нужны журналы, скриншоты, вердикты и замеры; буфер,
  # датасет и видео событий (~40 МБ на эталон) - нет: видео даст повторный прогон.
  rm -rf -- "${d:?}/work/_buffer" "${d:?}/work/dataset"
  find "$d/work/glitch_events" \( -name '*.mp4' -o -name '*.ts' \) -type f -delete 2>/dev/null
  n=$(grep -c '"method": "sendMessage"' "$d/tg.jsonl" 2>/dev/null)
  printf '  %-16s сообщений в Telegram: %s%s\n' "$name" "${n:-0}" "${hang:+  [$hang]}"
}

for name in "${NAMES[@]}"; do
  if [[ ! -s "$CORPUS/$name.ts" || ! -s "$CORPUS/$name.json" ]]; then
    echo "  $name: эталона нет (сборка не удалась) - пропуск"
    continue
  fi
  while (( $(jobs -rp | wc -l) >= JOBS )); do sleep 1; done
  run_case "$name" &
  sleep 1
done
wait
echo "finished=$(date +%s)" >> "$RUN/meta.txt"

args=("$RUN" --baseline "$B/baseline.json")
(( SAVE )) && args+=(--save-baseline)
python3 -I "$B/score.py" "${args[@]}"
