#!/usr/bin/env python3
"""Ложные «рассыпания» детектора - в «ок» для обучения «брак / ок» (второй круг, 19.11).

  python3 -I tools/yolo/events_ok.py --events brak_events.csv --out ~/glitch-yolo-work/brak
      [--min 0.1] [--before 20261116] [--also канал/событие,...]

--events - CSV от eval_brak_events.py --csv (channel, event, vision, p_brak). Берутся события,
которые vision отклонила как смену сцены (CUT), а модель «брак / ок» назвала браком с
вероятностью от --min: на них она ошибается, и они уходят к дорогой vision (прицел снайперки,
тёмные трейлеры, арена с экраном). --also - ещё события, проверенные глазами как «не порча»
(например художественный «глитч»-переход, который vision приняла за GLITCH). --before ГГГГММДД -
только события раньше этой даты: остальные остаются для честной проверки.

Скриншот события (1280x720) копируется в <out>/frames_events/<канал>/<событие>.jpg как есть:
train_brak.py сам уменьшает его до 640 и кладёт в квадрат, как кадры corrupt.py. Строки - в
<out>/meta_events.csv (формат meta.csv, label ok, kind event_cut, clip - имя события);
train_brak.py --extra meta_events.csv подмешивает их. Повторный запуск перезаписывает файл.
"""
import argparse
import csv
import os
import shutil

FIELDS = ["path", "label", "channel", "clip", "pass", "seg", "kind", "amount", "a", "b", "frame", "frac", "maxdiff"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--detectors", default="/opt/glitch-detector/detectors")
    ap.add_argument("--min", type=float, default=0.1)
    ap.add_argument("--before", default="", help="ГГГГММДД: только события раньше")
    ap.add_argument("--also", default="", help="канал/событие через запятую - тоже «ок»")
    a = ap.parse_args()
    also = {x.strip() for x in a.also.split(",") if x.strip()}
    rows = []
    for r in csv.DictReader(open(a.events, newline="")):
        key = f"{r['channel']}/{r['event']}"
        p = r.get("p_brak") or ""
        take = key in also or (r["vision"] == "CUT" and p and float(p) >= a.min)
        day = r["event"].rsplit("_", 2)[-2]
        if not take or (a.before and day >= a.before):
            continue
        src = os.path.join(a.detectors, r["channel"], "glitch_events", r["event"], "screenshot.jpg")
        if not os.path.isfile(src):
            continue
        rel = os.path.join("frames_events", r["channel"], r["event"] + ".jpg")
        os.makedirs(os.path.dirname(os.path.join(a.out, rel)), exist_ok=True)
        shutil.copy(src, os.path.join(a.out, rel))
        rows.append({"path": rel, "label": "ok", "channel": r["channel"], "clip": r["event"], "pass": "", "seg": "",
                     "kind": "event_cut" if key not in also else "event_fake_glitch", "amount": "", "a": "", "b": "",
                     "frame": "", "frac": "", "maxdiff": "", })
    with open(os.path.join(a.out, "meta_events.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        w.writeheader()
        w.writerows(rows)
    by = {}
    for r in rows:
        by[r["channel"]] = by.get(r["channel"], 0) + 1
    print(f"«ок» из событий: {len(rows)} -> {a.out}/meta_events.csv; по каналам: {by}")


if __name__ == "__main__":
    main()
