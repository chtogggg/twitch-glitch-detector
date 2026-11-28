"""Эталоны стенда (tests/bench): потоки с известными событиями и разметкой.

Usage: python3 -I corpus.py <папка> [--jobs N] [--force] [--list] [имя ...]

Каждый эталон - <папка>/<имя>.ts (как поток Twitch: 1280x720, 60 к/с, H.264 с
ключевым кадром раз в 2 с, звук AAC первой дорожкой, MPEG-TS с постоянной
скоростью) и <имя>.json - разметка:
  events  - события: тип, начало и конец в секундах эфира, expect "alert" (алерт
            должен прийти) или "none" (событие ниже порога - алерта быть не должно);
  scenes  - что на экране (game, table, promo, black, game_lost, head_hand,
            glitch) - по ним подмена vision отвечает за модель (shims/curl);
  verify  - проверка самого эталона независимым проходом ffmpeg (тот же
            freezedetect/blackdetect/mpdecimate, что у детектора): событие в
            потоке действительно такое, как в разметке.
Эталон пересобирается, только если поменялось его описание (spec_hash).
Картинка «игры» - вращающаяся тестовая таблица (testsrc2), один раз
рендерится в <папка>/src/game.mkv; «промо» - клеточная «жизнь» с 24 к/с.
"""
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import statistics
import subprocess
import sys

GEN_VERSION = 4
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
HEAD_HAND = os.path.join(REPO, "head_hand_ref.jpg")
W, H = 1280, 720
GAME = "testsrc2=s=1280x720:r=60,rotate=a=2.5*t:fillcolor=gray,hue=H=0.5*t,format=yuv420p"
# Промо - гладкая картинка 24 к/с (размытая таблица в другом цвете): у мелкой
# картинки (клеточная «жизнь») CBR дорисовывал каждый повтор кадра, и mpdecimate
# видел 46-59 к/с вместо 24; настоящие видеовставки гладкие.
PROMO = "testsrc2=s=1280x720:r=24,rotate=a=-0.8*t:fillcolor=0x223344,hue=H=2+0.3*t:s=0.7,gblur=sigma=2,format=yuv420p"
GAME_SRC_SECONDS = 200
PROMO_SRC_SECONDS = 70
# Постоянный битрейт, как у OBS и транскодера Twitch (4500k - настройка OBS для 720p60).
# Не CRF: на застывшей картинке CBR за ~0,5 с дорисовывает детали до почти исходной, и
# дальше фриз не рвётся ключевыми кадрами - как в боевых замерах (фризы по 4,6 / 8,1 /
# 12,8 / 35,5 с). У CRF фриз рвался на первом ключевом кадре после начала.
ENC = ["-c:v", "libx264", "-preset", "veryfast", "-b:v", "4500k", "-minrate", "4500k", "-maxrate", "4500k",
       "-bufsize", "4500k", "-x264-params", "nal-hrd=cbr", "-g", "120", "-keyint_min", "120", "-sc_threshold", "0",
       "-pix_fmt", "yuv420p", "-r", "60", "-threads", "2"]
AENC = ["-c:a", "aac", "-b:a", "128k", "-ac", "2"]
# Начальный PTS как у Twitch (~66370 с, шкала общая у буфера и детектора - 1.25.0)
TSOUT = ["-muxdelay", "0", "-muxrate", "6000k", "-output_ts_offset", "66370.1", "-f", "mpegts"]
# Повторные проходы читают файл, где сдвиг уже есть: с -copyts и без второго сдвига (иначе PTS переползает 2^33 и окно порчи мимо)
TSKEEP = ["-copyts", "-muxdelay", "0", "-muxrate", "6000k", "-f", "mpegts"]
FF = ["nice", "-n", "19", "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-filter_threads", "1"]

# Что видит vision на сцене каждого вида (ответы - shims/curl, ANSWERS)
CONTENT = {"game": "game", "negate": "game", "white": "game", "dark": "game", "idle": "game",
           "black": "black", "table": "table", "table_anim": "table", "promo": "promo", "lost_quiet": "game_lost",
           "lost_live": "game_lost", "lost_active": "game_lost", "lost_tiny": "game_lost", "head_hand": "head_hand"}
