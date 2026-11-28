#!/usr/bin/env python3
"""Пакет для обучения: размеченные кадры + labels.csv одним архивом (для копирования на машину с GPU).

  python3 -I tools/yolo/package.py labels.csv yolo-data.tar.gz
  python3 -I tools/yolo/package.py labels_all.csv labels.csv --labels-only \
      --drop GAME:INGAME_MENU --keep reviewed.csv

Внутри: frames/<канал>/<время>.jpg и labels.csv (channel,game,time,label,kind). Кадры не
пересжимаются, берутся только размеченные (для первой модели это десятки МБ, а не весь датасет).
--labels-only пишет только labels.csv - когда кадры уже лежат на машине с GPU.
--drop ОТВЕТ:ТИП не берёт кадры с таким ответом модели (ненадёжный ответ), кроме кадров из
--keep (CSV с колонкой path - например, выборка, проверенная человеком).
"""
import argparse, csv, io, os, tarfile


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("labels")
    ap.add_argument("out")
    ap.add_argument("--labels-only", action="store_true", help="только labels.csv, без кадров")
    ap.add_argument("--drop", action="append", default=[], help="ОТВЕТ:ТИП, например GAME:INGAME_MENU")
    ap.add_argument("--keep", help="CSV с колонкой path: эти кадры не выкидывать")
    a = ap.parse_args()
    drop = {tuple(d.split(":", 1)) for d in a.drop}
    keep = {r["path"] for r in csv.DictReader(open(a.keep, newline=""))} if a.keep else set()
    rows, dropped = [], 0
    for r in csv.DictReader(open(a.labels, newline="")):
        if (r["label"], r["kind"]) in drop and r["path"] not in keep:
            dropped += 1
            continue
        rows.append(r)
    if drop:
        print(f"выкинуто по --drop: {dropped}")
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(["channel", "game", "time", "label", "kind"])
    if a.labels_only:
        for r in rows:
            w.writerow([r["channel"], r["game"], r["time"], r["label"], r["kind"]])
        with open(a.out, "w", newline="") as f:
            f.write(buf.getvalue())
        print(f"в labels.csv {len(rows)} кадров -> {a.out}")
        return
    with tarfile.open(a.out, "w:gz") as tar:
        n = 0
        for r in rows:
            if not os.path.isfile(r["path"]):
                continue
            tar.add(r["path"], arcname=f"frames/{r['channel']}/{r['time']}.jpg")
            w.writerow([r["channel"], r["game"], r["time"], r["label"], r["kind"]])
            n += 1
        data = buf.getvalue().encode()
        info = tarfile.TarInfo("labels.csv")
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    print(f"в пакете {n} кадров -> {a.out} ({os.path.getsize(a.out) / 1048576:.1f} МБ)")


if __name__ == "__main__":
    main()
