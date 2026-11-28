#!/usr/bin/env bash
# «Низкий FPS» на ролике с чёрными полосами сверху и снизу (LOW_FPS_LETTERBOX_RULE, 02.11):
# frame_letterboxed / low_fps_all_letterboxed на синтетических кадрах 1280x720.
# Сеть и Telegram не трогаются: функции только читают картинки.
set -u
T="$(cd "$(dirname "$0")" && pwd)"
. "$T/../lib/common.sh"   # SRC, W
sed '/^if \[\[ "\$MODE" == "supervisor" \]\]; then$/,$d' "$SRC" > "$W/lib.sh"
# shellcheck disable=SC1091
source "$W/lib.sh" lbtest 720p60 >/dev/null 2>&1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
yes_() { if frame_letterboxed "$2"; then ok "$1"; else bad "$1"; fi; }
no_()  { if frame_letterboxed "$2"; then bad "$1"; else ok "$1"; fi; }
img() {   # <файл> <фильтр поверх шума 1280x720>
  ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi -i "color=c=0x8a7050:s=1280x720,noise=alls=40:allf=t" \
    -vf "$2" -frames:v 1 -q:v 3 "$W/$1"
}
BARS="drawbox=x=0:y=0:w=iw:h=93:c=black:t=fill,drawbox=x=0:y=627:w=iw:h=93:c=black:t=fill"
img clip.jpg "$BARS"
img clip_dark.jpg "eq=brightness=-0.35,$BARS"
img game.jpg "null"
img game_dark_top.jpg "drawbox=x=0:y=0:w=iw:h=93:c=black:t=fill"
img black.jpg "drawbox=x=0:y=0:w=iw:h=ih:c=black:t=fill"
img thin.jpg "drawbox=x=0:y=0:w=iw:h=20:c=black:t=fill,drawbox=x=0:y=700:w=iw:h=20:c=black:t=fill"

yes_ "ролик с полосами" "$W/clip.jpg"
yes_ "тёмный ролик с полосами (середина ~50 из 255, как заставка 02.11)" "$W/clip_dark.jpg"
no_  "обычный кадр без полос" "$W/game.jpg"
no_  "чёрная полоса только сверху" "$W/game_dark_top.jpg"
no_  "весь кадр чёрный (это чёрный экран, не ролик)" "$W/black.jpg"
no_  "тонкая рамка по краям, не полосы" "$W/thin.jpg"
no_  "нет файла" "$W/nope.jpg"
# настоящие кадры 02.11
yes_ "заставка CS2 с полосами (ложный «Низкий FPS» 08:27)" "$FIXTURES/cs2_paragon_ru__low_fps_20261102_082524.jpg"
no_  "живой матч CS2 с HUD" "$FIXTURES/cs2_paragon_ru__freeze_20261102_092727.jpg"
no_  "перерыв с окном геймплея - не ролик с полосами" "$FIXTURES/cs2_paragon_ru2__low_fps_20261102_075346.jpg"
if low_fps_all_letterboxed "$W/clip.jpg" "$W/clip_dark.jpg"; then ok "все кадры с полосами"; else bad "все кадры с полосами"; fi
if low_fps_all_letterboxed "$W/clip.jpg" "$W/game.jpg"; then bad "один кадр без полос - не ролик"; else ok "один кадр без полос - не ролик"; fi
if low_fps_all_letterboxed; then bad "без кадров - не ролик"; else ok "без кадров - не ролик"; fi
[[ "$LOW_FPS_LETTERBOX_RULE" == true ]] && ok "правило включено по умолчанию" || bad "правило включено по умолчанию"
echo "итого: $PASS ok, $FAIL fail"
(( FAIL == 0 ))
