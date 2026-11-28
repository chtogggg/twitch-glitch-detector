#!/usr/bin/env python3
"""Разметка кадров ИИ-моделью: «игра» / «не игра» (+ тип экрана для разбора баланса).

  python3 -I tools/yolo/label.py sample.csv labels.csv [--limit N] [--workers 4]

Берёт кадры из sample.csv (см. sample.py), спрашивает ту же модель, что и боевой детектор
(gpt-5.4-nano), и дописывает ответы в labels.csv. Можно прерывать и запускать снова: уже
размеченные кадры пропускаются. Ключ - из переменной OPENAI_API_KEY (с 2.0.0 в скрипте детектора
ключа нет, он в /etc/glitch-detector/env); нигде не печатается и не сохраняется.
Платно: ~0,0003 $ за кадр (замер боевых запросов), для 3000 кадров порядка 1 $.
"""
import argparse, base64, csv, json, os, sys, threading, time, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor

MODEL = "gpt-5.4-nano"

# Определение «игра идёт» - дословно из боевого вопроса детектора (шаг 1), чтобы разметка
# совпадала с тем, что сейчас решает vision.
PROMPT = (
    "Это кадр из живой Twitch-трансляции. Определи, ИДЁТ ЛИ ИГРА. "
    "Игра идёт, если главная часть экрана - картинка самой игры: геймплей, вид наблюдателя за матчем, "
    "повтор игрового момента, а также игровые экраны внутри матча (пауза, выбор героев/карт, скорборд, "
    "загрузка матча). Игра НЕ идёт, если на главной части экрана: студия, ведущие или комментаторы на камеру, "
    "интервью, видео с телефона или вертикальное видео, ролик или видеовставка не из игры, заставка "
    "(«скоро начнём», перерыв, технический перерыв), реклама на весь экран, рабочий стол, браузер или окно "
    "другого стрима или видеоплеера на рабочем столе (даже если в этом окне идёт игра), мультфильм, "
    "анимационная заставка или трейлер, стример общается на камеру без игры. "
    "Ответь двумя словами через пробел. Первое: GAME или NO_GAME. Второе - что на экране: "
    "GAMEPLAY (геймплей или вид наблюдателя), INGAME_MENU (пауза, выбор героев/карт, скорборд, загрузка), "
    "STUDIO (студия, ведущие, интервью), BREAK (заставка, перерыв), AD (реклама), CLIP (ролик, трейлер, "
    "нарезка не из игры), DESKTOP (рабочий стол, браузер), OTHER (всё остальное). "
    "Например: GAME GAMEPLAY или NO_GAME STUDIO. Только эти два слова."
)
KINDS = {"GAMEPLAY", "INGAME_MENU", "STUDIO", "BREAK", "AD", "CLIP", "DESKTOP", "OTHER"}


def get_key():
    k = os.environ.get("OPENAI_API_KEY", "").strip()
    if k:
        return k
    sys.exit("нет ключа OpenAI: задайте переменную OPENAI_API_KEY (в скрипте детектора ключа больше нет)")


def ask(key, path, model=MODEL):
    b64 = base64.b64encode(open(path, "rb").read()).decode()
    body = {
        "model": model, "max_completion_tokens": 32, "reasoning_effort": "none",
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": PROMPT},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b64}},
        ]}],
    }
    req = urllib.request.Request("https://api.openai.com/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    last = ""
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                d = json.load(r)
            txt = (d["choices"][0]["message"].get("content") or "").strip().upper()
            return txt, d.get("usage", {})
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}"
            if e.code in (401, 403, 404):  # ключ или модель - повтор не поможет
                sys.exit(f"OpenAI отказал ({last}); проверьте ключ и модель")
        except Exception as e:  # сеть, таймаут
            last = type(e).__name__
        time.sleep(2 * (attempt + 1))
    return "ERROR " + last, {}


def parse(txt):
    w = txt.replace(",", " ").split()
    if len(w) >= 2 and w[0] in ("GAME", "NO_GAME") and w[1] in KINDS:
        return w[0], w[1]
    if w and w[0] in ("GAME", "NO_GAME"):
        return w[0], "OTHER"
    return None, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("sample")
    ap.add_argument("out")
    ap.add_argument("--limit", type=int, default=0, help="разметить не больше N новых кадров (проба)")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--model", default=MODEL, help="модель OpenAI (по умолчанию - как в детекторе)")
    a = ap.parse_args()
    key = get_key()
    done = set()
    if os.path.exists(a.out):
        with open(a.out, newline="") as f:
            done = {r["path"] for r in csv.DictReader(f)}
    todo = [r for r in csv.DictReader(open(a.sample, newline="")) if r["path"] not in done]
    if a.limit:
        todo = todo[: a.limit]
    print(f"к разметке {len(todo)} кадров (уже есть {len(done)})", flush=True)
    new = not os.path.exists(a.out)
    out = open(a.out, "a", newline="")
    w = csv.writer(out)
    if new:
        w.writerow(["path", "channel", "game", "time", "label", "kind"])
    lock = threading.Lock()
    stats = {"n": 0, "err": 0, "tok_in": 0, "tok_out": 0}

    def work(r):
        txt, usage = ask(key, r["path"], a.model)
        label, kind = parse(txt)
        with lock:
            stats["tok_in"] += usage.get("prompt_tokens", 0)
            stats["tok_out"] += usage.get("completion_tokens", 0)
            if label is None:
                stats["err"] += 1
                return
            w.writerow([r["path"], r["channel"], r["game"], r["time"], label, kind])
            out.flush()
            stats["n"] += 1
            if stats["n"] % 100 == 0:
                print(f"  размечено {stats['n']}", flush=True)

    with ThreadPoolExecutor(a.workers) as ex:
        list(ex.map(work, todo))
    out.close()
    print(f"готово: размечено {stats['n']}, ошибок {stats['err']}, токенов вход/выход {stats['tok_in']}/{stats['tok_out']}")


if __name__ == "__main__":
    main()
