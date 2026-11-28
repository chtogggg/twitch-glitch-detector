"""Перенос прошлых событий из журнала сервиса в учёт (history.csv).

Детектор ведёт учёт сам с версии 1.31.0 (TECHDOC.md, раздел 16). Всё, что было
раньше, осталось только в журнале systemd. Инструмент читает журнал и дописывает
в учёт те же строки, какие написал бы детектор, с пометкой `j` в последнем столбце
(у строк детектора там `d`).

Запуск из папки сервиса (или с --out):
  python3 -I tools/history_backfill.py --dry-run     # только сводка, файл не трогает
  python3 -I tools/history_backfill.py               # дописать в detectors/.supervisor/history.csv
  python3 -I tools/history_backfill.py --since 2026-10-09 --out /путь/history.csv
  python3 -I tools/history_backfill.py --journal файл  # вместо journalctl - его вывод (-o short-iso)

Повторный запуск безопасен: строка, которая в учёте уже есть, второй раз не
пишется. Секунды при сравнении не учитываются: их значение зависит от того, с какого
места читался журнал (перерыв эфира считается от строки о его начале, а если она
осталась раньше --since - берётся округлённым из текста строки о возвращении).
Строки не пишутся и там, где учёт уже ведёт сам детектор: у канала на
версии 1.31.0 и новее и позже первой строки `d` в файле. Файл только дополняется.

Чего в журнале нет и что поэтому восстановить нельзя:
  - конец пропажи звука, громкого звука и «Головы руки» (строк `end` у них не будет);
  - уходил ли алерт в группу. С 1.23.0 до 1.26.0 алерты по умолчанию шли только с
    каналов MUTED_EXCEPT - у остальных каналов на этих версиях вместо `alert`
    пишется `muted`;
  - событие с проверкой vision, у которого в журнале нет ни отказа, ни
    подтверждения (канал остановили посреди проверки) - пропускается, счётчик в сводке.
Последние PENDING_SEC секунд журнала не разбираются: исход события ещё не записан.
"""
import argparse
import collections
import datetime as dt
import os
import re
import subprocess
import sys

HEADER = "time,channel,kind,result,reason,seconds,event,src"
LEDGER_SINCE = (1, 31, 0)          # с этой версии детектор пишет учёт сам
MUTED_FROM, MUTED_TO = (1, 23, 0), (1, 26, 0)
MUTED_EXCEPT = {"cs2_paragon_ru", "cs2_paragon_ru2", "cs2_paragon_ru3"}
GATED = {"freeze", "low_fps", "corruption_visual"}   # алерт только после проверки
PENDING_SEC = 300
NOT_CHANNEL = {"detect", "buffer", "dataset", "cpu", "disk", "live", "bot"}

KINDS = "freeze|low_fps|blackscreen|corruption_visual|corruption|no_audio|too_loud|head_hand"
TS = r"\d{8}_\d{6}"
RE_JOURNAL = re.compile(r"^(\d{4}-\d\d-\d\d)T(\d\d:\d\d:\d\d)\S* \S+ \S+: (.*)$")
RE_MSG = re.compile(r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)?\] (.*)$")
RE_TAG = re.compile(r"^\[([^\]]+)\] ?(.*)$")
RE_VERSION = re.compile(r"^twitch-glitch-detector v(\d+)\.(\d+)\.(\d+)")
RE_STARTED = re.compile(r"^запущен канал ([a-z0-9_]+) ")
RE_CREATE = re.compile(rf"^({KINDS}) -> \S*?/((?:{KINDS})_({TS}))(?: \((.*)\))?$")
RE_OUTCOME = re.compile(rf"^((?:{KINDS}|game_lost)_({TS}))(: | склеен)(.*)$")
RE_DOWN = re.compile(rf"^stream_down -> \S*?(stream_down_{TS})(?: \(закончилась ~(\d{{4}}-\d\d-\d\d \d\d:\d\d:\d\d))?")
RE_UP = re.compile(r"^stream_up -> началась, перерыв был (.*?) \((.*)\)$")
RE_FREEZE_END = re.compile(rf"^фриз закончился, длился ([\d.]+) с \((freeze_{TS})\)")
RE_DUR = re.compile(r"^(?:(\d+)ч)? ?(?:(\d+)м)? ?(?:(\d+)с)?")
RE_SECOND = re.compile(r"вторая модель \S+ ответила ([A-Z_]+)")
RE_CONFIRM = re.compile(r"подтвердила \(([A-Z_]+)\)")

