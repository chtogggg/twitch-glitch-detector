#!/usr/bin/env bash
# 1.25.0: движение по областям кадра (сетка 3x3, mpdecimate в каждой клетке), правило
# отсечки LOW_MOTION за флагом, граница 99% у «пропала картинка игры».
# Сеть и Telegram не трогаются: curl и streamlink - запрещённые подмены.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, FIXTURES, MEDIA, MEDIA_DIR, W
STILL="$MEDIA_DIR/still.png"
mkdir -p "$W/shim"
for b in curl streamlink; do printf '#!/bin/sh\necho "REAL %s CALLED" >> "%s/forbidden"\nexit 99\n' "$b" "$W" > "$W/shim/$b"; chmod +x "$W/shim/$b"; done
export PATH="$W/shim:$PATH" TG_BOT_TOKEN="" TG_CHAT_ID="" TG_ADMIN_IDS=""
unset GLITCH_SHARED_DIR
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cat > "$W/stubs.sh" <<'STUB'
notify_tg_text()  { printf 'TEXT %s\n' "$(printf '%s' "$1" | tr '\n' '|')" >> "$STUB_OUT/tg"; }
notify_tg_photo() { echo "PHOTO $1" >> "$STUB_OUT/tg"; }
notify_tg_video() { echo "VIDEO $1" >> "$STUB_OUT/tg"; }
stream_url() { return 1; }
STUB
ff() { nice -n 19 ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
regions() {   # <поток> <папка>: low_fps_regions по ~30 с буфера из потока
  local D="$W/$2"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ff -i "$1" -map 0 -c copy -f segment -segment_time 2 -reset_timestamps 1 "_buffer/buf_%03d.ts"
  ( source "$W/lib.sh" rgch 720p60 >/dev/null 2>&1; low_fps_regions ) > out 2>&1
  cd "$W" || exit 1
}

echo "== клетки: движение везде и анимация в углу"
# статичный кадр + анимация 160x160 с 15 к/с в правом нижнем углу (как эталон player_idle)
ff -loop 1 -framerate 60 -t 36 -i "$STILL" -f lavfi -t 36 -i "testsrc2=s=160x160:r=15" -f lavfi -t 36 -i "sine=frequency=440:sample_rate=48000" \
  -filter_complex "[0:v]format=yuv420p[bg];[1:v]format=yuv420p[fg];[bg][fg]overlay=x=980:y=440:shortest=1,fps=60,format=yuv420p[v]" \
  -map 2:a -map "[v]" -c:v libx264 -preset veryfast -b:v 3000k -minrate 3000k -maxrate 3000k -bufsize 3000k -g 120 -keyint_min 120 -sc_threshold 0 \
  -pix_fmt yuv420p -c:a aac -b:a 128k -muxdelay 0 -muxrate 4000k -f mpegts "$W/idle.ts"
regions "$MEDIA" move; regions "$W/idle.ts" idle
read -r m_act m_list m_win < "$W/move/out"; read -r i_act i_list i_win < "$W/idle/out"
check "движение по всему кадру: активных клеток $m_act из 9 (окно $m_win с)" '[[ "$m_act" == 9 ]]'
check "статичный кадр с анимацией в углу: активных клеток $i_act (<= 2), fps по клеткам: $i_list" '[[ "$i_act" =~ ^[0-9]+$ ]] && (( i_act >= 1 && i_act <= 2 ))'
check "по каждой клетке - число, всего 9" '[[ $(tr "," "\n" <<< "$i_list" | wc -l) == 9 ]]'
check "временная папка замера убрана" '! ls -d "$W"/idle/glitch_events/.regions.* >/dev/null 2>&1'

echo "== правило LOW_MOTION за флагом"
IMG="$FIXTURES/cs2_paragon_ru__freeze_20261010_190621.jpg"
lm() {   # <папка> <флаг> <активных клеток>: событие low_fps целиком, vision подменён
  local D="$W/$1"; mkdir -p "$D/glitch_events" "$D/_buffer"; cd "$D" || exit 1
  ( export STUB_OUT="$D" IMG="$IMG"; source "$W/lib.sh" lmch 720p60 >/dev/null 2>&1; source "$W/stubs.sh"
    AFTER_SECONDS=2; LOW_FPS_MIN_ALERT_DURATION=0; LOW_FPS_MINIMAP_CHECK=false; LOW_FPS_REGIONS_RULE="$2"
    buffer_frames() { local f; for f in "$@"; do cp "$IMG" "$f"; done; }
    low_fps_dynamics() { :; }
    eval "low_fps_regions() { echo '$3 0.1,0.1,0.1,0.1,0.1,14.8,0.1,0.1,28.0 30.4'; }"
    vision_check_low_fps() { echo x >> "$STUB_OUT/vision_calls"; echo REAL_FREEZE; }
    write_low_fps_onset; handle_event low_fps "Измеренный fps: ~40"; sleep 6 ) > journal 2>&1
  cd "$W" || exit 1
}
lm off 0 2; lm on_few true 2; lm on_many true 9
check "правило выключено: замер в журнал и measure.txt, vision и алерт как обычно" 'grep -q "замер - движение в 2 клетках из 9" "$W/off/journal" && grep -q "^regions_active: 2$" "$W"/off/glitch_events/low_fps_*/measure.txt && [[ -s "$W/off/vision_calls" ]] && grep -q "^TEXT 🐌" "$W/off/tg"'
check "правило включено, 2 клетки из 9: LOW_MOTION, без vision и без алерта" 'grep -q "картинка движется не больше чем в 2 клетках из 9" "$W/on_few/journal" && [[ ! -s "$W/on_few/vision_calls" ]] && ! grep -q "^TEXT" "$W/on_few/tg" 2>/dev/null && grep -q "LOW_MOTION" "$W"/on_few/glitch_events/low_fps_*/vision_verdict.txt'
check "правило включено, 9 клеток: как обычно (vision, алерт)" '[[ -s "$W/on_many/vision_calls" ]] && grep -q "^TEXT 🐌" "$W/on_many/tg"'
check "по умолчанию правило выключено" 'grep -q "^LOW_FPS_REGIONS_RULE=\"\${GLITCH_LOW_FPS_REGIONS_RULE-false}\"" "$SRC"'

echo "== «Чёрный экран», пока пропала картинка игры"
( source "$W/lib.sh" glch 720p60 >/dev/null 2>&1; OUT_ROOT="$W/gl"; mkdir -p "$OUT_ROOT"
  GAME_LOST_ACTIVE_FILE="$OUT_ROOT/.active"; GAME_LOST_END_FILE="$OUT_ROOT/.end"; GAME_LOST_BLACK_GRACE=3
  game_lost_recent && echo "r0 yes" || echo "r0 no"
  : > "$GAME_LOST_ACTIVE_FILE"; game_lost_recent && echo "r1 yes" || echo "r1 no"
  rm -f "$GAME_LOST_ACTIVE_FILE"; : > "$GAME_LOST_END_FILE"; game_lost_recent && echo "r2 yes" || echo "r2 no"
  sleep 4; game_lost_recent && echo "r3 yes" || echo "r3 no"
  dark_in_game_lost_range 99 && echo "d99 yes" || echo "d99 no"; dark_in_game_lost_range 100 && echo "d100 yes" || echo "d100 no"
  dark_in_game_lost_range 84 && echo "d84 yes" || echo "d84 no" ) > "$W/gl.out" 2>&1
check "нет пропажи - обычный «Чёрный экран»" 'grep -qx "r0 no" "$W/gl.out"'
check "пропажа идёт - «Чёрный экран» не шлём" 'grep -qx "r1 yes" "$W/gl.out"'
check "пропажа только что кончилась (в пределах GAME_LOST_BLACK_GRACE) - не шлём" 'grep -qx "r2 yes" "$W/gl.out"'
check "позже - шлём" 'grep -qx "r3 no" "$W/gl.out"'
check "99% тёмных - уже «пропала игра», 100% - «Чёрный экран», 84% - ни то ни другое" 'grep -qx "d99 yes" "$W/gl.out" && grep -qx "d100 no" "$W/gl.out" && grep -qx "d84 no" "$W/gl.out"'

check "настоящие curl/streamlink не вызывались" '[[ ! -e "$W/forbidden" ]]'
rm -rf "$W"/move/_buffer "$W"/idle/_buffer "$W/idle.ts"
echo "итого: ok=$PASS fail=$FAIL   (папка: $W)"
(( FAIL == 0 ))