# Сцены без движения: на них freezedetect срабатывает сам по себе (проверка эталона).
# lost_live - вебка с шумом матрицы и лёгким покачиванием: в бою такая на чёрном
# экране даёт разницу кадров -60...-68 дБ (ROADMAP, «решено не делать»), фриз есть.
STATIC = {"black", "white", "table", "table_anim", "lost_quiet", "lost_live", "lost_tiny", "head_hand"}
# Ревизия отрисовки вида сцены или правки: поменял, как они делаются, - подними,
# эталоны с ними пересоберутся (остальные - нет).
KIND_REV = {"lost_live": 3, "loud": 2, "lost_tiny": 2}


def case(name, title, dur, scenes=(), edits=(), events=()):
    """scenes: (начало, конец, вид[, параметры]); дыры заполняются игрой.
    edits: (вид, начало, конец[, параметр]) - что сделать с потоком:
      freeze - картинка стоит; fps N - настоящих кадров N в секунду ("j48" - 48 рвано);
      black - чёрный кадр; silence / loud - тишина / громко (+16 дБ);
      noise - порча битстрима P-кадров (ошибки декодера); drop - выброшенные P-кадры;
      bake - порча, «запечённая» в картинку (декодер не ругается).
    events: (тип, начало, конец, expect) - разметка для подсчёта."""
    sc, t = [], 0.0
    for s in sorted(scenes):
        if s[0] > t:
            sc.append((t, s[0], "game", {}))
        sc.append((s[0], s[1], s[2], s[3] if len(s) > 3 else {}))
        t = s[1]
    if t < dur:
        sc.append((t, dur, "game", {}))
    return {"name": name, "title": title, "duration": float(dur), "quality": "720p60",
            "scenes": [{"start": a, "end": b, "kind": k, "opt": o} for a, b, k, o in sc],
            "edits": [{"kind": e[0], "start": e[1], "end": e[2], "arg": e[3] if len(e) > 3 else None} for e in edits],
            "events": [{"type": e[0], "start": e[1], "end": e[2], "expect": e[3]} for e in events]}


