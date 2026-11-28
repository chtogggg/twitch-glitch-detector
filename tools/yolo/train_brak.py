#!/usr/bin/env python3
"""Обучение классификатора «брак / ок» (YOLO classify) на кадрах corrupt.py и проверка на невиданных каналах.

  python3 train_brak.py --data brak [--holdout fissure_dota_ru,cs2_paragon_ru] [--model yolo11n-cls.pt]
                        [--epochs 30] [--batch 64] [--workers 1] [--name brak_cls] [--prepare-only]
                        [--extra meta_events.csv --extra-boost 5]
  python3 train_brak.py --scan 'detectors/*/dataset/frames' --weights runs/brak_cls/weights/best.pt --out scan

--data - папка corrupt.py (frames/, meta.csv). Запускать на машине с GPU.
Кадр 640x360 кладётся целиком в квадрат 640x640 с серыми полосами сверху и снизу: классификатор
ultralytics учится только на квадрате и без этого обрезал бы края, а порча бывает и там.
Аугментации - только отражение и цвет: случайная обрезка и стирание могут убрать порчу из кадра
при метке «брак», а RandAugment (постеризация, резкость) - нарисовать похожее на порчу на «ок».
Разбиение: каналы --holdout целиком в test; из остальных ~10% кусков эфира - val, все кадры куска
вместе: кадры одного сегмента почти одинаковы. --holdout "" - без test, финальная модель.

--scan - прогнать модель по настоящим кадрам (любой размер, шаблон glob через запятую): scan.csv с
вероятностью «брака» по убыванию и копии первых --top кадров. Без порчи «браком» там должно быть
пусто; что найдётся - смотреть глазами, ложные - кандидаты в «ок» для второго круга.
Классы: brak, ok.
"""
import argparse, csv, glob, os, shutil, sys, zlib
from collections import defaultdict

W, H = 640, 360
PAD = (114, 114, 114)


