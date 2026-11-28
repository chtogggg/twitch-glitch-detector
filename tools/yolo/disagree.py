#!/usr/bin/env python3
"""Кадры, где обученная модель спорит с разметкой: кандидаты на следующий круг ручной проверки.

  python3 disagree.py --data yolo-data [--weights yolo-data/runs/game_cls/weights/best.pt] [--out disagree.csv]

Запускать на машине с GPU после train.py: проходит по yolo-data/cls/{train,val,test} и пишет
split, file (<канал>__<время>.jpg), true, pred, p_pred для каждого кадра, где ответ модели
не совпал с классом. Обычно примерно половина таких кадров - ошибки разметки.
--imgsz - тот же, что при обучении: при train.py --fit pad/stretch в cls/ уже лежат квадраты этого размера.
"""
import argparse, csv, os


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True)
    ap.add_argument("--weights")
    ap.add_argument("--imgsz", type=int, default=320)
    ap.add_argument("--out", default="disagree.csv")
    a = ap.parse_args()
    from ultralytics import YOLO
    m = YOLO(a.weights or os.path.join(a.data, "runs", "game_cls", "weights", "best.pt"))
    n = 0
    with open(a.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["split", "file", "true", "pred", "p_pred"])
        for split in ("train", "val", "test"):
            root = os.path.join(a.data, "cls", split)
            if not os.path.isdir(root):
                continue
            for cls in sorted(os.listdir(root)):
                d = os.path.join(root, cls)
                fs = sorted(os.listdir(d))
                for i in range(0, len(fs), 256):
                    b = fs[i:i + 256]
                    for name, r in zip(b, m.predict([os.path.join(d, x) for x in b], imgsz=a.imgsz, verbose=False)):
                        pred = r.names[int(r.probs.top1)]
                        if pred != cls:
                            w.writerow([split, name, cls, pred, round(float(r.probs.top1conf), 3)])
                            n += 1
    print(f"спорных кадров: {n} -> {a.out}")


if __name__ == "__main__":
    main()
