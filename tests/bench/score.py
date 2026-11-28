"""Подсчёт стенда: алерты прогона против разметки эталонов.

Usage: python3 -I score.py <папка прогона> [--baseline файл.json] [--save-baseline]

Алерт - сообщение в Telegram (tg.jsonl), тип - по первой строке (подписи из
event_label в скрипте). Служебные сообщения (запуск, восстановление, начало и
конец эфира) не считаются. Алерт засчитывается событию эталона того же рода, если
пришёл в окне [начало - 1 с, конец + запас рода] (запас - время, за которое
скрипт успевает сообщить: у низкого FPS это 3 замера по 10 с, vision и ожидание).
  верный      - первый алерт на событие, которое должно алертить;
  повтор      - ещё один алерт на то же событие;
  лишний      - алерт без события или на событии ниже порога (expect "none").
Precision = верные / все алерты о проблемах (повторы и лишние её снижают).
Recall = события, на которые пришёл алерт / все события, которые должны алертить.
Время обнаружения - от начала события в эфире до вызова curl с алертом.
Эталоны, не прошедшие проверку при сборке (verify), в итог не идут.
"""
import json
import os
import re
import statistics
import sys

MATCH = {"freeze": {"freeze"}, "black": {"blackscreen"}, "game_lost": {"game_lost"}, "low_fps": {"low_fps"},
         "corruption": {"corruption", "corruption_visual"}, "no_audio": {"no_audio"}, "too_loud": {"too_loud"},
         "head_hand": {"head_hand"}}
# corruption 30: «Ошибка декодера» ждёт DECODER_END_GRACE (9 с), не конец ли эфира (15.11)
MARGIN = {"freeze": 20, "black": 15, "game_lost": 40, "low_fps": 70, "corruption": 30, "no_audio": 30,
          "too_loud": 15, "head_hand": 15}
PROBLEM = set().union(*MATCH.values())
NAMES = {"freeze": "фриз", "black": "чёрный экран", "game_lost": "пропала игра", "low_fps": "низкий FPS",
         "corruption": "порча картинки", "no_audio": "пропал звук", "too_loud": "громко", "head_hand": "«Голова рука»"}
# Ошибки декодера в журнале детектора; SCRIPT_ERR - то, на что скрипт шлёт «Ошибку
# декодера» (DECODER_ERROR_RE из скрипта, у старых версий - прежние три шаблона)
DECODE = re.compile(r"Decoding error|Error submitting packet|error while decoding|concealing|corrupt decoded frame|"
                    r"Missing reference picture|reference picture missing|decode_slice_header error|mmco: unref|"
                    r"illegal short term buffer state|co located POCs unavailable|reference overflow")
SCRIPT_ERR = re.compile(r"concealing bitstream errors|corrupt decoded frame|error while decoding")
OUTCOMES = (("vision-проверка отклонила", "отклонено vision"), ("vision-проверка подтвердила", "подтверждено vision"),
            ("отклонено без vision (локальная модель", "отклонено локальной моделью"),
            ("уже замирал раньше", "повтор ролика"), ("просадка длилась меньше", "короткая просадка"),
            ("картинка игры уже пропала раньше", "повтор пропажи игры"), ("картинка движется не больше чем в", "малое движение (клетки)"), ("пропала картинка игры (", "пропала игра"))


def labels(script):
    """Первая строка алерта -> тип, из event_label в скрипте (чтобы не расходиться с ним)."""
    src = open(script, encoding="utf-8").read()
    body = re.search(r"^event_label\(\) \{\n(.*?)^\}", src, re.S | re.M).group(1)
    return {txt: t for t, txt in re.findall(r'^\s*([a-z_]+)\)\s+echo "([^"]+)"', body, re.M)}


def alert_type(text, lab):
    first = (text or "").split("\n", 1)[0]
    if first.startswith("🐌🧩"):
        return "low_fps"
    return lab.get(first, "other:" + first[:40])


def jsonl(path):
    out = []
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            try:
                out.append(json.loads(line))
            except ValueError:
                pass
    return out


