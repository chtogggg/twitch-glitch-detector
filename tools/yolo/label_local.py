#!/usr/bin/env python3
"""Разметка кадров локальной моделью через Ollama: тот же вопрос, что в label.py, но бесплатно.

  python3 -I tools/yolo/label_local.py all.csv labels_local.csv [--model qwen2.5vl:7b] [--rules local_rules.txt]
      [--map /opt/glitch-detector/detectors=/home/usr/glitch/detectors] [--limit N] [--workers 4]

Запускается на машине с видеокартой, где работает `ollama serve` (http://127.0.0.1:11434).
Список кадров - CSV от sample.py (для всех кадров: --per-channel 1000000). --map меняет начало
пути при чтении кадра, а в labels пишется исходный путь - файл сразу годится для review.py и
package.py на сервере. Можно прерывать и запускать снова: готовые кадры пропускаются.
Формат labels тот же, что у label.py: path, channel, game, time, label, kind.
"""
import argparse, base64, csv, json, os, sys, threading, time, urllib.request
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from label import PROMPT, parse  # noqa: E402 - вопрос и разбор ответа общие с label.py

OLLAMA = "http://127.0.0.1:11434/api/chat"


def ask(model, path, prompt=PROMPT):
    b64 = base64.b64encode(open(path, "rb").read()).decode()
    body = {
        "model": model, "stream": False, "think": False, "keep_alive": "30m",
        "options": {"temperature": 0, "num_predict": 12},
        "messages": [{"role": "user", "content": prompt, "images": [b64]}],
    }
    req = urllib.request.Request(OLLAMA, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    last = ""
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                d = json.load(r)
            return (d.get("message", {}).get("content") or "").strip().upper()
        except Exception as e:  # ollama перезапускается или занята
            last = type(e).__name__
        time.sleep(3 * (attempt + 1))
    return "ERROR " + last


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("sample")
    ap.add_argument("out")
    ap.add_argument("--model", default="qwen2.5vl:7b")
    ap.add_argument("--map", default="", help="СТАРОЕ=НОВОЕ начало пути к кадрам")
    ap.add_argument("--limit", type=int, default=0, help="разметить не больше N новых кадров (проба)")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--rules", default="", help="файл с уточнениями, дописывается к вопросу детектора")
    a = ap.parse_args()
    prompt = PROMPT + ("\n" + open(a.rules, encoding="utf-8").read().strip() if a.rules else "")
    old, _, new_prefix = a.map.partition("=")

    def local(p):
        return new_prefix + p[len(old):] if old and p.startswith(old) else p

    done = set()
    if os.path.exists(a.out):
        with open(a.out, newline="") as f:
            done = {r["path"] for r in csv.DictReader(f)}
    todo = [r for r in csv.DictReader(open(a.sample, newline="")) if r["path"] not in done]
    if a.limit:
        todo = todo[: a.limit]
    print(f"к разметке {len(todo)} кадров (уже есть {len(done)}), модель {a.model}", flush=True)
    new = not os.path.exists(a.out)
    out = open(a.out, "a", newline="")
    w = csv.writer(out)
    if new:
        w.writerow(["path", "channel", "game", "time", "label", "kind"])
    lock = threading.Lock()
    stats = {"n": 0, "err": 0, "t0": time.time()}

    def work(r):
        p = local(r["path"])
        if not os.path.exists(p):
            txt = "ERROR нет файла"
        else:
            txt = ask(a.model, p, prompt)
        label, kind = parse(txt)
        with lock:
            if label is None:
                stats["err"] += 1
                if stats["err"] <= 10:
                    print(f"  не разобран ответ для {p}: {txt[:60]!r}", flush=True)
                return
            w.writerow([r["path"], r["channel"], r["game"], r["time"], label, kind])
            out.flush()
            stats["n"] += 1
            if stats["n"] % 500 == 0:
                rate = stats["n"] / (time.time() - stats["t0"])
                left = (len(todo) - stats["n"]) / rate / 3600 if rate else 0
                print(f"  размечено {stats['n']}/{len(todo)}, {rate:.1f} кадр/с, осталось ~{left:.1f} ч", flush=True)

    with ThreadPoolExecutor(a.workers) as ex:
        list(ex.map(work, todo))
    out.close()
    print(f"готово: размечено {stats['n']}, ошибок {stats['err']}, за {(time.time() - stats['t0']) / 60:.0f} мин")


if __name__ == "__main__":
    main()
