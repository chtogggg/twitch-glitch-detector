#!/usr/bin/env bash
# Все наборы тестов подряд (или перечисленные): bash tests/run_all.sh [набор ...]
# Проверяется скрипт этого репозитория или тот, что в переменной SRC.
# Сеть, Telegram и сервис не трогаются: curl и streamlink в наборах подменены.
# Под nice, чтобы не мешать работающему детектору. Код выхода 1, если что-то упало.
set -u
TESTS="$(cd "$(dirname "$0")" && pwd)"
ALL="bot brak_model cascade cpu dataset decoder dynamics freeze_stream history letterbox live local_model minimap openai_check prompts pts_sync replay stop v118 v119 v120 v122 v123 v124 v125 v126 v129 vision_down"
SUITES="${*:-$ALL}"
fail=0
for s in $SUITES; do
  [[ -f "$TESTS/$s/run.sh" ]] || { echo "нет набора $s (есть: $ALL)"; fail=1; continue; }
  start=$(date +%s)
  out=$(nice -n 10 bash "$TESTS/$s/run.sh" 2>&1)
  sum=$(grep -E '^итого' <<< "$out" | tail -1)
  printf '%-8s %4d с  %s\n' "$s" $(( $(date +%s) - start )) "${sum:-нет итога - набор оборвался}"
  if [[ -z "$sum" ]] || grep -q '^  FAIL' <<< "$out"; then
    grep -E '^  FAIL' <<< "$out" | sed 's/^/         /'
    fail=1
  fi
done
exit $fail