def candidates(d):
    """Срабатывания детекторов по журналу скрипта: тип, исход, замеры (measure.txt)."""
    cand, by_label = [], {}
    log = os.path.join(d, "script.log")
    if not os.path.exists(log):
        return cand, {}
    notes = {"debounce": 0, "suppressed": 0}
    for line in open(log, encoding="utf-8", errors="replace"):
        m = re.search(r"\[EVENT\] (\w+) -> \S*/(\w+_\d{8}_\d{6})", line)
        if m and m.group(1) in ("stream_down", "stream_up"):
            continue
        if m:
            c = {"type": m.group(1), "label": m.group(2), "outcome": "алерт без vision"}
            cand.append(c)
            by_label[c["label"]] = c
            continue
        m = re.search(r"\[EVENT\] (\w+_\d{8}_\d{6}): (.*)", line)
        if m:
            # фриз, ставший «пропала картинка игры», дальше пишется под новым именем
            lab = m.group(1) if m.group(1) in by_label else m.group(1).replace("game_lost_", "freeze_", 1)
            if lab in by_label:
                for key, name in OUTCOMES:
                    if key in m.group(2):
                        by_label[lab]["outcome"] = name
                continue
        if "debounce, пропуск" in line:
            notes["debounce"] += 1
        elif "не шлём, о" in line:
            notes["suppressed"] += 1
    ev = os.path.join(d, "work", "glitch_events")
    for c in cand:
        for lab in (c["label"], c["label"].replace(c["type"], "game_lost", 1)):
            mf = os.path.join(ev, lab, "measure.txt")
            if os.path.exists(mf):
                c["measure"] = dict(line.strip().split(": ", 1) for line in open(mf, encoding="utf-8") if ": " in line)
    raw = os.path.join(ev, "detector_raw.log")
    notes["decode_errors"] = notes["decode_errors_matched"] = 0
    if os.path.exists(raw):
        for line in open(raw, encoding="utf-8", errors="replace"):
            if DECODE.search(line):
                notes["decode_errors"] += 1
                if SCRIPT_ERR.search(line):
                    notes["decode_errors_matched"] += 1
    return cand, notes


def score_case(d, case, lab):
    t0 = float(open(os.path.join(d, "t0")).read())
    alerts = []
    for r in jsonl(os.path.join(d, "tg.jsonl")):
        if r.get("method") != "sendMessage":
            continue
        typ = alert_type(r.get("text"), lab)
        if typ in PROBLEM:
            alerts.append({"t": round(r["t"] - t0, 1), "type": typ, "text": r["text"].split("\n", 1)[0]})
        elif typ.startswith("other:"):
            alerts.append({"t": round(r["t"] - t0, 1), "type": "other", "text": typ[6:]})
    alerts.sort(key=lambda a: a["t"])
    events = [dict(e, alerts=[]) for e in case["events"]]
    for a in alerts:
        if a["type"] == "other":
            a["verdict"] = "служебное?"
            continue
        cands = [e for e in events if a["type"] in MATCH[e["type"]]
                 and e["start"] - 1 <= a["t"] <= e["end"] + MARGIN[e["type"]]]
        pos = [e for e in cands if e["expect"] == "alert"]
        fresh = [e for e in pos if not e["alerts"]]
        if fresh:
            e = min(fresh, key=lambda x: x["start"])
            a["verdict"] = "верный"
        elif pos:
            e = pos[0]
            a["verdict"] = "повтор"
        elif cands:
            e = cands[0]
            a["verdict"] = "лишний (событие ниже порога)"
        else:
            e = None
            a["verdict"] = "лишний"
        if e is not None:
            e["alerts"].append(a["t"])
            if a["verdict"] == "верный":
                e["latency"] = round(a["t"] - e["start"], 1)
    cand, notes = candidates(d)
    vis = jsonl(os.path.join(d, "vision.jsonl"))
    hang = open(os.path.join(d, "hang.txt"), encoding="utf-8").read().strip() if os.path.exists(os.path.join(d, "hang.txt")) else ""
    lag = 0.0
    sl = os.path.join(d, "server.log")
    if os.path.exists(sl):
        for line in open(sl, encoding="utf-8"):
            m = re.search(r"отставал до ([\d.]+) с", line)
            if m:
                lag = max(lag, float(m.group(1)))
    return {"name": case["name"], "title": case["title"], "valid": case.get("verify", {}).get("ok", True),
            "verify_problems": case.get("verify", {}).get("problems", []), "events": events,
            "alerts": [a for a in alerts if a["type"] != "other"], "other": [a for a in alerts if a["type"] == "other"],
            "candidates": cand, "notes": notes, "vision": [{"kind": v.get("kind"), "answer": v.get("answer"),
                                                             "pos": v.get("pos")} for v in vis],
            "hang": hang, "lag": round(lag, 1)}


