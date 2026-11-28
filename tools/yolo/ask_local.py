#!/usr/bin/env python3
"""Узкий вопрос «да/нет» локальной модели по части размеченных кадров: поиск систематических ошибок разметки.

  python3 -I tools/yolo/ask_local.py labels.csv break_question.txt answers.csv \
      [--channel cs2_paragon_ru,cs2_paragon_ru2] [--label GAME] [--map СТАРОЕ=НОВОЕ] [--limit N] [--workers 4]

Зачем: если локальная модель при разметке систематически ошибается на каком-то виде экрана
(например, называет игрой перерыв с окном игры и таймером), обученная YOLO перенимает ошибку и
disagree.py её не находит - модель согласна с разметкой. Узкий вопрос про этот вид экрана
находит кандидатов, их проверяет человек (review_artifact.py --only).
Вопрос - текстовый файл, ответ модели - YES или NO. В answers.csv пишется path,channel,time,answer;
можно прерывать и запускать снова, готовые кадры пропускаются. Запуск - как у label_local.py,
на машине с `ollama serve`.
"""
import argparse, csv, os, sys, threading
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from label_local import ask  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("labels", help="CSV с колонками path, channel, time, label (labels_all.csv и т.п.)")
    ap.add_argument("question", help="файл с вопросом, ответ на который YES или NO")
    ap.add_argument("out")
    ap.add_argument("--channel", default="", help="только эти каналы, через запятую")
    ap.add_argument("--label", default="", help="только кадры с этой меткой (GAME или NO_GAME)")
    ap.add_argument("--model", default="qwen2.5vl:7b")
    ap.add_argument("--map", default="", help="СТАРОЕ=НОВОЕ начало пути к кадрам")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--workers", type=int, default=4)
    a = ap.parse_args()
    question = open(a.question, encoding="utf-8").read().strip()
    channels = {c for c in a.channel.split(",") if c}
    old, _, new_prefix = a.map.partition("=")

    done = set()
    if os.path.exists(a.out):
        done = {r["path"] for r in csv.DictReader(open(a.out, newline=""))}
    todo = [r for r in csv.DictReader(open(a.labels, newline=""))
            if (not channels or r["channel"] in channels) and (not a.label or r["label"] == a.label)
            and r["path"] not in done]
    if a.limit:
        todo = todo[: a.limit]
    print(f"к вопросу {len(todo)} кадров (уже есть {len(done)})", flush=True)
    new = not os.path.exists(a.out)
    out = open(a.out, "a", newline="")
    w = csv.writer(out)
    if new:
        w.writerow(["path", "channel", "time", "answer"])
    lock = threading.Lock()
    n = {"YES": 0, "NO": 0, "?": 0}

    def work(r):
        p = new_prefix + r["path"][len(old):] if old and r["path"].startswith(old) else r["path"]
        txt = ask(a.model, p, question) if os.path.exists(p) else "ERROR нет файла"
        ans = "YES" if txt.startswith("YES") else "NO" if txt.startswith("NO") else "?"
        with lock:
            n[ans] += 1
            if ans == "?":
                print(f"  не разобран ответ для {p}: {txt[:60]!r}", flush=True)
                return
            w.writerow([r["path"], r["channel"], r["time"], ans])
            out.flush()
            if sum(n.values()) % 500 == 0:
                print(f"  {sum(n.values())}/{len(todo)}: {n}", flush=True)

    with ThreadPoolExecutor(a.workers) as ex:
        list(ex.map(work, todo))
    out.close()
    print(f"готово: {n}")


if __name__ == "__main__":
    main()