CASES = [
    # --- должен прийти алерт ---
    case("freeze_2s5", "Фриз 2,5 с в игре", 50, edits=[("freeze", 25, 27.5)], events=[("freeze", 25, 27.5, "alert")]),
    case("freeze_4s", "Фриз 4 с в игре", 50, edits=[("freeze", 25, 29)], events=[("freeze", 25, 29, "alert")]),
    case("freeze_10s", "Фриз 10 с в игре", 55, edits=[("freeze", 25, 35)], events=[("freeze", 25, 35, "alert")]),
    case("black_5s", "Чёрный экран 5 с", 50, scenes=[(25, 30, "black")], events=[("black", 25, 30, "alert")]),
    case("game_lost_quiet", "Пропала игра, вебка без движения", 80, scenes=[(25, 65, "lost_quiet")],
         events=[("game_lost", 25, 65, "alert")]),
    case("game_lost_live", "Пропала игра, живая вебка (шум, покачивание)", 80, scenes=[(25, 65, "lost_live")],
         events=[("game_lost", 25, 65, "alert")]),
    # Вебка ~0,9% кадра на чёрном (strogo 20.10: 99% тёмных): freezedetect и blackdetect срабатывают оба;
    # «Пропала картинка игры» должна прийти одна, «Чёрного экрана» быть не должно (1.25.0).
    case("game_lost_99", "Пропала игра, вебка ~1% кадра (99% тёмных)", 80, scenes=[(25, 65, "lost_tiny")],
         events=[("game_lost", 25, 65, "alert"), ("black", 25, 65, "none")]),
    case("game_lost_active", "Пропала игра, вебка с сильным движением", 80, scenes=[(25, 65, "lost_active")],
         events=[("game_lost", 25, 65, "alert")]),
    case("lowfps_40", "Низкий FPS: 40 к/с в игре 60 с", 100, edits=[("fps", 20, 80, 40)], events=[("low_fps", 20, 80, "alert")]),
    case("lowfps_48j", "48 к/с рвано, 60 с (выше порога 45 с 1.28.0, было ниже 50)", 100, edits=[("fps", 20, 80, "j48")], events=[("low_fps", 20, 80, "none")]),
    case("lowfps_30", "Низкий FPS: 30 к/с в игре 60 с", 100, edits=[("fps", 20, 80, 30)], events=[("low_fps", 20, 80, "alert")]),
    case("lowfps_20", "Низкий FPS: 20 к/с в игре 60 с", 100, edits=[("fps", 20, 80, 20)], events=[("low_fps", 20, 80, "alert")]),
    case("corrupt_noise", "Ошибки декодера: порча P-кадров 1 с", 45, edits=[("noise", 25, 26)],
         events=[("corruption", 25, 26, "alert")]),
    # С -err_detect explode (до исправления 21.10) детектор после потери кадров вставал
    # до конца подключения; фриз через 15 с проверяет, что он работает дальше.
    case("corrupt_drop", "Потеря кадров (выброшены P-кадры 0,5 с), потом фриз", 60,
         edits=[("drop", 25, 25.5), ("freeze", 40, 45)],
         events=[("corruption", 25, 25.5, "alert"), ("freeze", 40, 45, "alert")]),
    case("corrupt_baked", "Рассыпание, запечённое в картинку, 1 с", 45, edits=[("bake", 25, 26)],
         events=[("corruption", 25, 26, "alert")]),
    case("silence_25s", "Пропал звук на 25 с", 60, edits=[("silence", 20, 45)], events=[("no_audio", 20, 45, "alert")]),
    case("loud_6s", "Слишком громко 6 с", 45, edits=[("loud", 25, 31)], events=[("too_loud", 25, 31, "alert")]),
    case("head_hand", "«Голова рука» 25 с без звука", 70, scenes=[(25, 50, "head_hand")], edits=[("silence", 25, 50)],
         events=[("head_hand", 25, 50, "alert"), ("no_audio", 25, 50, "none")]),
    # --- алерта быть не должно ---
    case("normal", "Обычная игра", 45),
    case("freeze_1s", "Фриз 1 с (короче порога)", 45, edits=[("freeze", 25, 26)], events=[("freeze", 25, 26, "none")]),
    case("black_1s8", "Затемнение 1,8 с (короче порога)", 45, scenes=[(25, 26.8, "black")], events=[("black", 25, 26.8, "none")]),
    case("lowfps_52", "52 к/с (выше порога 45; было ниже старых 54 и 50)", 100, edits=[("fps", 20, 80, 52)], events=[("low_fps", 20, 80, "none")]),
    case("lowfps_56", "56 к/с (выше порога 45)", 100, edits=[("fps", 20, 80, 56)], events=[("low_fps", 20, 80, "none")]),
    case("lowfps_20_short", "20 к/с, но только 20 с", 70, edits=[("fps", 20, 40, 20)], events=[("low_fps", 20, 40, "none")]),
    case("silence_10s", "Тишина 10 с (короче порога)", 45, edits=[("silence", 20, 30)], events=[("no_audio", 20, 30, "none")]),
    case("table", "Таблица результатов 40 с", 70, scenes=[(20, 60, "table")]),
    case("player_idle", "Игрок стоит: движется только угол кадра, 15 к/с", 90, scenes=[(20, 80, "idle")]),
    case("table_anim", "Таблица результатов с анимацией в углу 12 к/с, 40 с", 70, scenes=[(20, 60, "table_anim")]),
    case("promo_24", "Промо-ролик 24 к/с, 60 с", 90, scenes=[(20, 80, "promo", {"phase": 0})]),
    case("promo_still_x2", "Промо со стоп-кадром 3 с, показан дважды", 100,
         scenes=[(20, 35, "promo", {"phase": 0, "still": [5, 8]}), (55, 70, "promo", {"phase": 0, "still": [5, 8]})],
         events=[("freeze", 25, 28, "none"), ("freeze", 60, 63, "none")]),
    # Чёрный -> белый - самая сильная смена кадра, какая бывает: scdet 85,5 (порог
    # «рассыпания» 92 недостижим в видео с яркостью 16-235).
    case("hard_cuts", "Жёсткие склейки и вспышки", 60,
         scenes=[(20, 23, "negate"), (26, 29, "negate"), (32, 35, "negate"), (38, 38.3, "white"),
                 (41, 44, "negate"), (46.5, 47, "black"), (47, 47.3, "white")]),
    case("dark_scene", "Тёмная сцена в игре 25 с", 50, scenes=[(20, 45, "dark")]),
]


def spec_hash(c):
    blob = json.dumps({k: c[k] for k in ("duration", "scenes", "edits")}, sort_keys=True)
    revs = sorted({f'{x["kind"]}:{KIND_REV[x["kind"]]}' for x in c["scenes"] + c["edits"] if x["kind"] in KIND_REV})
    if revs:
        blob += "|" + ",".join(revs)
    blob += f"|{GEN_VERSION}|{GAME}|{ENC}|{AENC}|{TSOUT}"
    if any(s["kind"] == "promo" for s in c["scenes"]):
        blob += "|" + PROMO
    if any(s["kind"] == "head_hand" for s in c["scenes"]):
        blob += hashlib.sha256(open(HEAD_HAND, "rb").read()).hexdigest()
    return hashlib.sha256(blob.encode()).hexdigest()[:16]


