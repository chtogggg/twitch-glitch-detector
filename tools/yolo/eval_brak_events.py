"""Что сделала бы локальная модель «брак / ок» с прошлыми событиями «Возможное рассыпание».

Запуск (python с onnxruntime и PIL):
    python3 -I tools/yolo/eval_brak_events.py [--detectors /opt/glitch-detector/detectors]
        [--model models/brak_cls.onnx] [--max 0.1] [--csv out.csv]

По каждому событию corruption_visual_* (кадр screenshot.jpg, вердикт vision_verdict.txt) -
вероятность «брака», как у детектора (CORRUPTION_LOCAL_MODEL_RULE). Печатает, как она
распределена по вердиктам vision, сколько событий модель отсекла бы при пороге --max и
каждом из нескольких порогов, и список подтверждённых vision (GLITCH, GLITCH_MEASURED) с
их вероятностью: модель не должна отсекать ни одного, их кадры стоит посмотреть глазами.
"""
import argparse
import csv
import glob
import os
import sys
from collections import Counter, defaultdict

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "models"))
import brak_cls  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--detectors", default="/opt/glitch-detector/detectors")
ap.add_argument("--model", default=os.path.join(os.path.dirname(brak_cls.__file__), "brak_cls.onnx"))
ap.add_argument("--max", type=float, default=0.1, help="вероятность «брака» ниже - событие отсекается")
ap.add_argument("--csv", help="записать все события с ответами модели")
a = ap.parse_args()

sess, brak, size = brak_cls.load(a.model)
inp = sess.get_inputs()[0].name
rows = []
for d in sorted(glob.glob(os.path.join(a.detectors, "*", "glitch_events", "corruption_visual_*"))):
    shot = os.path.join(d, "screenshot.jpg")
    if not os.path.isfile(shot):
        continue
    verdict = "-"
    try:
        for line in open(os.path.join(d, "vision_verdict.txt"), encoding="utf-8", errors="replace"):
            if line.startswith("vision_verdict:"):
                verdict = line.split(":", 1)[1].strip().split()[0]
    except OSError:
        pass
    try:
        p = float(sess.run(None, {inp: brak_cls.prepare(shot, size)[None]})[0][0][brak])
    except Exception as e:
        print(f"{shot}: {e}", file=sys.stderr)
        continue
    ch = os.path.relpath(d, a.detectors).split(os.sep)[0]
    rows.append((ch, os.path.basename(d), verdict, p))

if not rows:
    sys.exit("событий corruption_visual не нашлось")
by_v = defaultdict(list)
for _, _, v, p in rows:
    by_v[v].append(p)
print(f"событий {len(rows)}; вердикты vision: {dict(Counter(v for _, _, v, _ in rows))}")
print("\nВероятность «брака» по вердиктам (медиана, 90-й процентиль, максимум):")
for v, ps in sorted(by_v.items()):
    ps = sorted(ps)
    print(f"  {v:16s} {len(ps):5d}  {ps[len(ps) // 2]:.3f}  {ps[int(len(ps) * 0.9)]:.3f}  {ps[-1]:.3f}")
real = [r for r in rows if r[2].startswith("GLITCH")]
print("\nСколько отсекла бы (p < порога): всего / из CUT / из подтверждённых vision")
for thr in sorted({0.01, 0.05, 0.1, 0.2, 0.3, 0.5, a.max}):
    cut = [r for r in rows if r[3] < thr]
    print(f"  {thr:<5} {len(cut):5d} / {sum(r[2] == 'CUT' for r in cut):5d} / {sum(r[2].startswith('GLITCH') for r in cut)}"
          + ("   <- --max" if thr == a.max else ""))
print("\nПодтверждённые vision:")
for ch, ev, v, p in sorted(real, key=lambda r: r[3]):
    print(f"  {p:.3f}  {v:16s} {ch}/{ev}" + ("   ОТСЕКЛА БЫ" if p < a.max else ""))
if a.csv:
    with open(a.csv, "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["channel", "event", "vision", "p_brak"])
        w.writerows((ch, ev, v, f"{p:.4f}") for ch, ev, v, p in rows)
    print(f"\nВсе события: {a.csv}")
