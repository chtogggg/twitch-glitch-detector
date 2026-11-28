#!/usr/bin/env bash
# Установка twitch-glitch-detector на чистый Debian 12+/Ubuntu 22.04+ (systemd, apt).
# Версия: 2.0.0 (одна на все файлы проекта)
#
#   sudo bash install.sh [опции]           детектор как сервис systemd
#   bash install.sh --training [--venv DIR] машина с видеокартой: обучение моделей (без root)
#   bash install.sh --dry-run ...           только показать, что будет сделано
#
# Детектор (по умолчанию):
#   --dir DIR          куда ставить (по умолчанию /opt/glitch-detector). Файлы берутся из
#                      папки, где лежит install.sh; если это и есть DIR - ставится на месте
#   --user NAME        пользователь сервиса (по умолчанию glitch-detector, создаётся)
#   --group NAME       общая группа проекта (по умолчанию glitch)
#   --agent-user NAME  пользователь для ИИ-агента (Claude Code и т.п.): без sudo, в группе
#                      проекта и systemd-journal - может править код и читать журнал,
#                      не может перезапускать сервис и читать секреты (см. CLAUDE.md)
#   --channels "a b"   каналы в channels.txt, если его ещё нет
#   --no-start         не запускать сервис (по умолчанию запускается, если в env есть
#                      TG_BOT_TOKEN и TG_CHAT_ID)
#
# Что делает: ставит пакеты (ffmpeg, curl, jq, python3-onnxruntime, python3-pil, pipx...),
# создаёт группу и пользователя, ставит streamlink через pipx этому пользователю, копирует
# проект, создаёт channels.txt и /etc/glitch-detector/env (из образцов, если их нет - свои
# не трогает), ставит юнит systemd с вашими путями и пользователем.
# Повторный запуск безопасен: существующие channels.txt, env и данные каналов не меняются.
#
# Обучение (--training): venv с ultralytics для tools/yolo (обучение «игра / не игра» и
# «брак / ок» на видеокарте NVIDIA). Веса для дообучения - models/train/*.pt, порядок -
# tools/yolo/README.md. Данные для обучения собирает сам детектор (detectors/<канал>/dataset/).
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
DIR=/opt/glitch-detector
SVC_USER=glitch-detector
GROUP=glitch
AGENT=""
CHANNELS=""
START=1
DRY=0
TRAIN=0
VENV="$HOME/yolo-env"
UNIT=/etc/systemd/system/twitch-glitch-detector.service
ENVF=/etc/glitch-detector/env

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while (( $# )); do
  case "$1" in
    --dir) DIR="${2:?}"; shift ;;
    --user) SVC_USER="${2:?}"; shift ;;
    --group) GROUP="${2:?}"; shift ;;
    --agent-user) AGENT="${2:?}"; shift ;;
    --channels) CHANNELS="${2:?}"; shift ;;
    --no-start) START=0 ;;
    --dry-run) DRY=1 ;;
    --training) TRAIN=1 ;;
    --venv) VENV="${2:?}"; shift ;;
    -h|--help) usage 0 ;;
    *) echo "неизвестная опция: $1" >&2; usage 1 ;;
  esac
  shift
