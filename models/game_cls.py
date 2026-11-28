"""Локальная модель «игра / не игра» (yolo11n-cls, ONNX) на процессоре.

Запуск: python3 -I models/game_cls.py МОДЕЛЬ.onnx КАДР.jpg [КАДР.jpg ...]
Печатает по строке на кадр: "<вероятность игры> <путь>", вероятность - 0.000-1.000.
Кадр не прочитался - вместо вероятности "-". Модель не загрузилась - код выхода 2.

Как кадр кладётся в квадратный вход модели - из метаданных ONNX `fit` (пишет
tools/yolo/train.py), без метки - crop:
  crop    - как у ultralytics при проверке (classify_transforms): короткая сторона до
            размера входа (bilinear), центральный квадрат; края 16:9 не видны;
  pad     - кадр целиком: уменьшить до ширины входа (BOX) и положить по центру квадрата
            с серыми (114) полосами сверху и снизу, как у модели «брак / ок»;
  stretch - кадр целиком, сжатый в квадрат (BOX), пропорции искажены.
Дальше 0..1 без нормализации. Нужны python3-onnxruntime и python3-pil (Debian).
"""
import ast
import sys

import numpy as np
import onnxruntime as ort
from PIL import Image

PAD = (114, 114, 114)
FITS = ("crop", "pad", "stretch")


def load(path):
    """-> (сессия, номер класса game, размер входа, способ fit)."""
    opt = ort.SessionOptions()
    opt.intra_op_num_threads = 1
    opt.inter_op_num_threads = 1
    sess = ort.InferenceSession(path, opt, providers=["CPUExecutionProvider"])
    meta = sess.get_modelmeta().custom_metadata_map
    names = ast.literal_eval(meta.get("names", "{0: 'game', 1: 'not_game'}"))
    game = next(i for i, n in names.items() if n == "game")
    size = sess.get_inputs()[0].shape[2]
    fit = meta.get("fit", "crop")
    if fit not in FITS:
        raise ValueError(f"неизвестный fit в метаданных модели: {fit!r}")
    return sess, game, int(size), fit


def fit_image(im, size, fit):
    """PIL RGB-кадр -> квадрат size x size. Это же делает train.py при подготовке папок."""
    w, h = im.size
    if fit == "stretch":
        return im if (w, h) == (size, size) else im.resize((size, size), Image.BOX)
    if fit == "pad":
        if w != size:
            im = im.resize((size, max(1, round(h * size / w))), Image.BOX)
        sq = Image.new("RGB", (size, size), PAD)
        sq.paste(im, (0, (size - im.height) // 2))
        return sq
    if w < h:
        nw, nh = size, int(size * h / w)
    else:
        nw, nh = int(size * w / h), size
    im = im.resize((nw, nh), Image.BILINEAR)
    left, top = int(round((nw - size) / 2.0)), int(round((nh - size) / 2.0))
    return im.crop((left, top, left + size, top + size))


def prepare(path, size, fit="crop"):
    im = fit_image(Image.open(path).convert("RGB"), size, fit)
    return np.asarray(im, dtype=np.float32).transpose(2, 0, 1) / 255.0


def main():
    if len(sys.argv) < 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    try:
        sess, game, size, fit = load(sys.argv[1])
    except Exception as e:
        print(f"модель не загрузилась: {e}", file=sys.stderr)
        return 2
    inp = sess.get_inputs()[0].name
    for path in sys.argv[2:]:
        try:
            x = prepare(path, size, fit)[None]
            p = float(sess.run(None, {inp: x})[0][0][game])
            print(f"{p:.3f} {path}")
        except Exception as e:
            print(f"кадр {path}: {e}", file=sys.stderr)
            print(f"- {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
