"""Локальная модель «брак / ок» (yolo11n-cls, ONNX) на процессоре: видна ли на кадре порча картинки.

Запуск: python3 -I models/brak_cls.py МОДЕЛЬ.onnx КАДР.jpg [КАДР.jpg ...]
Печатает по строке на кадр: "<вероятность брака> <путь>", вероятность - 0.000-1.000.
Кадр не прочитался - вместо вероятности "-". Модель не загрузилась - код выхода 2.

Подготовка кадра - как при обучении (tools/yolo/train_brak.py): кадр целиком уменьшается
до ширины входа модели (BOX - усреднение, как scale=area у ffmpeg) и кладётся по центру
квадрата с серыми (114) полосами сверху и снизу, 0..1 без нормализации. Нужны
python3-onnxruntime и python3-pil (Debian).
"""
import ast
import sys

import numpy as np
import onnxruntime as ort
from PIL import Image

PAD = (114, 114, 114)


def load(path):
    opt = ort.SessionOptions()
    opt.intra_op_num_threads = 1
    opt.inter_op_num_threads = 1
    sess = ort.InferenceSession(path, opt, providers=["CPUExecutionProvider"])
    meta = sess.get_modelmeta().custom_metadata_map
    names = ast.literal_eval(meta.get("names", "{0: 'brak', 1: 'ok'}"))
    brak = next(i for i, n in names.items() if n == "brak")
    size = sess.get_inputs()[0].shape[2]
    return sess, brak, int(size)


def prepare(path, size):
    im = Image.open(path).convert("RGB")
    w, h = im.size
    if w != size:
        im = im.resize((size, round(h * size / w)), Image.BOX)
    sq = Image.new("RGB", (size, size), PAD)
    sq.paste(im, (0, (size - im.height) // 2))
    return np.asarray(sq, dtype=np.float32).transpose(2, 0, 1) / 255.0


def main():
    if len(sys.argv) < 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    try:
        sess, brak, size = load(sys.argv[1])
    except Exception as e:
        print(f"модель не загрузилась: {e}", file=sys.stderr)
        return 2
    inp = sess.get_inputs()[0].name
    for path in sys.argv[2:]:
        try:
            x = prepare(path, size)[None]
            p = float(sess.run(None, {inp: x})[0][0][brak])
            print(f"{p:.3f} {path}")
        except Exception as e:
            print(f"кадр {path}: {e}", file=sys.stderr)
            print(f"- {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
