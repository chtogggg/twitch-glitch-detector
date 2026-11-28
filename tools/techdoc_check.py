"""Проверка, что TECHDOC.md соответствует коду: все вопросы к vision-модели
(файлы prompts/*.txt, с 1.28.0) есть в TECHDOC.md дословно, скрипт берёт вопросы
только из этих файлов, версия в шапке совпадает.

Запуск из корня репозитория:
  python3 -I tools/techdoc_check.py [twitch-glitch-detector.sh] [TECHDOC.md]
Код 0 - всё совпадает, 1 - есть расхождения (печатает, какие).
"""
import os
import re
import sys

src = sys.argv[1] if len(sys.argv) > 1 else "twitch-glitch-detector.sh"
doc = sys.argv[2] if len(sys.argv) > 2 else "TECHDOC.md"
s = open(src, encoding="utf-8").read()
d = open(doc, encoding="utf-8").read()
pdir = os.path.join(os.path.dirname(os.path.abspath(src)), "prompts")

bad = 0
def fail(msg):
    global bad
    print(msg)
    bad += 1

m = re.search(r"^PROMPT_NAMES=\(([^)]*)\)", s, re.M)
names = m.group(1).split() if m else []
if not names:
    fail("не нашёл PROMPT_NAMES в скрипте - поменялась структура кода, обнови tools/techdoc_check.py")

# Каждый вопрос: файл есть, не пустой, его текст - в TECHDOC.md дословно.
for name in names:
    path = os.path.join(pdir, name + ".txt")
    if not os.path.isfile(path):
        fail(f"нет файла prompts/{name}.txt")
        continue
    text = open(path, encoding="utf-8").read().rstrip("\n")
    if not text.strip():
        fail(f"пустой файл prompts/{name}.txt")
    elif text not in d:
        fail(f"в TECHDOC.md другой текст: prompts/{name}.txt")

# Лишние файлы и неизвестные имена в коде.
files = {f[:-4] for f in os.listdir(pdir) if f.endswith(".txt")} if os.path.isdir(pdir) else set()
for extra in sorted(files - set(names)):
    fail(f"prompts/{extra}.txt не в PROMPT_NAMES - скрипт его не проверяет при старте")
for used in sorted(set(re.findall(r"prompt_get ([a-z_]+)", s)) - set(names) - {"game_word"}):
    fail(f"prompt_get {used}: нет в PROMPT_NAMES")

# Вопрос вписан прямо в код, а не взят из файла.
for line in re.findall(r'vision_ask "[^"]*" ("[^"]*"?)', s):
    if not line.startswith('"$(prompt_get '):
        fail(f"vision_ask с вопросом не из prompts/: {line[:60]}...")

# Функции vision, которых проверка не знает.
known = {"vision_check_corruption", "vision_check_freeze", "vision_check_game_lost",
         "vision_check_low_fps_once", "vision_check_low_fps"}
for fn in sorted(set(re.findall(r"^(vision_check_\w+)\(\) \{", s, re.M)) - known):
    fail(f"новая функция {fn} - добавь её вопрос в prompts/, TECHDOC.md и tools/techdoc_check.py")

ver = re.search(r'^VERSION="([0-9.]+)"', s, re.M).group(1)
if f"Версия: {ver} (одна" not in d:
    fail(f"версия в TECHDOC.md не {ver}")

print("TECHDOC.md соответствует коду" if not bad else f"расхождений: {bad}")
sys.exit(1 if bad else 0)
