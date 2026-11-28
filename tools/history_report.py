"""Отчёт по каналам из учёта событий (history.csv): таблицы для страницы с графиками.

Читает учёт (TECHDOC.md, раздел 16) и за последние N дней считает по каждому каналу
и по всем вместе: время в эфире, подтверждённые проблемы (ушли в группу или канал
не в списке алертов), отклонённые и пропущенные события, обрывы эфира, отставание
детектора. Результат - пять файлов JSON (список строк в каждом), их показывает
страница отчёта.

Запуск из папки сервиса (или с --history):
  python3 -I tools/history_report.py --out /папка              # за 30 дней до текущей минуты
  python3 -I tools/history_report.py --out /папка --days 7
  python3 -I tools/history_report.py --out /папка --history /путь/history.csv --now "2026-11-10 12:00:00"

Файлы:
  channels.json  строка на канал и строка `all`: эфир, проблемы, отказы, обрывы, период
  daily.json     день x канал (и `all`): то же по дням и проблемы по типам
  kinds.json     канал x тип события: исходы и сколько длились проблемы
  reasons.json   канал x тип x вердикт отказа
  alerts.json    подтверждённые проблемы списком, новые сверху

Как считается (правила чтения учёта - там же, в разделе 16):
  - период - N календарных дней, последний из них сегодняшний (неполный);
  - эфир: от `stream up` до `stream down`, незакрытый интервал идёт до момента отчёта;
  - трансляция - эфир без перерывов длиннее BREAK_SEC; `stream up` после настоящего
    `stream down` с перерывом короче BREAK_SEC - обрыв эфира;
  - проблема - событие с исходом `alert` или `muted`; её длительность - `seconds`
    строки `end` с той же папкой события (у чёрного экрана - самой строки события);
    `end` без папки (низкий FPS, потеря игры) относится к последней проблеме этого
    типа, если она сработала внутри закончившегося эпизода;
  - отставание детектора - от `lag start` до `lag end`, а без него до конца эфира.
"""
import argparse
import collections
import csv
import datetime as dt
import json
import os
import sys

BREAK_SEC = 600                    # перерыв в эфире короче - обрыв, а не новая трансляция
END_SLACK_SEC = 120                # на сколько проблема может опередить начало своего эпизода
KINDS = ["freeze", "low_fps", "blackscreen", "corruption", "corruption_visual",
         "no_audio", "too_loud", "head_hand", "game_lost"]
OUTCOMES = ("alert", "muted", "rejected", "skipped")
TIME_FMT = "%Y-%m-%d %H:%M:%S"
ALL = "all"


def read_ledger(path):
    rows = []
    with open(path, newline="", encoding="utf-8", errors="replace") as f:
        for n, r in enumerate(csv.reader(f)):
            if len(r) != 8 or r[0] == "time":
                continue
            try:
                t = dt.datetime.strptime(r[0], TIME_FMT)
            except ValueError:
                continue
            rows.append((t, n, r))
    rows.sort(key=lambda x: (x[0], x[1]))
    return rows


def num(s):
    try:
        return float(s)
    except ValueError:
        return None


def clip(a, b, lo, hi):
    a, b = max(a, lo), min(b, hi)
    return (a, b) if b > a else None


def by_day(a, b):
    """Интервал по календарным дням: (день, секунды)."""
    while a < b:
        nxt = dt.datetime.combine(a.date() + dt.timedelta(days=1), dt.time())
        e = min(b, nxt)
        yield a.date(), (e - a).total_seconds()
        a = e


def overlap(a, b, spans):
    return sum(max(0.0, (min(b, y) - max(a, x)).total_seconds()) for x, y in spans)


