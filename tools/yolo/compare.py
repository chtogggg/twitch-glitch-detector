#!/usr/bin/env python3
"""Сравнить две разметки по общим кадрам: совпадение «игра / не игра» и где расходятся.

  python3 -I tools/yolo/compare.py labels.csv labels_local.csv

Первый файл считается эталоном (например, разметка OpenAI или проверенная человеком).
"""
import csv, sys
from collections import Counter


def load(p):
    return {r["path"]: r for r in csv.DictReader(open(p, newline=""))}


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    ref, got = load(sys.argv[1]), load(sys.argv[2])
    common = sorted(set(ref) & set(got))
    if not common:
        sys.exit("общих кадров нет")
    pairs = Counter((ref[p]["label"], got[p]["label"]) for p in common)
    same = sum(n for (x, y), n in pairs.items() if x == y)
    print(f"общих кадров {len(common)}, совпало {same} ({100 * same / len(common):.1f}%)")
    for (x, y), n in sorted(pairs.items()):
        print(f"  эталон {x:8} -> {y:8} {n}")
    kinds = Counter(f"{ref[p]['label']} {ref[p]['kind']} -> {got[p]['label']} {got[p]['kind']}"
                    for p in common if ref[p]["label"] != got[p]["label"])
    if kinds:
        print("расхождения по типу экрана:")
        for k, n in kinds.most_common(12):
            print(f"  {n:5}  {k}")
    by_game = Counter()
    ok_game = Counter()
    for p in common:
        g = ref[p]["game"]
        by_game[g] += 1
        ok_game[g] += ref[p]["label"] == got[p]["label"]
    print("по играм: " + ", ".join(f"{g} {100 * ok_game[g] / by_game[g]:.1f}% из {by_game[g]}" for g in sorted(by_game)))


if __name__ == "__main__":
    main()