def square(src):
    """Кадр -> 640x640: уменьшить до ширины 640 и положить по центру на серый фон."""
    from PIL import Image
    im = Image.open(src).convert("RGB")
    if im.size != (W, H):
        im = im.resize((W, round(im.height * W / im.width)), Image.BOX)
    out = Image.new("RGB", (W, W), PAD)
    out.paste(im, (0, (W - im.height) // 2))
    return out


def split_of(row, holdout, val_pct):
    if row["channel"] in holdout:
        return "test"
    return "val" if zlib.crc32(f"{row['channel']}/{row['clip']}".encode()) % 100 < val_pct else "train"


def prepare(data, holdout, val_pct, out, extra=(), extra_boost=1):
    shutil.rmtree(out, ignore_errors=True)
    counts = defaultdict(int)
    rows = list(csv.DictReader(open(os.path.join(data, "meta.csv"), newline="")))
    for e in extra:   # meta_events.csv от events_ok.py: ложные срабатывания детектора как «ок»
        ex = list(csv.DictReader(open(e if os.path.isabs(e) else os.path.join(data, e), newline="")))
        for r in ex:
            r["_boost"] = extra_boost
        rows += ex
        print(f"{e}: {len(ex)} кадров, в train x{extra_boost}")
    for r in rows:
        src = os.path.join(data, r["path"])
        if not os.path.isfile(src):
            continue
        split = split_of(r, holdout, val_pct)
        d = os.path.join(out, split, r["label"])
        os.makedirs(d, exist_ok=True)
        dst = os.path.join(d, f"{r['channel']}__{os.path.basename(src)}")
        square(src).save(dst, quality=95)
        copies = r.get("_boost", 1) if split == "train" else 1
        for k in range(1, copies):
            os.link(dst, dst[:-4] + f"__{k}.jpg")
        counts[(split, r["label"])] += copies
    for split in ("train", "val", "test"):
        print(f"{split}: brak {counts[(split, 'brak')]}, ok {counts[(split, 'ok')]}")
    if holdout and not counts[("test", "brak")]:
        sys.exit("holdout пуст: нет кадров этих каналов (проверьте --holdout)")
    return {f"{r['channel']}__{os.path.basename(r['path'])}": r for r in rows}


def predict(model, files, imgsz):
    """[(файл, p(brak))] - вероятность «брака» на каждый кадр, кадры подаются квадратом как в обучении."""
    idx = next(i for i, n in model.names.items() if n == "brak")
    res = []
    for i in range(0, len(files), 64):
        batch = files[i:i + 64]
        for f, r in zip(batch, model.predict([square(f) for f in batch], imgsz=imgsz, verbose=False)):
            res.append((f, float(r.probs.data[idx])))
    return res


def test_report(model, out, meta, imgsz, csv_path):
    test_dir = os.path.join(out, "test")
    rows = []
    for cls in sorted(os.listdir(test_dir)):
        files = sorted(os.path.join(test_dir, cls, f) for f in os.listdir(os.path.join(test_dir, cls)))
        for f, p in predict(model, files, imgsz):
            m = meta[os.path.basename(f)]
            rows.append((cls, p, m))
    with open(csv_path, "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["path", "label", "p_brak", "kind", "frac"])
        for cls, p, m in rows:
            w.writerow([m["path"], cls, f"{p:.4f}", m["kind"], m["frac"]])

    def rate(sel, thr):
        n = len(sel)
        return f"{100 * sum(p >= thr for p in sel) / n:5.1f}% ({sum(p >= thr for p in sel)} из {n})" if n else "-"

    def bucket(m):
        f = float(m["frac"])
        return "0.05-0.10" if f < 0.10 else "0.10-0.30" if f < 0.30 else ">=0.30"

    print("\nКаналы, которых модель не видела. «брак» найден / «ок» назван браком:")
    for thr in (0.5, 0.9):
        print(f" порог {thr}:")
        by_ch = defaultdict(lambda: ([], []))
        for cls, p, m in rows:
            by_ch[m["channel"]][cls == "ok"].append(p)
        for ch, (brak, ok) in sorted(by_ch.items()) + [("ВСЕГО", ([p for c, p, _ in rows if c == "brak"],
                                                                  [p for c, p, _ in rows if c == "ok"]))]:
            print(f"  {ch:18s} брак {rate(brak, thr)}   ок->брак {rate(ok, thr)}")
    for name, key in (("вид порчи", lambda m: m["kind"]), ("доля испорченных блоков", bucket)):
        print(f"\n«Брак» найден (порог 0.5) по: {name}")
        groups = defaultdict(list)
        for cls, p, m in rows:
            if cls == "brak":
                groups[key(m)].append(p)
        for g, ps in sorted(groups.items()):
            print(f"  {g:10s} {rate(ps, 0.5)}")
    print(f"\nПо кадрам: {csv_path}")


def scan(weights, patterns, out, top, imgsz):
    from ultralytics import YOLO
    model = YOLO(weights)
    files = sorted({f for p in patterns.split(",") for f in glob.glob(os.path.expanduser(p))
                    if f.lower().endswith((".jpg", ".jpeg", ".png"))})
    print(f"кадров {len(files)}")
    res = sorted(predict(model, files, imgsz), key=lambda x: -x[1])
    os.makedirs(os.path.join(out, "top"), exist_ok=True)
    with open(os.path.join(out, "scan.csv"), "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["path", "p_brak"])
        w.writerows((f, f"{p:.4f}") for f, p in res)
    for i, (f, p) in enumerate(res[:top]):
        name = f"{i:03d}_{p:.3f}_" + "__".join(f.split(os.sep)[-4:]).replace(os.sep, "__")
        shutil.copy(f, os.path.join(out, "top", name))
    for thr in (0.5, 0.9, 0.99):
        print(f"  p(брак) >= {thr}: {sum(p >= thr for _, p in res)}")
    print(f"Готово: {out}/scan.csv, первые {min(top, len(res))} кадров - {out}/top")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", help="папка corrupt.py: frames/, meta.csv")
    ap.add_argument("--holdout", default="fissure_dota_ru,cs2_paragon_ru")
    ap.add_argument("--val-pct", type=int, default=10, help="процент кусков эфира в val")
    ap.add_argument("--model", default="yolo11n-cls.pt")
    ap.add_argument("--imgsz", type=int, default=640)
    ap.add_argument("--epochs", type=int, default=30)
    ap.add_argument("--batch", type=int, default=64)
    ap.add_argument("--name", default="brak_cls", help="имя прогона: runs/<имя>/weights")
    ap.add_argument("--workers", type=int, default=1, help="загрузчики данных: с 2 и больше со второй эпохи память росла за 14 ГБ (README)")
    ap.add_argument("--extra", default="", help="ещё meta-файлы через запятую (events_ok.py: meta_events.csv)")
    ap.add_argument("--extra-boost", type=int, default=1, help="сколько раз кадр из --extra кладётся в train")
    ap.add_argument("--prepare-only", action="store_true")
    ap.add_argument("--scan", help="glob настоящих кадров через запятую - прогнать модель по ним")
    ap.add_argument("--weights", help="модель для --scan")
    ap.add_argument("--out", default="scan", help="куда --scan кладёт scan.csv и top/")
    ap.add_argument("--top", type=int, default=100)
    a = ap.parse_args()
    if a.scan:
        if not a.weights:
            sys.exit("--scan требует --weights")
        scan(a.weights, a.scan, a.out, a.top, a.imgsz)
        return
    if not a.data:
        sys.exit("нужен --data или --scan")
    out = os.path.join(a.data, "cls")
    holdout = {h for h in a.holdout.split(",") if h}
    meta = prepare(a.data, holdout, a.val_pct, out, [e for e in a.extra.split(",") if e], a.extra_boost)
    if a.prepare_only:
        return
    from ultralytics import YOLO
    model = YOLO(a.model)
    model.train(data=os.path.abspath(out), imgsz=a.imgsz, epochs=a.epochs, batch=a.batch, device=0, workers=a.workers,
                scale=0.0, erasing=0.0, auto_augment=None,
                project=os.path.abspath(os.path.join(a.data, "runs")), name=a.name, exist_ok=True)
    best = YOLO(os.path.join(a.data, "runs", a.name, "weights", "best.pt"))
    if holdout:
        test_report(best, out, meta, a.imgsz, os.path.join(a.data, "runs", a.name, "test_pred.csv"))
    best.export(format="onnx", imgsz=a.imgsz)
    print(f"\nГотово: runs/{a.name}/weights/best.pt и best.onnx")


if __name__ == "__main__":
    main()