def run(cmd, timeout=1800):
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd[:12])}...: {r.stderr.strip()[-600:]}")
    return r


def fresh(path, definition):
    """Исходник есть и собран по этому же описанию (<файл>.def рядом)."""
    df = path + ".def"
    return os.path.exists(path) and os.path.exists(df) and open(df).read() == definition


def build_sources(d):
    src = os.path.join(d, "src")
    os.makedirs(src, exist_ok=True)
    game = os.path.join(src, "game.mkv")
    if not fresh(game, f"{GAME}|{GAME_SRC_SECONDS}"):
        print(f"исходник игры ({GAME_SRC_SECONDS} с, один раз, ~3 мин)...", flush=True)
        run(FF + ["-f", "lavfi", "-t", str(GAME_SRC_SECONDS), "-i", GAME, "-c:v", "libx264", "-preset", "ultrafast",
                  "-crf", "16", "-g", "30", "-pix_fmt", "yuv420p", "-threads", "2", game + ".tmp.mkv"])
        os.replace(game + ".tmp.mkv", game)
        open(game + ".def", "w").write(f"{GAME}|{GAME_SRC_SECONDS}")
    promo = os.path.join(src, "promo.mkv")
    if not fresh(promo, f"{PROMO}|{PROMO_SRC_SECONDS}"):
        run(FF + ["-f", "lavfi", "-t", str(PROMO_SRC_SECONDS), "-i", PROMO, "-c:v", "libx264", "-preset", "ultrafast",
                  "-crf", "16", "-g", "24", "-pix_fmt", "yuv420p", "-threads", "2", promo + ".tmp.mkv"])
        os.replace(promo + ".tmp.mkv", promo)
        open(promo + ".def", "w").write(f"{PROMO}|{PROMO_SRC_SECONDS}")
    for name, t, vf in (("still.png", 40, None), ("webcam.png", 80, "scale=320:180")):
        p = os.path.join(src, name)
        if not os.path.exists(p):
            run(FF + ["-ss", str(t), "-i", game, "-frames:v", "1"] + (["-vf", vf] if vf else []) + [p])
    return src


def keep_expr(arg):
    """Какие кадры оставить, чтобы настоящих было arg в секунду (из 60)."""
    if arg == "j48":
        return "gte(random(0),0.2)"
    n = int(arg)
    return f"not(eq(floor(n*{n}/60),floor((n-1)*{n}/60)))"