def build(rows, now, days):
    start = dt.datetime.combine(now.date() - dt.timedelta(days=days - 1), dt.time())
    week = dt.datetime.combine(now.date() - dt.timedelta(days=6), dt.time())
    prev_week = week - dt.timedelta(days=7)
    inside = lambda t: start <= t <= now

    air = collections.defaultdict(list)        # канал -> [(с, по)]
    lag = collections.defaultdict(list)
    air_open, lag_open = {}, {}
    breaks = collections.Counter()             # (канал, день)
    cnt = collections.Counter()                # (канал, день, тип, исход)
    reasons = collections.Counter()            # (канал, тип, вердикт)
    problem = collections.Counter()            # (канал, тип) -> секунды
    week_cnt = collections.Counter()           # (канал, 'now' | 'prev')
    events, by_event, pending, early_end = [], {}, {}, {}
    seen = set()

    def lasted(rec, kind, sec):
        if rec is not None and rec["seconds"] is None:
            rec["seconds"] = sec
            if rec["_in"]:
                problem[rec["channel"], kind] += sec

    for t, _, (_, ch, kind, result, reason, seconds, event, _src) in rows:
        if t > now:
            continue
        sec = num(seconds)
        if kind == "stream":
            if ch in lag_open and (result == "down" or reason == "start"):
                lag[ch].append((lag_open.pop(ch), t))
            if result == "up":
                if ch not in air_open:
                    air_open[ch] = t
                if not reason and sec is not None and sec < BREAK_SEC and inside(t):
                    breaks[ch, t.date()] += 1
                    seen.add(ch)
            elif result == "down" and ch in air_open:
                air[ch].append((air_open.pop(ch), t))
        elif kind == "lag":
            if result == "start":
                lag_open.setdefault(ch, t)
            elif result == "end":
                a = lag_open.pop(ch, None)
                if a is None and sec is not None:
                    a = t - dt.timedelta(seconds=sec)
                if a is not None:
                    lag[ch].append((a, t))
        elif result in OUTCOMES:
            rec = None
            if result in ("alert", "muted"):
                rec = {"time": t.strftime(TIME_FMT), "channel": ch, "kind": kind, "result": result,
                       "reason": reason, "seconds": None, "event": event, "_in": inside(t), "_t": t}
                if sec is not None:            # чёрный экран: длительность в самой строке
                    lasted(rec, kind, sec)
                events.append(rec)
                if t >= week:
                    week_cnt[ch, "now"] += 1
                elif t >= prev_week:
                    week_cnt[ch, "prev"] += 1
            if event:
                by_event[ch, event] = rec
                if (ch, event) in early_end:   # конец записан раньше исхода
                    lasted(rec, kind, early_end.pop((ch, event)))
            if rec is not None:
                pending[ch, kind] = rec
            if inside(t):
                cnt[ch, t.date(), kind, result] += 1
                seen.add(ch)
                if result == "rejected":
                    reasons[ch, kind, reason or "UNKNOWN"] += 1
        elif result == "end" and sec is not None:
            if event:
                if (ch, event) in by_event:
                    lasted(by_event[ch, event], kind, sec)
                else:
                    early_end[ch, event] = sec
            else:
                # Конец без папки события относится к последней проблеме этого типа, если она
                # сработала внутри закончившегося эпизода (он начался `seconds` назад).
                rec = pending.pop((ch, kind), None)
                if rec is not None and rec["_t"] >= t - dt.timedelta(seconds=sec + END_SLACK_SEC):
                    lasted(rec, kind, sec)
    for ch, a in air_open.items():
        air[ch].append((a, now))
    for ch, a in lag_open.items():
        lag[ch].append((a, now))

    air_day = collections.Counter()            # (канал, день) -> секунды
    casts, lag_sec = collections.Counter(), collections.Counter()
    for ch, spans in air.items():
        prev_end = None
        for a, b in spans:
            c = clip(a, b, start, now)
            if c:
                seen.add(ch)
                for d, s in by_day(*c):
                    air_day[ch, d] += s
                if prev_end is None or (a - prev_end).total_seconds() >= BREAK_SEC:
                    casts[ch] += 1
            prev_end = b
        for a, b in lag[ch]:
            c = clip(a, b, start, now)
            if c:
                lag_sec[ch] += overlap(c[0], c[1], spans)

    channels = sorted(seen)
    day_list = [start.date() + dt.timedelta(days=i) for i in range(days)]
    period = {"period_from": start.date().isoformat(), "period_to": now.date().isoformat(),
              "generated": now.strftime("%Y-%m-%d %H:%M")}

    def counts(chs, ds, kinds=KINDS):
        c = {r: sum(cnt[ch, d, k, r] for ch in chs for d in ds for k in kinds) for r in OUTCOMES}
        return {"confirmed": c["alert"] + c["muted"], "alerts": c["alert"], "muted": c["muted"],
                "rejected": c["rejected"], "skipped": c["skipped"]}

    def hours(chs, ds):
        return round(sum(air_day[ch, d] for ch in chs for d in ds) / 3600, 1)

    t_channels, t_daily, t_kinds, t_reasons = [], [], [], []
    for name, chs in [(ALL, channels)] + [(c, [c]) for c in channels]:
        h, c = hours(chs, day_list), counts(chs, day_list)
        t_channels.append({
            "channel": name, "air_hours": h, "broadcasts": sum(casts[x] for x in chs),
            "breaks": sum(breaks[x, d] for x in chs for d in day_list), **c,
            "per_100h": round(c["confirmed"] / h * 100, 1) if h >= 1 else None,
            "problem_min": round(sum(problem[x, k] for x in chs for k in KINDS) / 60, 1),
            "lag_min": round(sum(lag_sec[x] for x in chs) / 60, 1),
            "confirmed_7d": sum(week_cnt[x, "now"] for x in chs),
            "confirmed_prev7d": sum(week_cnt[x, "prev"] for x in chs), **period})
        for d in day_list:
            row = {"day": d.isoformat(), "channel": name, "air_hours": hours(chs, [d]), **counts(chs, [d]),
                   "breaks": sum(breaks[x, d] for x in chs)}
            for k in KINDS:
                row[k] = sum(cnt[x, d, k, r] for x in chs for r in ("alert", "muted"))
            if name == ALL or row["air_hours"] or any(row[f] for f in ("confirmed", "rejected", "skipped", "breaks")):
                t_daily.append(row)
        for k in KINDS:
            row = {"channel": name, "kind": k, **counts(chs, day_list, [k]),
                   "problem_min": round(sum(problem[x, k] for x in chs) / 60, 1)}
            if any(row[f] for f in ("confirmed", "rejected", "skipped")):
                t_kinds.append(row)
        rs = collections.Counter()
        for (x, k, r), n in reasons.items():
            if x in chs:
                rs[k, r] += n
        t_reasons += [{"channel": name, "kind": k, "reason": r, "count": n}
                      for (k, r), n in sorted(rs.items(), key=lambda kv: (-kv[1], kv[0]))]
    t_alerts = [{f: v for f, v in e.items() if f[0] != "_"} for e in reversed(events) if e["_in"]]
    return {"channels": t_channels, "daily": t_daily, "kinds": t_kinds, "reasons": t_reasons,
            "alerts": t_alerts}


