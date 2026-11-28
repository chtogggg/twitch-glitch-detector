#!/usr/bin/env bash
# Страницы артефактов claude.ai из README.md, CHANGELOG.md и ALERTS.md (оформление -
# tools/md2page.py). Ссылки на артефакты - local/links.json: закрытые, в git не хранятся;
# в worktree его нет - берётся /opt/glitch-detector/local/links.json (или GLITCH_LINKS).
#   bash tools/build_pages.sh <папка>
# Кладёт в папку glitch-readme.html, glitch-changelog.html, glitch-alerts.html.
# Публикует их Claude инструментом Artifact - каждую по её url из local/links.json
# (CLAUDE.md, раздел «Артефакты на claude.ai»), без url не публиковать: появится новая ссылка.
set -eu
R="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:?папка для страниц}"
mkdir -p "$OUT"
G=(python3 -I "$R/tools/md2page.py")
L="${GLITCH_LINKS:-$R/local/links.json}"
[[ -f "$L" ]] || L=/opt/glitch-detector/local/links.json
[[ -f "$L" ]] || { echo "нет local/links.json со ссылками на артефакты" >&2; exit 1; }
"${G[@]}" "$R/README.md" "$OUT/glitch-readme.html" "Glitch Detector README" "/opt/glitch-detector" "$L"
"${G[@]}" "$R/CHANGELOG.md" "$OUT/glitch-changelog.html" "Glitch Detector Changelog" "история версий" "$L"
"${G[@]}" "$R/ALERTS.md" "$OUT/glitch-alerts.html" "Алерты детектора глитчей" "для участников группы" "$L"
# Секреты на страницы не попадают (как и в репозиторий).
if grep -qE 'sk-proj-|bot[0-9]{6,}:' "$OUT"/glitch-*.html; then
  echo "FAIL: на странице похожее на секрет - не публиковать" >&2
  exit 1
fi
