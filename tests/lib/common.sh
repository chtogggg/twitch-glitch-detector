# Общее для наборов тестов (подключается через ". "$T/../lib/common.sh").
# Задаёт:
#   TESTS     - папка tests/ в репозитории
#   SRC       - проверяемый скрипт: переменная окружения SRC или скрипт этого репозитория
#               (в worktree разработки - его копия, в /opt - боевая)
#   PR        - папка вопросов к vision рядом с SRC (prompts/), она же GLITCH_PROMPTS_DIR
#   GLITCH_MODELS_DIR - папка локальных моделей рядом с SRC (models/); сами модели в
#               наборах выключены (GLITCH_LOW_FPS_LOCAL_MODEL_RULE=false,
#               GLITCH_CORRUPTION_LOCAL_MODEL_RULE=false)
#   SERVE     - HTTP-сервер, отдающий .ts со скоростью эфира (замена Twitch)
#   MEDIA     - синтетический поток 1280x720 60 к/с со звуком (tests/media/stream.ts)
#   MEDIA_DUR - его длительность, с
#   FIXTURES  - настоящие скриншоты прошлых событий (tests/fixtures/)
#   W         - рабочая папка этого прогона, вне репозитория:
#               ${TEST_WORK:-/tmp/glitch-tests}/<набор>.<pid>
# Тестовые видео собираются при первом запуске (tests/media/build.sh) и в git не лежат.
TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${SRC:-$(cd "$TESTS/.." && pwd)/twitch-glitch-detector.sh}"
# Вопросы к vision (prompts/*.txt, с 1.28.0) - рядом с проверяемым скриптом;
# GLITCH_PROMPTS_DIR - чтобы их нашёл и скрипт, подключённый через source из $W.
PR="$(cd "$(dirname "$SRC")" && pwd)/prompts"
export GLITCH_PROMPTS_DIR="$PR"
# Локальная модель «игра / не игра» (models/) - тоже рядом со скриптом. В наборах она
# выключена: её ответ зависит от картинки, а синтетика и кадры наборов писались под
# vision. Проверяет её набор local_model, он включает её сам.
export GLITCH_MODELS_DIR
GLITCH_MODELS_DIR="$(cd "$(dirname "$SRC")" && pwd)/models"
export GLITCH_LOW_FPS_LOCAL_MODEL_RULE=false
# Модель «брак / ок» для рассыпания - так же: в наборах выключена, проверяет её набор brak_model.
export GLITCH_CORRUPTION_LOCAL_MODEL_RULE=false
# Проверка ключа OpenAI при старте диспетчера (15.11) в наборах не нужна: без сети она
# открыла бы эпизод «vision недоступна». Проверяет её набор openai_check, он включает её сам.
export GLITCH_OPENAI_STARTUP_CHECK=false
SERVE="$TESTS/lib/serve.py"
MEDIA_DIR="$TESTS/media"
MEDIA="$MEDIA_DIR/stream.ts"
FIXTURES="$TESTS/fixtures"
if ! bash "$MEDIA_DIR/build.sh" --check >/dev/null 2>&1; then
  echo "собираю тестовые видео (tests/media/build.sh, ~1 мин)..."
  bash "$MEDIA_DIR/build.sh" || { echo "FAIL: тестовые видео не собрались"; exit 1; }
fi
MEDIA_DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$MEDIA" 2>/dev/null)
W="${TEST_WORK:-/tmp/glitch-tests}/$(basename "$(cd "$(dirname "$0")" && pwd)").$$"
mkdir -p "$W"