# Текст причины в журнале -> код вердикта, как его пишет детектор.
REJECT_TEXT = (
    ("локальная модель: не игра", "LOCAL_NO_GAME"),
    ("локальная модель: порчи на кадре нет", "LOCAL_NO_BRAK"),
    ("игра не идёт", "NO_GAME"),
    ("похоже на обычный кат", "CUT"),
    ("похоже на легитимно малоподвижный", "STATIC_OK"),
    ("похоже на законно статичный", "STATIC_OK"),
    ("чёрные полосы", "LETTERBOX"),
    ("миникарты нет", "NO_MINIMAP"),
    ("записанный ролик вне игры", "CLIP"),
    ("реальный fps перед фризом", "LOW_FPS"),
    ("идёт повтор или хайлайт", "REPLAY"),
    ("алерт выключен", "GLITCH_MEASURED"),
    ("картинка движется не больше чем", "LOW_MOTION"),
    ("на отрезке фриза картинка шла", "MOVING"),
)


def to_dt(s):
    return dt.datetime.strptime(s, "%Y-%m-%d %H:%M:%S")


def parse_dur(s):
    """«2ч 05м» / «5м 30с» / «42с» -> секунды (format_duration детектора наоборот)."""
    m = RE_DUR.match(s)
    if not m or not any(m.groups()):
        return ""
    h, mi, sec = (int(x or 0) for x in m.groups())
    return str(h * 3600 + mi * 60 + sec)


class Channel:
    def __init__(self):
        self.version = None     # версия текущего запуска канала
        self.live = None        # идёт ли эфир: None - неизвестно
        self.lag_from = None    # начало эпизода отставания
        self.down_since = {}    # папка stream_down -> когда эфир закончился

    def muted(self, name):
        return bool(self.version) and MUTED_FROM <= self.version < MUTED_TO and name not in MUTED_EXCEPT

    def own_ledger(self):
        return bool(self.version) and self.version >= LEDGER_SINCE


class Event:
    def __init__(self, kind, label, ts, secs, sent):
        self.kind, self.label, self.secs, self.sent = kind, label, secs, sent
        self.time = f"{ts[0:4]}-{ts[4:6]}-{ts[6:8]} {ts[9:11]}:{ts[11:13]}:{ts[13:15]}"
        self.reject = None
        self.confirmed = ""
        self.evidence = False
        self.game_lost = False