def totals(results):
    t = {"tp": 0, "dup": 0, "fp": 0, "fn": 0, "positive": 0, "by_type": {}}
    lat = {}
    for r in results:
        if not r["valid"]:
            continue
        for a in r["alerts"]:
            v = a["verdict"]
            t["tp" if v == "верный" else "dup" if v == "повтор" else "fp"] += 1
        for e in r["events"]:
            bt = t["by_type"].setdefault(e["type"], {"events": 0, "found": 0, "fp": 0})
            if e["expect"] == "alert":
                t["positive"] += 1
                bt["events"] += 1
                if e.get("latency") is not None:
                    bt["found"] += 1
                    lat.setdefault(e["type"], []).append(e["latency"])
                else:
                    t["fn"] += 1
        for a in r["alerts"]:
            if a["verdict"].startswith("лишний"):
                kind = next((k for k, v in MATCH.items() if a["type"] in v), a["type"])
                t["by_type"].setdefault(kind, {"events": 0, "found": 0, "fp": 0})["fp"] += 1
    n = t["tp"] + t["dup"] + t["fp"]
    t["precision"] = round(t["tp"] / n, 3) if n else None
    t["recall"] = round(t["tp"] / t["positive"], 3) if t["positive"] else None
    all_lat = [x for v in lat.values() for x in v]
    t["latency_median"] = round(statistics.median(all_lat), 1) if all_lat else None
    for k, v in lat.items():
        t["by_type"][k]["latency"] = [min(v), round(statistics.median(v), 1), max(v)]
    return t


def fmt_pct(x):
    return "-" if x is None else f"{x * 100:.0f}%"


def report(meta, results, tot, base):
    out = []
    dur = int(meta.get("finished", meta.get("started", 0))) - int(meta.get("started", 0))
    out.append(f"Стенд: скрипт v{meta.get('version', '?')} ({meta.get('git', '?')}), vision: {meta.get('vision')}, "
               f"эталонов {len(results)}, {dur // 60} мин {dur % 60} с")
    out.append(f"Precision {fmt_pct(tot['precision'])} (верных {tot['tp']}, повторов {tot['dup']}, лишних {tot['fp']}), "
               f"Recall {fmt_pct(tot['recall'])} ({tot['tp']} из {tot['positive']} событий), "
               f"время обнаружения: медиана {tot['latency_median'] if tot['latency_median'] is not None else '-'} с")
    out.append("")
    out.append("По родам событий (найдено / всего, лишних, время мин / медиана / макс):")
    for k in MATCH:
        bt = tot["by_type"].get(k)
        if not bt:
            continue
        lt = bt.get("latency")
        out.append(f"  {NAMES[k]:<16} {bt['found']}/{bt['events']:<4} лишних {bt['fp']:<3} "
                   + (f"{lt[0]} / {lt[1]} / {lt[2]} с" if lt else ""))
    out.append("")
    out.append("Эталоны:")
    for r in results:
        flags = []
        if not r["valid"]:
            flags.append("ЭТАЛОН НЕ ПРОШЁЛ ПРОВЕРКУ: " + "; ".join(r["verify_problems"]))
        if r["hang"]:
            flags.append("ЗАВИСАНИЕ: " + r["hang"])
        if r["lag"] > 3:
            flags.append(f"детектор отставал от эфира до {r['lag']} с")
        bad = any(a["verdict"] != "верный" for a in r["alerts"]) or any(
            e["expect"] == "alert" and e.get("latency") is None for e in r["events"])
        out.append(f"  {'✗' if bad or r['hang'] else '✓'} {r['name']:<16} {r['title']}" + ("".join(f"\n      ⚠ {f}" for f in flags)))
        for e in r["events"]:
            what = f"{NAMES[e['type']]} {e['start']:g}-{e['end']:g} с"
            if e["expect"] == "alert":
                out.append(f"      {what}: " + (f"алерт через {e['latency']} с" if e.get("latency") is not None else "ПРОПУЩЕН"))
            elif e["alerts"]:
                out.append(f"      {what} (ниже порога): лишний алерт")
        for a in r["alerts"]:
            if a["verdict"] != "верный":
                out.append(f"      {a['verdict']}: «{a['text']}» на {a['t']} с")
        cs = {}
        for c in r["candidates"]:
            o = c["outcome"]
            if meta.get("vision") == "off" and o == "подтверждено vision":
                o = "vision недоступна - алерт (fail-open)"
            cs.setdefault(c["type"], []).append(o)
        if cs:
            parts = []
            for t, outs in cs.items():
                cnt = {}
                for o in outs:
                    cnt[o] = cnt.get(o, 0) + 1
                parts.append(f"{t}×{len(outs)} (" + ", ".join(f"{o} {n}" for o, n in cnt.items()) + ")")
            out.append("      срабатывания: " + "; ".join(parts))
        if r["notes"].get("decode_errors"):
            out.append(f"      ошибок декодера в журнале детектора: {r['notes']['decode_errors']}, "
                       f"из них под шаблоны скрипта: {r['notes']['decode_errors_matched']}")
        if r["notes"].get("debounce") or r["notes"].get("suppressed"):
            out.append(f"      без события: кулдаун {r['notes'].get('debounce', 0)}, на «Голове руке» / пропавшей игре "
                       f"{r['notes'].get('suppressed', 0)}")
        meas = [f"{c['type']}: " + ", ".join(f"{k}={v}" for k, v in c["measure"].items())
                for c in r["candidates"] if c.get("measure")]
        if meas:
            out.append("      замеры: " + "; ".join(meas))
    if base:
        out.append("")
        out.append(f"Сравнение с baseline ({base.get('date', '?')}, v{base.get('version', '?')}):")
        bt = base["totals"]
        bc = base.get("cases", {})
        if set(bc) <= {r["name"] for r in results} and meta.get("vision") == base.get("vision"):
            fmt_s = lambda x: "-" if x is None else f"{x} с"
            out.append(f"  Precision {fmt_pct(bt.get('precision'))} -> {fmt_pct(tot['precision'])}, "
                       f"Recall {fmt_pct(bt.get('recall'))} -> {fmt_pct(tot['recall'])}, "
                       f"медиана {fmt_s(bt.get('latency_median'))} -> {fmt_s(tot['latency_median'])}")
        else:
            why = ("vision " + str(meta.get("vision")) + ", а в baseline " + str(base.get("vision"))
                   if meta.get("vision") != base.get("vision") else "прогон не на всех эталонах")
            out.append(f"  итог не сравнивается ({why}) - только эталоны:")
        for r in results:
            b = bc.get(r["name"])
            if not b:
                continue
            now = case_brief(r)
            if now["status"] != b["status"]:
                out.append(f"  {r['name']}: {b['status']} -> {now['status']}")
    return "\n".join(out)