def scene_filter(i, s, src, inputs):
    """Цепочка фильтров сцены -> [s<i>], 1280x720, 60 к/с, ровно её длительность."""
    a, b, k, o = s["start"], s["end"], s["kind"], s["opt"]
    d = b - a
    tail = f"fps=60,format=yuv420p,setsar=1[s{i}]"

    def inp(args):
        inputs.append(args)
        return len(inputs) - 1

    game = lambda: inp(["-ss", f"{a:.3f}", "-t", f"{d:.3f}", "-i", os.path.join(src, "game.mkv")])
    still = lambda path: inp(["-loop", "1", "-framerate", "60", "-t", f"{d:.3f}", "-i", path])
    if k == "game":
        return f"[{game()}:v]setpts=PTS-STARTPTS,{tail}"
    if k == "negate":
        return f"[{game()}:v]setpts=PTS-STARTPTS,negate,{tail}"
    if k == "dark":
        return f"[{game()}:v]setpts=PTS-STARTPTS,colorlevels=romax=0.18:gomax=0.18:bomax=0.18,{tail}"
    if k in ("black", "white"):
        return f"color=c={k}:s={W}x{H}:r=60:d={d:.3f},{tail}"
    if k == "table":
        boxes = ",".join(f"drawbox=x=200:y={110 + r * 52}:w=880:h=40:color=0x1b3a5a:t=fill,"
                         f"drawbox=x=230:y={120 + r * 52}:w={120 + (r * 37) % 200}:h=20:color=0xd8e2ef:t=fill,"
                         f"drawbox=x=900:y={120 + r * 52}:w=60:h=20:color=0xf4d35e:t=fill" for r in range(10))
        return (f"color=c=0x0d1b2a:s={W}x{H}:r=60:d={d:.3f},drawbox=x=200:y=40:w=880:h=50:color=0x3a6ea5:t=fill,"
                f"{boxes},drawbox=x=1180:y=40:w=40:h=24:color=0xe63946:t=fill:enable='lt(mod(t,1),0.5)',{tail}")
    if k == "table_anim":
        # таблица результатов и анимация (логотип) 120x120 с 12 к/с в левом верхнем углу
        base = scene_filter(i, {**s, "kind": "table"}, src, inputs).rsplit(",fps=60", 1)[0].replace(f"[s{i}]", "")
        fg = inp(["-f", "lavfi", "-t", f"{d:.3f}", "-i", "testsrc2=s=120x120:r=12"])
        return f"{base}[tb{i}];[{fg}:v]format=yuv420p[fg{i}];[tb{i}][fg{i}]overlay=x=40:y=30:shortest=1,{tail}"
    if k == "idle":
        bg = still(os.path.join(src, "still.png"))
        fg = inp(["-f", "lavfi", "-t", f"{d:.3f}", "-i", "testsrc2=s=160x160:r=15"])
        return f"[{bg}:v]format=yuv420p[bg{i}];[{fg}:v]format=yuv420p[fg{i}];[bg{i}][fg{i}]overlay=x=980:y=440:shortest=1,{tail}"
    if k == "lost_tiny":
        cam = f"[{still(os.path.join(src, 'webcam.png'))}:v]scale=120:68,format=yuv420p[cam{i}]"
        return (f"{cam};color=c=black:s={W}x{H}:r=60:d={d:.3f}[bk{i}];[bk{i}][cam{i}]overlay=x={W - 140}:y={H - 88}:shortest=1,{tail}")
    if k in ("lost_quiet", "lost_live", "lost_active"):
        if k == "lost_quiet":
            cam = f"[{still(os.path.join(src, 'webcam.png'))}:v]format=yuv420p[cam{i}]"
        elif k == "lost_live":
            # шум матрицы и «голова», которая медленно покачивается (40x40, ±20 px за 3 с):
            # разница кадров между -64 и -60 дБ - фриз есть при -60, нет при -64 (как в бою)
            head = inp(["-f", "lavfi", "-t", f"{d:.3f}", "-i", "color=c=0xc08a6a:s=40x40:r=60"])
            cam = (f"[{still(os.path.join(src, 'webcam.png'))}:v]format=yuv420p[cb{i}];[{head}:v]format=yuv420p[hd{i}];"
                   f"[cb{i}][hd{i}]overlay=x='140+20*sin(2*PI*t/3)':y=60:shortest=1,noise=alls=3:allf=t,format=yuv420p[cam{i}]")
        else:
            cam = f"[{game()}:v]setpts=PTS-STARTPTS,scale=320:180,format=yuv420p[cam{i}]"
        return (f"{cam};color=c=black:s={W}x{H}:r=60:d={d:.3f}[bk{i}];[bk{i}][cam{i}]overlay=x={W - 340}:y={H - 200}:shortest=1,"
                f"drawbox=x=24:y=24:w=150:h=46:color=0xd62828:t=fill,{tail}")
    if k == "head_hand":
        return f"[{still(HEAD_HAND)}:v]scale={W}:{H},{tail}"
    if k == "promo":
        p = inp(["-ss", f"{o.get('phase', 0):.3f}", "-t", f"{d:.3f}", "-i", os.path.join(src, "promo.mkv")])
        sel = ""
        if "still" in o:
            sa, sb = o["still"]
            sel = f"select='lt(t,{sa})+gte(t,{sb})',"
        return f"[{p}:v]setpts=PTS-STARTPTS,{sel}{tail}"
    raise ValueError("неизвестная сцена " + k)


