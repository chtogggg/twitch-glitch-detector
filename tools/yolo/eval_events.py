"""Что сделала бы локальная модель с прошлыми событиями «Низкий FPS» детектора.

Запуск (python с onnxruntime и PIL):
    python3 -I tools/yolo/eval_events.py [--detectors /opt/glitch-detector/detectors]
        [--model models/game_cls.onnx] [--min 0.9] [--csv out.csv]

По каждому событию low_fps_* (кадры screenshot*.jpg, вердикт vision_verdict.txt) - средняя
вероятность «не игра», как у детектора (LOW_FPS_LOCAL_MODEL_RULE). Печатает, сколько
событий модель отсекла бы, по вердиктам vision, и список подтверждённых vision
(REAL_FREEZE, GLITCH), которые она отсекла бы: эти кадры надо посмотреть глазами - нет ли
среди них живой игры. Порог по умолчанию - как в детекторе.
"""
import argparse
import csv
import glob
import os
import sys
from collections import Counter

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "models"))
import game_cls  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--detectors", default="/opt/glitch-detector/detectors")
ap.add_argument("--model", default=os.path.join(os.path.dirname(game_cls.__file__), "game_cls.onnx"))
ap.add_argument("--min", type=float, default=0.9, help="порог средней вероятности «не игра»")
ap.add_argument("--csv", help="записать все события с ответами модели")
a = ap.parse_args()

sess, game, size, fit = game_cls.load(a.model)
inp = sess.get_inputs()[0].name
rows = []
for ev in sorted(glob.glob(os.path.join(a.detectors, "*", "glitch_events", "low_fps_*"))):
    try:
        verdict = open(os.path.join(ev, "vision_verdict.txt")).read().split(":", 1)[1].strip()
    except (OSError, IndexError):
        verdict = "?"
    shots = sorted(glob.glob(os.path.join(ev, "screenshot*.jpg")), key=lambda p: (len(p), p))
    nogame = []
    for p in shots:
        try:
            nogame.append(1 - float(sess.run(None, {inp: game_cls.prepare(p, size, fit)[None]})[0][0][game]))
        except Exception:
            pass
    mean = sum(nogame) / len(nogame) if nogame else None
    rows.append({"channel": ev.split(os.sep)[-3], "event": os.path.basename(ev), "verdict": verdict,
                 "alerted": int(os.path.exists(os.path.join(ev, ".alerted"))),
                 "nogame": "" if mean is None else f"{mean:.3f}",
                 "frames": ",".join(f"{x:.3f}" for x in nogame), "path": ev})

cut = [r for r in rows if r["nogame"] and float(r["nogame"]) >= a.min]
tot, cnt = Counter(r["verdict"] for r in rows), Counter(r["verdict"] for r in cut)
print(f"событий {len(rows)}, модель отсекла бы {len(cut)} (порог {a.min}), без ответа модели "
      f"{sum(1 for r in rows if not r['nogame'])}")
for v, n in tot.most_common():
    print(f"  {v:16s} {cnt[v]:5d} из {n}")
conf = [r for r in cut if r["verdict"] in ("REAL_FREEZE", "GLITCH")]
print(f"\nподтверждённые vision, но отсечённые моделью ({len(conf)}, ушло алертов "
      f"{sum(r['alerted'] for r in conf)}) - посмотреть, нет ли живой игры:")
for r in conf:
    print(f"  {r['nogame']}  {r['verdict']:11s} {r['path']}")
if a.csv:
    with open(a.csv, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]) if rows else ["event"])
        w.writeheader()
        w.writerows(rows)