def case_brief(r):
    st = []
    for e in r["events"]:
        if e["expect"] == "alert":
            st.append("найден" if e.get("latency") is not None else "пропущен")
    st += [a["verdict"] for a in r["alerts"] if a["verdict"] != "верный"]
    if r["hang"]:
        st.append("зависание")
    return {"status": ", ".join(st) or "тихо", "latency": [e.get("latency") for e in r["events"] if e["expect"] == "alert"]}


def main():
    a = sys.argv[1:]
    if not a:
        sys.exit(__doc__)
    run = a[0]
    base_path = a[a.index("--baseline") + 1] if "--baseline" in a else None
    meta = dict(line.rstrip("\n").split("=", 1) for line in open(os.path.join(run, "meta.txt"), encoding="utf-8") if "=" in line)
    lab = labels(meta["script"])
    global SCRIPT_ERR
    m = re.search(r"^DECODER_ERROR_RE='(.*)'$", open(meta["script"], encoding="utf-8").read(), re.M)
    if m:
        SCRIPT_ERR = re.compile(m.group(1))
    results = []
    for name in meta["cases"].split():
        d = os.path.join(run, name)
        cj = os.path.join(meta["corpus"], name + ".json")
        if not os.path.exists(os.path.join(d, "t0")) or not os.path.exists(cj):
            continue
        results.append(score_case(d, json.load(open(cj, encoding="utf-8")), lab))
    tot = totals(results)
    base = json.load(open(base_path, encoding="utf-8")) if base_path and os.path.exists(base_path) else None
    text = report(meta, results, tot, base)
    print(text)
    open(os.path.join(run, "report.txt"), "w", encoding="utf-8").write(text + "\n")
    with open(os.path.join(run, "results.json"), "w", encoding="utf-8") as f:
        json.dump({"meta": meta, "totals": tot, "cases": results}, f, ensure_ascii=False, indent=1)
    if "--save-baseline" in a and base_path:
        import time
        bl = {"date": time.strftime("%Y-%m-%d"), "version": meta.get("version"), "git": meta.get("git"),
              "vision": meta.get("vision"), "totals": tot, "cases": {r["name"]: case_brief(r) for r in results}}
        with open(base_path, "w", encoding="utf-8") as f:
            json.dump(bl, f, ensure_ascii=False, indent=1)
            f.write("\n")
        print(f"\nbaseline записан: {base_path}")


if __name__ == "__main__":
    main()
