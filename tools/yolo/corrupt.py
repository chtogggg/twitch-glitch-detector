#!/usr/bin/env python3
"""Кадры с рассыпанием картинки для класса «брак»: порча настоящих кусков эфира.

  python3 -I tools/yolo/corrupt.py --out ДИР [--root /opt/glitch-detector/detectors]
      [--passes 2] [--per-seg 4] [--limit N] [--channels a,b] [--seed 1]

Берёт куски потока из датасета (detectors/<канал>/dataset/clips/*.ts, ~6 с = 3 сегмента по 2 с,
каждый с ключевого кадра) и портит сжатый поток, как портит его сбой доставки: шум в байтах
P-кадров, шум в ключевом кадре, выброшенные P-кадры (bsf noise, как в стенде tests/bench).
В каждом сегменте - свой вид порчи, начало, длина и сила, случайно. Испорченный и чистый
поток декодируются кадр в кадр (640x360), и разметка берётся из разницы с чистым кадром:
  - «брак» - доля блоков 16x16 с заметной разницей (средняя > --block-diff) от --brak-min и
    хотя бы один блок с разницей от --peak (иначе это чуть сдвинутая картинка, а не порча);
  - меньше, но не ноль - не сохраняется (порча еле видна, спорный кадр);
  - блок, похожий на чистый кадр из последних --back кадров, не порча: после выброшенных
    кадров декодер показывает старую, но целую картинку;
  - выброшенный кадр, вместо которого декодер повторил прошлый, - не порча, пропускается.
Из каждого сегмента ещё один чистый кадр (класс «ок») - пара к испорченным на том же сюжете.

Пишет ДИР/frames/<канал>/*.jpg и ДИР/meta.csv (что за порча и сколько блоков задело).
Повторный запуск продолжает: куски из ДИР/done.txt пропускаются. Датасет не меняет.
Процессор: nice 19 и один поток ffmpeg - детектор на том же сервере важнее.
"""
import argparse, csv, os, random, shutil, subprocess, sys

import numpy as np
from PIL import Image

W, H = 640, 360
FIELDS = ["path", "label", "channel", "clip", "pass", "seg", "kind", "amount", "a", "b",
          "frame", "frac", "maxdiff"]


def run(cmd, **kw):
    return subprocess.run(["nice", "-n", "19"] + cmd, capture_output=True, **kw)


def probe(ts):
    """Частота кадров и номера ключевых пакетов видео."""
    r = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=avg_frame_rate",
             "-of", "csv=p=0", ts], text=True)
    num, _, den = r.stdout.strip().split("\n")[0].strip(",").partition("/")
    fps = round(float(num) / float(den or 1))
    r = run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=flags",
             "-of", "csv=p=0", ts], text=True)
    flags = [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]
    return fps, [i for i, f in enumerate(flags) if f.startswith("K")], len(flags)


def decode(ts, fps):
    """Все кадры потока 640x360 RGB, по сетке fps: выброшенный кадр - повтор прошлого."""
    r = run(["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-i", ts, "-vf",
             f"scale={W}:{H}:flags=area", "-fps_mode", "cfr", "-r", str(fps), "-pix_fmt", "rgb24",
             "-f", "rawvideo", "-"])
    n = len(r.stdout) // (W * H * 3)
    return np.frombuffer(r.stdout[:n * W * H * 3], np.uint8).reshape(n, H, W, 3)