class Backfill:
    def __init__(self):
        self.channels = collections.defaultdict(Channel)
        self.events = {}            # (канал, вид, метка времени) -> Event
        self.rows = []              # (время, канал, вид, исход, причина, секунды, папка)
        self.last = ""              # время последней разобранной строки журнала
        self.first = ""
        self.lines = 0
        self.skipped_own = 0
        self.unknown = collections.Counter()
        self.orphans = 0

    def row(self, name, time, kind, result, reason="", secs="", event=""):
        if self.channels[name].own_ledger():
            self.skipped_own += 1
            return
        self.rows.append((time, name, kind, result, reason, str(secs), event))

    def stopped(self, name, time):
        """Канал перестал работать: открытый эфир закрывается, отставание сбрасывается."""
        ch = self.channels[name]
        if ch.live:
            self.row(name, time, "stream", "down", "stop")
        ch.live = None
        ch.lag_from = None

    def all_stopped(self):
        for name in list(self.channels):
            self.stopped(name, self.last)

    def feed(self, line):
        line = line.rstrip("\n")
        m = RE_JOURNAL.match(line)
        if not m:
            # Перезагрузка сервера: «Остановка...» каналы написать не успели.
            if line.startswith("-- Boot "):
                self.all_stopped()
            return
        self.lines += 1
        jtime = f"{m.group(1)} {m.group(2)}"
        mm = RE_MSG.match(m.group(3))
        if not mm:
            return
        t = mm.group(1) or jtime    # «[] [канал] Остановка...» - время берём у журнала
        rest = mm.group(2)
        prev, self.last = self.last or t, t
        self.first = self.first or t

        if RE_VERSION.match(rest) and "список каналов" in rest:
            self.last = prev
            self.all_stopped()      # новый диспетчер: прежние каналы уже не работают
            self.last = t
            return
        mt = RE_TAG.match(rest)
        if not mt:
            return
        tag, body = mt.group(1), mt.group(2)
        if tag == "диспетчер":
            ms = RE_STARTED.match(body)
            if ms:
                self.stopped(ms.group(1), prev)
            return
        if not re.fullmatch(r"[a-z0-9_]+", tag) or tag in NOT_CHANNEL:
            return
        name, ch = tag, self.channels[tag]

        mv = RE_VERSION.match(body)
        if mv:
            self.stopped(name, prev)   # упал без «Остановка...» - эфир закрываем прошлой строкой
            ch.version = tuple(int(x) for x in mv.groups())
        elif body.startswith("Остановка..."):
            self.stopped(name, t)
        elif body.startswith("[detect] "):
            self.detect(name, ch, t, body[9:])
        elif body.startswith("[EVENT] "):
            self.event(name, ch, t, body[8:])

    def detect(self, name, ch, t, s):
        m = RE_FREEZE_END.match(s)
        if m:
            self.row(name, t, "freeze", "end", "", m.group(1), m.group(2))
        elif s.startswith("обнаружен уже идущий стрим при старте монитора"):
            self.row(name, t, "stream", "up", "start")
            ch.live = True
        elif s.startswith("канал офлайн при старте монитора"):
            self.row(name, t, "stream", "down", "start")
            ch.live = False
        elif s.startswith("low_fps восстановился, держался "):
            self.row(name, t, "low_fps", "end", "", parse_dur(s[len("low_fps восстановился, держался "):]))
        elif s.startswith("картинка игры вернулась, пропадала "):
            self.row(name, t, "game_lost", "end", "", parse_dur(s[len("картинка игры вернулась, пропадала "):]))
        elif s.startswith("freeze, пока детектор отстаёт от эфира"):
            self.row(name, t, "freeze", "skipped", "LAG")
        elif s.startswith("fps ~") and "пока детектор отстаёт от эфира" in s:
            self.row(name, t, "low_fps", "skipped", "LAG")
        elif s.startswith("детектор отстаёт от эфира (скорость"):
            self.row(name, t, "lag", "start", "speed")
            ch.lag_from = t
        elif s.startswith("детектор отстаёт от эфира: поток не успевает"):
            self.row(name, t, "lag", "start", "skip")
            ch.lag_from = t
        elif s.startswith("детектор догнал эфир"):
            secs = int((to_dt(t) - to_dt(ch.lag_from)).total_seconds()) if ch.lag_from else ""
            self.row(name, t, "lag", "end", "", secs)
            ch.lag_from = None

    def event(self, name, ch, t, s):
        m = RE_DOWN.match(s)
        if m:
            since = m.group(2) or t
            ch.down_since[m.group(1)] = since
            self.row(name, since, "stream", "down", "", "", m.group(1))
            ch.live = False
            return
        m = RE_UP.match(s)
        if m:
            label = os.path.basename(m.group(2))
            if label:
                since = ch.down_since.get(label)
                secs = int((to_dt(t) - to_dt(since)).total_seconds()) if since else parse_dur(m.group(1))
                self.row(name, t, "stream", "up", "", secs, label)
            else:
                self.row(name, t, "stream", "up")
            ch.live = True
            return
        m = RE_CREATE.match(s)
        if m:
            kind, label, ts, detail = m.groups()
            secs = ""
            if kind == "blackscreen" and detail:
                md = re.match(r"Длительность: ([\d.]+) с", detail)
                secs = md.group(1) if md else ""
            if not ch.own_ledger():
                self.events.setdefault((name, kind, ts), Event(kind, label, ts, secs, "muted" if ch.muted(name) else "alert"))
            else:
                self.skipped_own += 1
            return
        m = RE_OUTCOME.match(s)
        if not m:
            return
        label, ts, sep, text = m.groups()
        kind = label[: -len(ts) - 1]
        # «Пропала картинка игры» - это фриз, папку которого детектор переименовал.
        ev = self.events.get((name, "freeze" if kind == "game_lost" else kind, ts))
        if ev is None:
            if not ch.own_ledger():
                self.orphans += 1
            return
        if sep == " склеен" or "видео отправлю вместе" in text:
            ev.evidence = True
        elif "vision-проверка отклонила" in text or "отклонено без vision" in text:
            code = ""
            ms = RE_SECOND.search(text)
            if ms:
                code = ms.group(1)
            else:
                code = next((c for needle, c in REJECT_TEXT if needle in text), "")
            if not code:
                self.unknown[re.sub(r"\d+", "N", text)[:120]] += 1
            ev.reject = ev.reject or code or "UNKNOWN"
        elif "этот кадр уже замирал раньше" in text:
            ev.reject = ev.reject or "REPEAT"
        elif "просадка длилась меньше" in text:
            ev.reject = ev.reject or "SHORT"
        elif "картинка игры уже пропала раньше" in text:
            ev.reject = ev.reject or "GAME_LOST"
        elif kind == "game_lost" and text.startswith("пропала картинка игры"):
            ev.game_lost = True
        else:
            mc = RE_CONFIRM.search(text)
            if mc:
                ev.confirmed = mc.group(1)

    def finish(self):
        """Исходы событий - когда журнал прочитан целиком. Возвращает (без исхода, ждут исхода)."""
        no_outcome, pending = [], 0
        edge = (to_dt(self.last) - dt.timedelta(seconds=PENDING_SEC)).strftime("%Y-%m-%d %H:%M:%S") if self.last else ""
        for (name, _, ts), ev in self.events.items():
            if ev.time > edge:
                pending += 1
            elif ev.game_lost:
                self.rows.append((ev.time, name, "game_lost", ev.sent, "", "", f"game_lost_{ts}"))
            elif ev.reject:
                self.rows.append((ev.time, name, ev.kind, "rejected", "" if ev.reject == "UNKNOWN" else ev.reject, "", ev.label))
            elif ev.kind not in GATED:
                self.rows.append((ev.time, name, ev.kind, ev.sent, "", ev.secs, ev.label))
            elif ev.confirmed or ev.evidence:
                self.rows.append((ev.time, name, ev.kind, ev.sent, ev.confirmed, "", ev.label))
            else:
                no_outcome.append((name, ev.label))
        self.rows = [r for r in self.rows if r[0] <= edge]
        self.rows.sort(key=lambda r: r[0])
        return no_outcome, pending