done

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m⚠️  %s\033[0m\n' "$*" >&2; }
run() { if (( DRY )); then printf '    %q' "$@"; echo; else "$@"; fi; }
as_user() { local u="$1"; shift; run runuser -u "$u" -- "$@"; }

# ---------------------------------------------------------------- обучение
if (( TRAIN )); then
  say "Окружение для обучения моделей: $VENV"
  if command -v nvidia-smi >/dev/null 2>&1; then nvidia-smi -L; else
    warn "nvidia-smi не найден: без драйвера NVIDIA обучение пойдёт на процессоре (очень долго)"; fi
  python3 -c 'import venv' 2>/dev/null || { warn "нет python3-venv: sudo apt install python3-venv"; exit 1; }
  [[ -x "$VENV/bin/python" ]] || run python3 -m venv "$VENV"
  run "$VENV/bin/pip" install --upgrade pip
  run "$VENV/bin/pip" install ultralytics onnx onnxruntime pillow numpy
  say "Готово. Дальше - tools/yolo/README.md («Машина с GPU»). Веса для дообучения:"
  for f in "$SRC"/models/train/*.pt; do [[ -e "$f" ]] && echo "    $f"; done
  echo "    пример: $VENV/bin/python tools/yolo/train.py --data yolo-data --model $SRC/models/train/game_cls.pt"
  exit 0
fi

# ---------------------------------------------------------------- детектор
(( DRY )) || [[ $EUID -eq 0 ]] || { echo "нужен root: sudo bash $0 $*" >&2; exit 1; }
command -v apt-get >/dev/null || { echo "нужен Debian/Ubuntu (apt)" >&2; exit 1; }
command -v systemctl >/dev/null || { echo "нужен systemd" >&2; exit 1; }
[[ -f "$SRC/twitch-glitch-detector.sh" ]] || { echo "install.sh должен лежать в папке проекта" >&2; exit 1; }

say "Пакеты"
run apt-get update -qq
run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bash ffmpeg curl jq python3 pipx git ca-certificates procps
LOCAL_PY=""
if apt-cache show python3-onnxruntime >/dev/null 2>&1; then
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-onnxruntime python3-pil python3-numpy
else
  # В Ubuntu пакета нет - отдельный venv для локальных моделей, юниту - GLITCH_LOCAL_MODEL_PYTHON.
  warn "python3-onnxruntime нет в apt - ставлю onnxruntime в venv $DIR/.venv-models"
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-venv
  LOCAL_PY="$DIR/.venv-models/bin/python"
fi

say "Группа $GROUP и пользователь $SVC_USER"
getent group "$GROUP" >/dev/null || run groupadd --system "$GROUP"
if ! id "$SVC_USER" >/dev/null 2>&1; then
  run useradd --system --create-home --home-dir "/var/lib/$SVC_USER" --shell /usr/sbin/nologin -g "$GROUP" "$SVC_USER"
else
  run usermod -aG "$GROUP" "$SVC_USER"
fi
SVC_HOME="$(getent passwd "$SVC_USER" | cut -d: -f6 || true)"; SVC_HOME="${SVC_HOME:-/var/lib/$SVC_USER}"

say "streamlink (pipx у $SVC_USER)"
if [[ -x "$SVC_HOME/.local/bin/streamlink" ]]; then
  as_user "$SVC_USER" env HOME="$SVC_HOME" pipx upgrade streamlink || true
else
  as_user "$SVC_USER" env HOME="$SVC_HOME" pipx install streamlink
fi

say "Файлы проекта -> $DIR"
if [[ "$(readlink -f "$SRC")" != "$(readlink -f "$DIR" 2>/dev/null || echo "$DIR")" ]]; then
  run install -d -m 2775 -o "$SVC_USER" -g "$GROUP" "$DIR"
  # Код - копией из этой папки; данные каналов, channels.txt и local/ в $DIR не трогаются.
  run tar -C "$SRC" --exclude=./.git --exclude=./detectors --exclude=./_buffer --exclude=./glitch_events \
      --exclude=./channels.txt --exclude=./local --exclude=./CLAUDE.local.md --exclude=__pycache__ \
      --exclude='./tests/media/*.ts' -cf "/tmp/glitch-install.$$.tar" .
  run tar -C "$DIR" -xf "/tmp/glitch-install.$$.tar"
  run rm -f "/tmp/glitch-install.$$.tar"
fi
run chown -R "$SVC_USER:$GROUP" "$DIR"
run chmod -R g+rwX "$DIR"
run find "$DIR" -type d -exec chmod g+s {} +

if [[ -n "$LOCAL_PY" ]]; then
  [[ -x "$LOCAL_PY" ]] || as_user "$SVC_USER" python3 -m venv "$DIR/.venv-models"
  as_user "$SVC_USER" "$DIR/.venv-models/bin/pip" install -q onnxruntime pillow numpy
fi

if [[ ! -f "$DIR/channels.txt" ]]; then
  say "channels.txt из образца"
  run install -m 664 -o "$SVC_USER" -g "$GROUP" "$DIR/channels.example.txt" "$DIR/channels.txt"
  if [[ -n "$CHANNELS" ]]; then
    if (( DRY )); then echo "    (каналы: $CHANNELS)"; else
      sed -i '/^[a-z0-9_]\+\( \|$\)/d' "$DIR/channels.txt"
      for c in $CHANNELS; do echo "$c" >> "$DIR/channels.txt"; done
    fi
  fi
fi
[[ -f "$DIR/head_hand_ref.jpg" ]] || warn "нет $DIR/head_hand_ref.jpg - детект экрана-заглушки «Голова рука» выключен (файл есть в репозитории - скопируйте его в папку проекта)"

say "Секреты: $ENVF"
run install -d -m 700 "$(dirname "$ENVF")"
if [[ ! -f "$ENVF" ]]; then
  run install -m 600 -o root -g root "$DIR/env.example" "$ENVF"
  NEW_ENV=1
else
  NEW_ENV=0
fi

say "Юнит systemd: $UNIT"
# Пользователь, папка и PATH со streamlink - под эту установку; остальное как в репо.
UNIT_TXT="$(sed -e "s|^User=.*|User=$SVC_USER|" \
  -e "s|/opt/glitch-detector|$DIR|g" \
  -e "s|^Environment=PATH=[^:]*/.local/bin:|Environment=PATH=$SVC_HOME/.local/bin:|" \
  "$SRC/twitch-glitch-detector.service")"
if [[ -n "$LOCAL_PY" ]]; then
  UNIT_TXT="$(printf '%s\n' "$UNIT_TXT" | sed "/^EnvironmentFile=/a Environment=GLITCH_LOCAL_MODEL_PYTHON=$LOCAL_PY")"
fi
if (( DRY )); then printf '%s\n' "$UNIT_TXT" | grep -E '^(User|WorkingDirectory|Environment|EnvironmentFile|ExecStart)=' | sed 's/^/    /'
else printf '%s\n' "$UNIT_TXT" > "$UNIT"; chmod 644 "$UNIT"; fi
run systemctl daemon-reload
run systemctl enable twitch-glitch-detector

if [[ -n "$AGENT" ]]; then
  say "Пользователь ИИ-агента: $AGENT (без sudo; группы $GROUP, systemd-journal)"
  id "$AGENT" >/dev/null 2>&1 || run useradd --create-home --shell /bin/bash "$AGENT"
  run usermod -aG "$GROUP,systemd-journal" "$AGENT"
  run runuser -u "$AGENT" -- git config --global --add safe.directory "$DIR"
fi

ready=0
if (( ! DRY )) && grep -qE '^TG_BOT_TOKEN="?[^"]' "$ENVF" && grep -qE '^TG_CHAT_ID="?[^"]' "$ENVF"; then ready=1; fi
if (( START && ready )); then
  say "Запуск"
  run systemctl restart twitch-glitch-detector
  sleep 3; systemctl --no-pager --lines=5 status twitch-glitch-detector || true
fi

cat <<EOF

Готово. Что дальше:
EOF
(( NEW_ENV || ! ready )) && cat <<EOF
  1. Впишите секреты:   sudo nano $ENVF
     TG_BOT_TOKEN, TG_CHAT_ID (обязательно), OPENAI_API_KEY (без него фриз, рассыпание и
     низкий FPS не приходят), TG_ADMIN_IDS (управление ботом в личке). Пояснения - в файле.
  2. Каналы:            nano $DIR/channels.txt
  3. Запуск:            sudo systemctl restart twitch-glitch-detector
EOF
cat <<EOF
  Статус:   bash $DIR/twitch-glitch-detector.sh --status
  Журнал:   journalctl -u twitch-glitch-detector -f
  Тесты:    cd $DIR && bash tests/run_all.sh   (~10-15 мин, сеть и Telegram не трогают)
EOF