def shrink(frames):
    """Кадры вдвое меньше (320x180, среднее 2x2) - для сравнения, по 60 кадров за раз."""
    out = np.empty((len(frames), H // 2, W // 2, 3), np.uint8)
    for s in range(0, len(frames), 60):
        f = frames[s:s + 60].astype(np.uint16)
        out[s:s + 60] = (f[:, 0::2, 0::2] + f[:, 1::2, 0::2] + f[:, 0::2, 1::2] + f[:, 1::2, 1::2]) >> 2
    return out


def block_diff(x, c):
    """Средняя разница в каждом блоке 16x16 полного кадра (8x8 уменьшенного), по самому
    разному из трёх цветов."""
    d = np.abs(x[:176].astype(np.int16) - c[:176]).max(axis=2)
    return d.reshape(22, 8, 40, 8).mean(axis=(1, 3))


def blocks(bad, clean, i, thr, back):
    """Доля испорченных блоков кадра i и самая большая разница в них.

    Блок испорчен, если он не похож ни на чистый кадр i, ни на чистые кадры за back кадров до
    него: после выброшенных кадров декодер показывает старую, но целую картинку, и там, где
    она почти стоит, это не порча, а лишь отставание.
    """
    b = block_diff(bad[i], clean[i])
    if (b > thr).mean() == 0:
        return 0.0, 0.0
    for j in range(i - 1, max(i - back, 0) - 1, -2):
        b = np.minimum(b, block_diff(bad[i], clean[j]))
    return float((b > thr).mean()), float(b.max())


def spread(items, k):
    """Не больше k элементов, равномерно по списку, с первым и последним."""
    if len(items) <= k:
        return list(items)
    return [items[round(j * (len(items) - 1) / max(k - 1, 1))] for j in range(k)]


def plan(rng, keys, total):
    """Порча на каждый сегмент: (вид, сила, первый пакет, последний пакет)."""
    out = []
    for s, k in enumerate(keys):
        end = (keys[s + 1] if s + 1 < len(keys) else total) - 1
        if end - k < 20:
            continue
        kind = rng.choices(["noise", "key", "drop"], [0.6, 0.15, 0.25])[0]
        if kind == "key":
            out.append((s, kind, int(10 ** rng.uniform(3.5, 5)), k, k, end))
            continue
        a = rng.randint(k + 1, k + (end - k) * 3 // 4)
        length = int(10 ** rng.uniform(0, 1.5)) if kind == "noise" else rng.randint(2, 30)
        b = min(a + length - 1, end)
        amount = int(10 ** rng.uniform(2.5, 4.5)) if kind == "noise" else 0
        out.append((s, kind, amount, a, b, end))
    return out


def corrupt(src, dst, fps, segs):
    """Перенумеровать время (в кусках оно повторяется в каждом сегменте) и испортить пакеты."""
    tick = 90000 // fps
    noise = "+".join(f"if(between(n,{a},{b}),{amt},0)" for _, kind, amt, a, b, _ in segs if kind != "drop")
    drop = "+".join(f"between(n,{a},{b})" for _, kind, _, a, b, _ in segs if kind == "drop")
    bsf = f"setts=ts=N*{tick}"
    if noise or drop:
        bsf += ",noise=" + ":".join(x for x in (f"amount='{noise}'" if noise else "",
                                                 f"drop='{drop}'" if drop else "") if x)
    r = run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", src, "-map", "0:v:0", "-c", "copy",
             "-bsf:v", bsf, "-f", "mpegts", dst], text=True)
    if r.returncode:
        raise RuntimeError(r.stderr.strip()[-300:])


def save(img, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    Image.fromarray(img).save(path, quality=92)


def one(ts, ch, pas, a, w, tmp):
    """Один проход по куску: сколько сохранено кадров «брак» и «ок»."""
    clip = os.path.basename(ts)[:-3]
    rng = random.Random(f"{a.seed}/{ch}/{clip}/{pas}")
    fps, keys, total = probe(ts)
    if not keys or keys[0] != 0:
        return 0, 0
    segs = plan(rng, keys, total)
    if not segs:
        return 0, 0
    clean_ts, bad_ts = os.path.join(tmp, "clean.ts"), os.path.join(tmp, "bad.ts")
    corrupt(ts, clean_ts, fps, [])
    corrupt(ts, bad_ts, fps, segs)
    clean, bad = decode(clean_ts, fps), decode(bad_ts, fps)
    n = min(len(clean), len(bad))
    clean, bad = clean[:n], bad[:n]
    cs, bs = shrink(clean), shrink(bad)
    nb = nok = 0
    for s, kind, amt, pa, pb, end in segs:
        # выброшенные кадры декодер заменяет повтором прошлого - это фриз, не порча
        first = pb + 1 if kind == "drop" else pa
        pre = [i for i in range(first, min(end, n - 1) + 1)
               if not (i and np.array_equal(bs[i], bs[i - 1]) and not np.array_equal(cs[i], cs[i - 1]))
               and (block_diff(bs[i], cs[i]) > a.block_diff).mean() >= a.brak_min]
        # дорогая проверка по прошлым кадрам - только на равномерной выборке
        pre = spread(pre, 3 * a.per_seg)
        cand = [(i, *blocks(bs, cs, i, a.block_diff, a.back)) for i in pre]
        cand = [c for c in cand if c[1] >= a.brak_min and c[2] >= a.peak]
        if cand:
            for i, frac, mx in spread(cand, a.per_seg):
                rel = os.path.join("frames", ch, f"{clip}_p{pas}_s{s}_{kind}_{i:03d}.jpg")
                save(bad[i], os.path.join(a.out, rel))
                w.writerow([rel, "brak", ch, clip, pas, s, kind, amt, pa, pb, i, f"{frac:.3f}", f"{mx:.0f}"])
                nb += 1
        if pas == 0:
            i = rng.randint(keys[s], min(end, n - 1))
            rel = os.path.join("frames", ch, f"{clip}_s{s}_ok_{i:03d}.jpg")
            save(clean[i], os.path.join(a.out, rel))
            w.writerow([rel, "ok", ch, clip, pas, s, "", "", "", "", i, "", ""])
            nok += 1
    return nb, nok


def ok_only(ts, ch, a, w, tmp):
    """Только чистые кадры, тем же путём (декод, масштаб, JPEG), что и «брак»: иначе модель
    может отличать не порчу, а способ сохранения кадра."""
    clip = os.path.basename(ts)[:-3]
    rng = random.Random(f"{a.seed}/{ch}/{clip}/ok")
    fps, keys, total = probe(ts)
    if not keys or keys[0] != 0:
        return 0
    clean_ts = os.path.join(tmp, "clean.ts")
    corrupt(ts, clean_ts, fps, [])
    clean = decode(clean_ts, fps)
    nok = 0
    for s, k in enumerate(keys):
        end = min((keys[s + 1] if s + 1 < len(keys) else total), len(clean)) - 1
        # по случайному кадру из каждой из ok_per_seg равных частей сегмента - без соседей-дублей
        m, span = a.ok_per_seg, end - k + 1
        for i in sorted({k + rng.randrange(j * span // m, max((j + 1) * span // m, j * span // m + 1))
                         for j in range(m)}):
            rel = os.path.join("frames", ch, f"{clip}_s{s}_ok_{i:03d}.jpg")
            if os.path.exists(os.path.join(a.out, rel)):
                continue
            save(clean[i], os.path.join(a.out, rel))
            w.writerow([rel, "ok", ch, clip, "ok", s, "", "", "", "", i, "", ""])
            nok += 1
    return nok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="/opt/glitch-detector/detectors")
    ap.add_argument("--out", required=True)
    ap.add_argument("--passes", type=int, default=2, help="вариантов порчи на кусок")
    ap.add_argument("--per-seg", type=int, default=4, help="кадров «брак» с сегмента, не больше")
    ap.add_argument("--block-diff", type=float, default=20, help="заметная разница блока 16x16, 0-255")
    ap.add_argument("--brak-min", type=float, default=0.05, help="доля заметно изменённых блоков для «брака»")
    ap.add_argument("--peak", type=float, default=60, help="и хотя бы один блок с такой разницей")
    ap.add_argument("--back", type=int, default=45, help="блок, похожий на чистый кадр за столько кадров назад, - не порча")
    ap.add_argument("--limit", type=int, default=0, help="не больше стольких кусков (для пробы)")
    ap.add_argument("--channels", default="", help="только эти каналы, через запятую")
    ap.add_argument("--seed", default="1")
    ap.add_argument("--ok-only", action="store_true", help="без порчи: добрать чистые кадры («ок»)")
    ap.add_argument("--ok-per-seg", type=int, default=4, help="с --ok-only: чистых кадров с сегмента")
    a = ap.parse_args()
    os.nice(19)   # сравнение кадров в numpy - тоже процессор; ffmpeg и так под nice
    only = {c for c in a.channels.split(",") if c}
    clips = []
    for ch in sorted(os.listdir(a.root)):
        d = os.path.join(a.root, ch, "dataset", "clips")
        if os.path.isdir(d) and (not only or ch in only):
            clips += [(os.path.join(d, f), ch) for f in sorted(os.listdir(d)) if f.endswith(".ts")]
    if a.limit:
        clips = random.Random(a.seed).sample(clips, min(a.limit, len(clips)))
    os.makedirs(a.out, exist_ok=True)
    done_path, meta_path = os.path.join(a.out, "done.txt"), os.path.join(a.out, "meta.csv")
    done = set(open(done_path).read().split()) if os.path.exists(done_path) else set()
    tmp = os.path.join(a.out, ".tmp")
    os.makedirs(tmp, exist_ok=True)
    new = not os.path.exists(meta_path)
    tb = tok = 0
    with open(meta_path, "a", newline="") as mf, open(done_path, "a") as df:
        w = csv.writer(mf)
        if new:
            w.writerow(FIELDS)
        for idx, (ts, ch) in enumerate(clips, 1):
            if a.ok_only:
                key = f"{ch}/{os.path.basename(ts)}/ok"
                if key not in done:
                    try:
                        tok += ok_only(ts, ch, a, w, tmp)
                    except Exception as e:
                        print(f"  {key}: {e}", file=sys.stderr)
                        continue
                    mf.flush()
                    df.write(key + "\n")
                    df.flush()
                if idx % 20 == 0 or idx == len(clips):
                    print(f"{idx}/{len(clips)} кусков: ок +{tok}", flush=True)
                continue
            for pas in range(a.passes):
                key = f"{ch}/{os.path.basename(ts)}/{pas}"
                if key in done:
                    continue
                try:
                    nb, nok = one(ts, ch, pas, a, w, tmp)
                except Exception as e:  # битый кусок - пропустить, не останавливаться
                    print(f"  {key}: {e}", file=sys.stderr)
                    continue
                tb, tok = tb + nb, tok + nok
                mf.flush()
                df.write(key + "\n")
                df.flush()
            if idx % 20 == 0 or idx == len(clips):
                print(f"{idx}/{len(clips)} кусков: брак {tb}, ок {tok}", flush=True)
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