def main():
    ap = argparse.ArgumentParser(description="Отчёт по каналам из учёта событий (history.csv)")
    ap.add_argument("--history", default="detectors/.supervisor/history.csv", help="файл учёта")
    ap.add_argument("--out", required=True, help="папка для файлов отчёта")
    ap.add_argument("--days", type=int, default=30, help="сколько дней в отчёте (по умолчанию 30)")
    ap.add_argument("--now", help='момент отчёта "ГГГГ-ММ-ДД ЧЧ:ММ:СС" (по умолчанию сейчас)')
    a = ap.parse_args()
    if a.days < 1:
        sys.exit("--days: нужен хотя бы один день")
    if not os.path.isfile(a.history):
        sys.exit(f"нет файла учёта: {a.history}")
    now = dt.datetime.strptime(a.now, TIME_FMT) if a.now else dt.datetime.now().replace(microsecond=0)
    rows = read_ledger(a.history)
    tables = build(rows, now, a.days)
    os.makedirs(a.out, exist_ok=True)
    for name, table in tables.items():
        with open(os.path.join(a.out, name + ".json"), "w", encoding="utf-8") as f:
            json.dump(table, f, ensure_ascii=False, separators=(",", ":"))
    total = tables["channels"][0]
    print(f"учёт: {len(rows)} строк" + (f", с {rows[0][0]} по {rows[-1][0]}" if rows else ""))
    print(f"период: {total['period_from']} - {total['period_to']}, каналов: {len(tables['channels']) - 1}")
    print(f"эфир {total['air_hours']} ч, проблем {total['confirmed']} (в группу {total['alerts']}, "
          f"без отправки {total['muted']}), отклонено {total['rejected']}, пропущено {total['skipped']}, "
          f"обрывов {total['breaks']}")
    print(f"записано в {a.out}: " + ", ".join(f"{n}.json ({len(t)})" for n, t in tables.items()))


if __name__ == "__main__":
    main()
