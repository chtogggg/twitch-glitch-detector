#!/usr/bin/env python3
"""Выборка кадров датасета для разметки: поровну по каналам, равномерно по времени.

  python3 -I tools/yolo/sample.py [--root /opt/glitch-detector/detectors] [--per-channel 150] [--out sample.csv]

Соседние кадры эфира почти одинаковы, поэтому берём не подряд, а с равным шагом по всей
истории канала. Каналы с малым числом кадров отдают всё, что есть. Ничего не меняет в датасете.
"""
import argparse, csv, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="/opt/glitch-detector/detectors")
    ap.add_argument("--per-channel", type=int, default=150)
    ap.add_argument("--out", default="sample.csv")
    a = ap.parse_args()
    games = json.load(open(os.path.join(HERE, "games.json")))
    rows, unknown = [], []
    for ch in sorted(os.listdir(a.root)):
        fr = os.path.join(a.root, ch, "dataset", "frames")
        if not os.path.isdir(fr):
            continue
        names = sorted(n for n in os.listdir(fr) if n.endswith(".jpg") and not n.startswith("."))
        if not names:
            continue
        game = games.get(ch)
        if not game:
            unknown.append(ch)
            continue
        k = min(a.per_channel, len(names))
        step = len(names) / k
        for i in range(k):
            n = names[int(i * step)]
            rows.append((os.path.join(fr, n), ch, game, n[:-4]))
    with open(a.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["path", "channel", "game", "time"])
        w.writerows(rows)
    per = {}
    for _, ch, g, _ in rows:
        per[g] = per.get(g, 0) + 1
    print(f"в выборке {len(rows)} кадров: " + ", ".join(f"{g} {n}" for g, n in sorted(per.items())) + f" -> {a.out}")
    if unknown:
        print("пропущены каналы без игры в games.json:", ", ".join(unknown), file=sys.stderr)


if __name__ == "__main__":
    main()