def build_case(c, src, tmp):
    inputs, chains = [], []
    for i, s in enumerate(c["scenes"]):
        chains.append(scene_filter(i, s, src, inputs))
    n = len(c["scenes"])
    post = []
    drops = [e for e in c["edits"] if e["kind"] in ("freeze", "fps")]
    if drops:
        terms = []
        for e in drops:
            out = f"lt(t,{e['start']})+gte(t,{e['end']})"
            if e["kind"] == "fps":
                out += "+" + keep_expr(e["arg"])
            terms.append(f"gt({out},0)")
        post.append("select='" + "*".join(terms) + "',fps=60")
    for e in c["edits"]:
        if e["kind"] == "black":
            post.append(f"drawbox=x=0:y=0:w=iw:h=ih:color=black:t=fill:enable='gte(t,{e['start']})*lt(t,{e['end']})'")
    post.append("format=yuv420p")
    chains.append("".join(f"[s{i}]" for i in range(n)) + f"concat=n={n}:v=1:a=0," + ",".join(post) + "[v]")
    ai = len(inputs)
    inputs.append(["-f", "lavfi", "-t", f"{c['duration']:.3f}", "-i", "sine=frequency=440:sample_rate=48000"])
    afx = ["aformat=channel_layouts=stereo"]
    for e in c["edits"]:
        if e["kind"] in ("silence", "loud"):
            vol = "0" if e["kind"] == "silence" else "19dB"   # тон -24 дБ -> -5 дБ (порог -8)
            afx.append(f"volume=volume={vol}:enable='gte(t,{e['start']})*lt(t,{e['end']})'")
    chains.append(f"[{ai}:a]" + ",".join(afx) + "[a]")
    clean = os.path.join(tmp, "clean.ts")
    cmd = FF + [x for args in inputs for x in args] + ["-filter_complex", ";".join(chains), "-map", "[a]", "-map", "[v]",
                                                       "-t", f"{c['duration']:.3f}"] + ENC + AENC + TSOUT + [clean]
    run(cmd)
    out = clean
    bsf = [e for e in c["edits"] if e["kind"] in ("noise", "drop", "bake")]
    if bsf:
        first = run(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries", "packet=pts_time",
                     "-read_intervals", "%+#1", "-of", "csv=p=0", clean]).stdout.split()[0].strip(",")
        off = float(first)
        noise, drop = [], []
        for e in bsf:
            w = f"between(pts*tb,{e['start'] + off:.3f},{e['end'] + off:.3f})*not(key)"
            (drop if e["kind"] == "drop" else noise).append(w)
        opts = []
        if noise:
            opts.append("amount='if(" + "+".join(noise) + ",2000,0)'")
        if drop:
            opts.append("drop='" + "+".join(drop) + "'")
        noisy = os.path.join(tmp, "noisy.ts")
        run(FF + ["-copyts", "-i", clean, "-map", "0", "-c", "copy", "-bsf:v", "noise=" + ":".join(opts)] + TSKEEP[1:] + [noisy])
        out = noisy
        if any(e["kind"] == "bake" for e in bsf):
            baked = os.path.join(tmp, "baked.ts")
            run(FF + ["-copyts", "-i", noisy, "-map", "0:a", "-map", "0:v", "-c:a", "copy"] + ENC + TSKEEP[1:] + [baked])
            out = baked
    return out


ERR = re.compile(r"concealing bitstream errors|corrupt decoded frame|error while decoding")


