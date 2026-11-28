#!/usr/bin/env bash
# Синтетические тестовые видео для наборов tests/*/run.sh. В git не лежат (.gitignore),
# собираются при первом запуске любого набора (tests/lib/common.sh) или вручную:
#   bash tests/media/build.sh          собрать, если чего-то нет
#   bash tests/media/build.sh --force  пересобрать всё
#   bash tests/media/build.sh --check  только проверить, что всё на месте (код 0/1)
#
# Картинка - вращающаяся тестовая таблица ffmpeg (testsrc2): движется весь кадр,
# не тёмная, без фризов и «Головы руки». Звук - тон 440 Гц. Дорожки - как у Twitch:
# звук первым, видео вторым. Контейнер MPEG-TS с постоянной скоростью (-muxrate):
# tests/lib/serve.py отдаёт файл со скоростью «размер / длительность», и при
# переменном битрейте неподвижные куски прилетали бы мгновенно - время в буфере и
# детекторе разъехалось бы.
#
#   stream.ts  39 с  поток для детектора, буфера, датасета (вместо записи эфира)
#   freeze.ts  28 с  12 с движения, 4 с застывший кадр (12-16 с), 12 с движения
#   still.png        застывший кадр из freeze.ts
#   live.ts    14 с  клеточный автомат (правило 30): меняется весь кадр - «живой» буфер
#                    для замеров (у вращающейся таблицы меняется лишь ~8% кадра, а замер
#                    динамики низкого FPS считает долю кадра, где картинка сменилась)
set -u
D="$(cd "$(dirname "$0")" && pwd)"
FILES="stream.ts freeze.ts still.png live.ts"

have_all() { local f; for f in $FILES; do [[ -s "$D/$f" ]] || return 1; done; }
case "${1:-}" in
  --check) have_all; exit $? ;;
  --force) ;;
  *) have_all && exit 0 ;;
esac

MOTION="testsrc2=s=1280x720:r=60,rotate=a=0.6*t:fillcolor=gray,format=yuv420p"
BUSY="cellauto=s=320x180:rule=30:r=60:random_fill_ratio=0.5:random_seed=7,scale=1280:720:flags=neighbor,format=yuv420p"
TONE="sine=frequency=440:sample_rate=48000,aformat=channel_layouts=stereo"
ENC=(-c:v libx264 -preset veryfast -crf 22 -maxrate 5000k -bufsize 5000k -g 120 -keyint_min 120 -sc_threshold 0 -pix_fmt yuv420p -r 60)
AENC=(-c:a aac -b:a 128k)
TS=(-muxdelay 0 -muxrate 6000k -f mpegts)
tmp=$(mktemp -d "$D/.build.XXXXXX") || exit 1
trap 'rm -rf -- "$tmp"' EXIT
ff() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }

# 39 с движения со звуком
ff -f lavfi -t 39 -i "$TONE" -f lavfi -t 39 -i "$MOTION" -map 0:a -map 1:v "${ENC[@]}" "${AENC[@]}" "${TS[@]}" "$tmp/stream.ts" || exit 1
# 12 с движения + 4 с последнего кадра + 12 с движения
ff -f lavfi -t 24 -i "$MOTION" -c:v libx264 -preset veryfast -crf 18 -g 120 -pix_fmt yuv420p -r 60 "$tmp/motion.mp4" || exit 1
ff -i "$tmp/motion.mp4" -vf "select='eq(n,719)'" -frames:v 1 -update 1 "$tmp/still.png" || exit 1
ff -i "$tmp/motion.mp4" -loop 1 -framerate 60 -t 4 -i "$tmp/still.png" -f lavfi -t 28 -i "$TONE" \
  -filter_complex "[0:v]trim=0:12,setpts=PTS-STARTPTS[a];[1:v]format=yuv420p,setpts=PTS-STARTPTS[b];[0:v]trim=12:24,setpts=PTS-STARTPTS[c];[a][b][c]concat=n=3:v=1[v]" \
  -map 2:a -map "[v]" "${ENC[@]}" "${AENC[@]}" -t 28 "${TS[@]}" "$tmp/freeze.ts" || exit 1
# 14 с картинки, которая меняется по всему кадру
ff -f lavfi -t 14 -i "$TONE" -f lavfi -t 14 -i "$BUSY" -map 0:a -map 1:v "${ENC[@]}" "${AENC[@]}" -f mpegts "$tmp/live.ts" || exit 1

for f in $FILES; do mv -f -- "$tmp/$f" "$D/$f"; done
echo "тестовые видео собраны: $FILES"
