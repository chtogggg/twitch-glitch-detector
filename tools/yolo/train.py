#!/usr/bin/env python3
"""Обучение классификатора «игра / не игра» (YOLO classify) и проверка на невиданных каналах.

  python3 train.py --data yolo-data [--corrections corrections.csv] [--holdout fissure_dota_ru,cs2_paragon_ru]
                   [--model yolo11n-cls.pt] [--imgsz 320] [--epochs 40] [--name game_cls] [--boost 1]
                   [--workers 8] [--fit crop|pad|stretch] [--scale 0.5] [--prepare-only]

--data - папка, куда распакован yolo-data.tar.gz (frames/, labels.csv). Запускать на машине с GPU.
Разбиение: каналы из --holdout целиком уходят в test (модель их не видит); из остальных
последние 10% кадров каждого канала по времени - val, остальное - train. Так оценка не
завышается из-за почти одинаковых соседних кадров. --holdout "" - без test: финальная модель на
всех каналах. Исправления из corrections.csv
(путь review.html) заменяют ответы ИИ. --boost N - исправленные кадры попадают в train N раз:
это трудные случаи, где ИИ ошибся систематически. Классы: game, not_game.

--fit - как кадр 16:9 ложится в квадратный вход (ultralytics учит классификатор только на квадрате):
  crop    - кадры копируются как есть, ultralytics режет центральный квадрат: края (плашка
            REPLAY, миникарта, панели игроков) модели не видны. Так обучены модели до 18.11;
  pad     - кадр целиком в квадрат --imgsz с серыми полосами сверху и снизу (как у «брак / ок»);
  stretch - кадр целиком, сжатый в квадрат --imgsz.
pad и stretch готовят квадрат сами, при проверке ultralytics его уже не режет. Способ пишется в
метаданные best.onnx (ключ fit), по нему models/game_cls.py готовит кадр так же. fit_image здесь
и в models/game_cls.py должны совпадать (проверка - tests/local_model).
--scale - случайная обрезка при обучении (ultralytics scale, кусок от 1-scale площади кадра);
без опции - умолчание ultralytics, 0 - без обрезки: края кадра не теряются и при обучении.
"""
import argparse, csv, os, shutil, sys
from collections import defaultdict

PAD = (114, 114, 114)
FITS = ("crop", "pad", "stretch")