def journal_lines(args):
    if args.journal == "-":
        yield from sys.stdin
    elif args.journal:
        with open(args.journal, encoding="utf-8", errors="replace") as f:
            yield from f
    else:
        cmd = ["journalctl", "-u", args.unit, "--since", args.since, "--no-pager", "-o", "short-iso"]
        if args.until:
            cmd += ["--until", args.until]
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, encoding="utf-8", errors="replace") as p:
            yield from p.stdout
        if p.returncode:
            sys.exit(f"journalctl завершился с кодом {p.returncode}")


def same(line):
    """Ключ строки учёта без столбца секунд."""
    f = line.split(",")
    return tuple(f[:5] + f[6:]) if len(f) == 8 else line


def main():
    ap = argparse.ArgumentParser(description="Перенос прошлых событий из журнала сервиса в учёт (history.csv).")
    ap.add_argument("--since", default=(dt.date.today() - dt.timedelta(days=35)).isoformat(),
                    help="с какого дня читать журнал, ГГГГ-ММ-ДД (по умолчанию - 35 дней назад)")
    ap.add_argument("--until", help="по какой момент читать журнал (по умолчанию - до конца)")
    ap.add_argument("--journal", help="читать не journalctl, а файл с его выводом (-o short-iso); «-» - stdin")
    ap.add_argument("--unit", default="twitch-glitch-detector", help="юнит systemd")
    ap.add_argument("--out", default="detectors/.supervisor/history.csv", help="файл учёта")
    ap.add_argument("--dry-run", action="store_true", help="только сводка, файл не трогать")
    args = ap.parse_args()

    if not args.dry_run and not os.path.isdir(os.path.dirname(os.path.abspath(args.out))):
        sys.exit(f"нет папки для {args.out} - запусти из папки сервиса или укажи --out")

    b = Backfill()
    for line in journal_lines(args):
        b.feed(line)
    no_outcome, pending = b.finish()

    # Что в учёте уже есть: свои прошлые строки (j) и с какого момента пишет детектор (d).
    have = collections.Counter()
    own_from = ""
    existed = os.path.isfile(args.out) and os.path.getsize(args.out) > 0
    if existed:
        with open(args.out, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.rstrip("\n")
                if line.endswith(",j"):
                    have[same(line)] += 1
                elif line.endswith(",d") and (not own_from or line[:19] < own_from):
                    own_from = line[:19]
    new, dup, late = [], 0, 0
    for r in b.rows:
        line = ",".join(r) + ",j"
        if own_from and r[0] >= own_from:
            late += 1
        elif have[same(line)] > 0:
            have[same(line)] -= 1
            dup += 1
        else:
            new.append(line)

    print(f"журнал: {b.lines} строк, с {b.first or '-'} по {b.last or '-'}")
    stat = collections.defaultdict(collections.Counter)
    for r in b.rows:
        stat[r[1]][f"{r[2]} {r[3]}"] += 1
    for name in sorted(stat):
        print(f"  {name}: " + ", ".join(f"{k} {n}" for k, n in sorted(stat[name].items())))
    print(f"строк учёта из журнала: {len(b.rows)}; новых {len(new)}, уже были {dup}"
          + (f", позже начала учёта детектором ({own_from}) {late}" if own_from else ""))
    if b.skipped_own:
        print(f"пропущено строк журнала от версий, которые ведут учёт сами: {b.skipped_own}")
    if pending:
        print(f"ждут исхода (последние {PENDING_SEC} с журнала): {pending}")
    if b.orphans:
        print(f"строк исхода без строки события (событие началось до начала журнала): {b.orphans}")
    if no_outcome:
        print(f"без исхода в журнале, пропущено: {len(no_outcome)}; например: "
              + ", ".join(f"{n} {lb}" for n, lb in no_outcome[:5]))
    for text, n in b.unknown.most_common():
        print(f"незнакомая причина отказа ({n}), записана без кода: {text}")

    if args.dry_run or not new:
        return
    data = ("" if existed else HEADER + "\n") + "\n".join(new) + "\n"
    fd = os.open(args.out, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o664)
    try:
        buf = data.encode("utf-8")
        while buf:
            buf = buf[os.write(fd, buf):]
    finally:
        os.close(fd)
    if not existed:
        os.chmod(args.out, 0o664)
    print(f"дописано в {args.out}: {len(new)}")


if __name__ == "__main__":
    main()