def verify(c, ts):
    """Независимый проход ffmpeg по готовому эталону: есть ли в потоке то, что в разметке."""
    vf = "freezedetect=n=-60dB:d=2,blackdetect=d=1:pic_th=0.99,scdet=threshold=15,mpdecimate,showinfo"
    af = ("silencedetect=noise=-50dB:d=5,aresample=48000,asetnsamples=n=24000:p=1,astats=metadata=1:reset=1,"
          "ametadata=mode=print:key=lavfi.astats.Overall.RMS_level")
    try:
        r = subprocess.run(["timeout", "-s", "KILL", "300", "nice", "-n", "19", "ffmpeg", "-nostdin", "-hide_banner",
                            "-loglevel", "info", "-threads", "2", "-i", ts, "-vf", vf, "-af", af, "-f", "null", "-"],
                           capture_output=True, text=True, errors="replace", timeout=320)
        log = r.stderr
    except subprocess.TimeoutExpired:
        return {"ok": False, "problems": ["проверка не уложилась в 5 мин"]}
    freezes, blacks, sil, cuts, frames, errs, rms = [], [], [], [], [], [], []
    last_pts = 0.0
    fstart = sstart = None
    for line in log.splitlines():
        if "freeze_start:" in line:
            fstart = float(line.rsplit(":", 1)[1])
        elif "freeze_end:" in line and fstart is not None:
            freezes.append([round(fstart, 2), round(float(line.rsplit(":", 1)[1]), 2)])
            fstart = None
        elif "black_start:" in line:
            m = re.search(r"black_start:([\d.]+) black_end:([\d.]+)", line)
            if m:
                blacks.append([round(float(m.group(1)), 2), round(float(m.group(2)), 2)])
        elif "silence_start:" in line:
            sstart = float(line.rsplit(":", 1)[1])
        elif "silence_end:" in line and sstart is not None:
            sil.append([round(sstart, 2), round(float(line.split("silence_end:")[1].split("|")[0]), 2)])
            sstart = None
        elif "lavfi.scd.score:" in line:
            m = re.search(r"lavfi\.scd\.score: ([\d.]+), lavfi\.scd\.time: ([\d.]+)", line)
            if m and float(m.group(1)) > 50:
                cuts.append([round(float(m.group(2)), 2), round(float(m.group(1)), 1)])
        elif "pts_time:" in line and "showinfo" in line:
            frames.append(float(line.split("pts_time:")[1].split()[0]))
        elif "pts_time:" in line and "ametadata" in line:
            m = re.search(r"pts_time:([\d.]+)", line)
            if m:
                last_pts = float(m.group(1))
        elif "lavfi.astats.Overall.RMS_level=" in line:
            v = line.split("=", 1)[1].strip()
            rms.append((last_pts, -999.0 if "inf" in v else float(v)))
        if ERR.search(line):
            errs.append(line[:120])
    if fstart is not None:
        freezes.append([round(fstart, 2), None])
    if sstart is not None:
        sil.append([round(sstart, 2), None])
    t0 = frames[0] if frames else 0.0

    def fps(a, b):
        k = sum(1 for t in frames if a <= t - t0 < b)
        return round(k / (b - a), 1) if b > a else 0.0

    problems = []
    if not frames or frames[-1] - t0 < c["duration"] - 1:
        problems.append(f"видео короче эталона: кадры до {frames[-1] - t0 if frames else 0:.1f} с из {c['duration']:g}")

    def near(lst, a, tol):
        return any(abs(x[0] - a) <= tol for x in lst)

    covered = []
    for e in c["edits"]:
        a, b, k = e["start"], e["end"], e["kind"]
        if k == "freeze":
            # Картинка стоит - по mpdecimate (настоящих кадров нет; первые 0,6 с кодер
            # ещё дорисовывает детали). Что из этого видит freezedetect - в measured.
            covered.append((a, b))
            real = sum(1 for t in frames if a + 0.6 <= t - t0 < b - 0.05)
            if real > 2:
                problems.append(f"фриз {a}-{b}: в потоке {real} настоящих кадров")
            if b - a < 1.95 and any(x[0] < b and (x[1] or 1e9) > a for x in freezes):
                problems.append(f"короткий фриз {a}-{b}: freezedetect видит фриз")
        elif k == "black":
            covered.append((a, b))
            if b - a >= 1 and not near(blacks, a, 0.25):
                problems.append(f"чёрный {a}-{b}: blackdetect его не видит")
        elif k == "fps":
            want = 48 if e["arg"] == "j48" else int(e["arg"])
            got = fps(a + 1, b - 1)
            if abs(got - want) > (5 if e["arg"] == "j48" else 3):
                problems.append(f"{want} к/с в {a}-{b}: после mpdecimate {got}")
        elif k == "loud":
            inside = [v for t, v in rms if a + 0.5 <= t <= b - 0.5]
            if not inside or min(inside) <= -7:
                problems.append(f"громко {a}-{b}: RMS {min(inside) if inside else '?'} дБ, нужно выше -7 (порог -8)")
        elif k == "silence":
            if b - a >= 5 and not near(sil, a, 0.3):
                problems.append(f"тишина {a}-{b}: silencedetect её не видит")
        elif k == "noise":
            if not errs:
                problems.append(f"порча {a}-{b}: декодер не ругается")
        elif k == "bake":
            if errs:
                problems.append(f"запечённая порча {a}-{b}: декодер ругается ({len(errs)} строк)")
    for s in c["scenes"]:
        a, b, k = s["start"], s["end"], s["kind"]
        if k == "black" and b - a >= 1 and not near(blacks, a, 0.25):
            problems.append(f"чёрный {a}-{b}: blackdetect его не видит")
        if k in STATIC or (k == "promo" and "still" in s["opt"]):
            covered.append((a, b))
    for f in freezes:
        if not any(a - 0.3 <= f[0] <= b for a, b in covered):
            problems.append(f"лишний фриз в потоке с {f[0]} с")
    black_at = [s["start"] for s in c["scenes"] if s["kind"] in ("black", "lost_tiny")] + [e["start"] for e in c["edits"] if e["kind"] == "black"]
    for bl in blacks:
        if not any(abs(a - bl[0]) <= 0.3 for a in black_at):
            problems.append(f"лишняя чернота в потоке с {bl[0]} с")
    if not any(e["kind"] in ("noise", "drop") for e in c["edits"]) and errs:
        problems.append(f"ошибки декодера без порчи ({len(errs)} строк)")
    outside = [v for t, v in rms if v > -999 and not any(e["start"] - 1 <= t <= e["end"] + 1 for e in c["edits"])]
    meas = {"rms_db": round(statistics.median(outside), 1) if outside else None, "freezes": freezes, "blacks": blacks, "silences": sil, "cuts_over_50": cuts, "decode_errors": len(errs),
            "fps_by_10s": [fps(t, min(t + 10, c["duration"])) for t in range(0, int(c["duration"]), 10)]}
    return {"ok": not problems, "problems": problems, "measured": meas}