def fit_image(im, size, fit):
    """PIL RGB-кадр -> квадрат size x size; копия models/game_cls.py:fit_image (crop здесь не нужен)."""
    from PIL import Image
    w, h = im.size
    if fit == "stretch":
        return im if (w, h) == (size, size) else im.resize((size, size), Image.BOX)
    if fit == "pad":
        if w != size:
            im = im.resize((size, max(1, round(h * size / w))), Image.BOX)
        sq = Image.new("RGB", (size, size), PAD)
        sq.paste(im, (0, (size - im.height) // 2))
        return sq
    raise ValueError(fit)


def _varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def stamp(onnx_path, key, value):
    """Дописать в ONNX метаданные key=value без библиотеки onnx: ModelProto.metadata_props - поле 14,
    StringStringEntryProto {key=1, value=2}; protobuf при чтении склеивает повторяющиеся поля."""
    k, v = key.encode(), value.encode()
    entry = b"\x0a" + _varint(len(k)) + k + b"\x12" + _varint(len(v)) + v
    with open(onnx_path, "ab") as f:
        f.write(b"\x72" + _varint(len(entry)) + entry)


def load(data, corrections):
    fixes = {}
    if corrections:
        for r in csv.DictReader(open(corrections, newline="")):
            fixes[(r["channel"], r["time"])] = r["fixed_label"]
    rows = []
    for r in csv.DictReader(open(os.path.join(data, "labels.csv"), newline="")):
        key = (r["channel"], r["time"])
        label = fixes.get(key, r["label"])
        rows.append((r["channel"], r["time"], "game" if label == "GAME" else "not_game", key in fixes))
    return rows, len(fixes)


def prepare(data, rows, holdout, out, boost=1, fit="crop", size=320):
    shutil.rmtree(out, ignore_errors=True)
    by_ch = defaultdict(list)
    for ch, t, cls, fixed in rows:
        by_ch[ch].append((t, cls, fixed))
    counts = defaultdict(int)

    def put(split, ch, t, cls, copies=1):
        d = os.path.join(out, split, cls)
        os.makedirs(d, exist_ok=True)
        src = os.path.join(data, "frames", ch, t + ".jpg")
        if os.path.isfile(src):
            if fit == "crop":
                shutil.copy(src, os.path.join(d, f"{ch}__{t}.jpg"))
            else:
                from PIL import Image
                fit_image(Image.open(src).convert("RGB"), size, fit).save(os.path.join(d, f"{ch}__{t}.jpg"), quality=95)
            for k in range(1, copies):
                os.link(os.path.join(d, f"{ch}__{t}.jpg"), os.path.join(d, f"{ch}__{t}__{k}.jpg"))
            counts[(split, cls)] += copies

    for ch, items in by_ch.items():
        items.sort()
        if ch in holdout:
            for t, cls, _ in items:
                put("test", ch, t, cls)
            continue
        cut = int(len(items) * 0.9)
        for i, (t, cls, fixed) in enumerate(items):
            if i < cut:
                put("train", ch, t, cls, boost if fixed else 1)
            else:
                put("val", ch, t, cls)
    for split in ("train", "val", "test"):
        print(f"{split}: game {counts[(split, 'game')]}, not_game {counts[(split, 'not_game')]}")
    if holdout and not counts[("test", "game")] + counts[("test", "not_game")]:
        sys.exit("holdout пуст: нет размеченных кадров этих каналов (проверьте --holdout)")


def per_channel_report(model, out, imgsz):
    test_dir = os.path.join(out, "test")
    stats = defaultdict(lambda: [0, 0])
    conf = defaultdict(int)
    for cls in sorted(os.listdir(test_dir)):
        files = sorted(os.listdir(os.path.join(test_dir, cls)))
        for i in range(0, len(files), 64):
            batch = [os.path.join(test_dir, cls, f) for f in files[i:i + 64]]
            for f, res in zip(files[i:i + 64], model.predict(batch, imgsz=imgsz, verbose=False)):
                pred = res.names[int(res.probs.top1)]
                ch = f.split("__")[0]
                stats[ch][1] += 1
                stats[ch][0] += pred == cls
                conf[(cls, pred)] += 1
    print("\nТочность на каналах, которых модель не видела:")
    tot_ok = tot = 0
    for ch, (ok, n) in sorted(stats.items()):
        print(f"  {ch:20s} {100 * ok / n:5.1f}%  ({ok} из {n})")
        tot_ok += ok
        tot += n
    print(f"  {'ВСЕГО':20s} {100 * tot_ok / tot:5.1f}%  ({tot_ok} из {tot})")
    print("Ошибки (настоящий класс -> ответ модели):")
    for (cls, pred), n in sorted(conf.items()):
        if cls != pred:
            print(f"  {cls} -> {pred}: {n}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True)
    ap.add_argument("--corrections")
    ap.add_argument("--holdout", default="fissure_dota_ru,cs2_paragon_ru")
    ap.add_argument("--model", default="yolo11n-cls.pt")
    ap.add_argument("--imgsz", type=int, default=320)
    ap.add_argument("--epochs", type=int, default=40)
    ap.add_argument("--batch", type=int, default=64)
    ap.add_argument("--name", default="game_cls", help="имя прогона: runs/<имя>/weights")
    ap.add_argument("--boost", type=int, default=1, help="сколько раз класть исправленный кадр в train")
    ap.add_argument("--workers", type=int, default=8, help="загрузчики данных; меньше - меньше памяти (448 px и 8 - не влезает в 24 ГБ)")
    ap.add_argument("--fit", choices=FITS, default="crop", help="как кадр 16:9 ложится в квадрат (см. выше)")
    ap.add_argument("--scale", type=float, help="случайная обрезка при обучении; 0 - без обрезки")
    ap.add_argument("--prepare-only", action="store_true")
    a = ap.parse_args()
    rows, nfix = load(a.data, a.corrections)
    print(f"кадров {len(rows)}, исправлений от человека {nfix}, fit {a.fit}, imgsz {a.imgsz}")
    out = os.path.join(a.data, "cls")
    holdout = {h for h in a.holdout.split(",") if h}
    prepare(a.data, rows, holdout, out, a.boost, a.fit, a.imgsz)
    if a.prepare_only:
        return
    from ultralytics import YOLO
    model = YOLO(a.model)
    extra = {} if a.scale is None else {"scale": a.scale}
    model.train(data=os.path.abspath(out), imgsz=a.imgsz, epochs=a.epochs, batch=a.batch, device=0, workers=a.workers,
                **extra, project=os.path.abspath(os.path.join(a.data, "runs")), name=a.name, exist_ok=True)
    best = YOLO(os.path.join(a.data, "runs", a.name, "weights", "best.pt"))
    if holdout:
        per_channel_report(best, out, a.imgsz)
    onnx_path = best.export(format="onnx", imgsz=a.imgsz)
    stamp(onnx_path, "fit", a.fit)
    print(f"\nГотово: runs/{a.name}/weights/best.pt и best.onnx")


if __name__ == "__main__":
    main()