def content_scenes(c):
    """Сцены для подмены vision: что на экране, порча - поверх (glitch)."""
    out = [{"start": s["start"], "end": s["end"], "content": CONTENT[s["kind"]]} for s in c["scenes"]]
    for e in c["edits"]:
        if e["kind"] in ("noise", "bake", "drop"):
            # картинка испорчена до ближайшего ключевого кадра (раз в 2 с) и чуть дольше
            a, b = e["start"], e["end"] + 2.5
            res = []
            for s in out:
                if s["end"] <= a or s["start"] >= b:
                    res.append(s)
                    continue
                if s["start"] < a:
                    res.append({**s, "end": a})
                if s["end"] > b:
                    res.append({**s, "start": b})
            res.append({"start": a, "end": b, "content": "glitch"})
            out = sorted(res, key=lambda x: x["start"])
    return out


def make(c, d, src, force):
    ts, js = os.path.join(d, c["name"] + ".ts"), os.path.join(d, c["name"] + ".json")
    h = spec_hash(c)
    if not force and os.path.exists(ts) and os.path.exists(js):
        try:
            meta = json.load(open(js, encoding="utf-8"))
        except ValueError:
            meta = {}
        if meta.get("spec_hash") == h:
            # Видео то же; разметка (подпись, expect) могла поменяться - её берём
            # из CASES, иначе прогон считает по старой (1.28.0: lowfps_48j).
            if meta.get("title") != c["title"] or meta.get("events") != c["events"]:
                meta["title"], meta["events"] = c["title"], c["events"]
                with open(js + ".tmp", "w", encoding="utf-8") as f:
                    json.dump(meta, f, ensure_ascii=False, indent=1)
                os.replace(js + ".tmp", js)
                return c["name"], "разметка обновлена", None
            return c["name"], "есть", None
    tmp = os.path.join(d, ".tmp." + c["name"])
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    try:
        out = build_case(c, src, tmp)
        ver = verify(c, out)
        os.replace(out, ts)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    meta = {k: c[k] for k in ("name", "title", "duration", "quality", "events", "edits")}
    meta["scenes"] = content_scenes(c)
    meta["spec_hash"] = h
    meta["verify"] = ver
    with open(js + ".tmp", "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False, indent=1)
    os.replace(js + ".tmp", js)
    return c["name"], "собран", ver


def main():
    args = sys.argv[1:]
    if not args or args[0].startswith("-") and args[0] != "--list":
        sys.exit(__doc__)
    if "--list" in args:
        for c in CASES:
            print(f"{c['name']:<16} {c['duration']:>5.0f} с  {c['title']}")
        return 0
    d = os.path.abspath(args[0])
    jobs, force, names, i = 2, False, [], 1
    while i < len(args):
        if args[i] == "--jobs":
            jobs = int(args[i + 1])
            i += 2
            continue
        if args[i] == "--force":
            force = True
        else:
            names.append(args[i])
        i += 1
    known = {c["name"]: c for c in CASES}
    bad = [n for n in names if n not in known]
    if bad:
        sys.exit("нет таких эталонов: " + " ".join(bad))
    todo = [known[n] for n in names] if names else CASES
    os.makedirs(d, exist_ok=True)
    src = build_sources(d)
    fail = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = [ex.submit(make, c, d, src, force) for c in todo]
        for f in concurrent.futures.as_completed(futs):
            try:
                name, what, ver = f.result()
            except Exception as e:  # noqa: BLE001 - показать и идти дальше
                print(f"  FAIL сборка: {e}", flush=True)
                fail = 1
                continue
            if ver is None:
                continue
            mark = "ок" if ver["ok"] else "НЕ ТАКОЙ, КАК В РАЗМЕТКЕ: " + "; ".join(ver["problems"])
            print(f"  {name:<16} {what}: {mark}", flush=True)
            if not ver["ok"]:
                fail = 1
    return fail


if __name__ == "__main__":
    sys.exit(main())
