#!/usr/bin/env python3
"""Страница проверки разметки: один HTML-файл с кадрами, открывается в браузере, без сервера.

  python3 -I tools/yolo/review.py labels.csv review.html [--count 240] [--seed 1]

Выборка расслоена по ответу и типу экрана (label + kind), чтобы редкие сочетания тоже попали:
«игра / меню внутри матча» и «не игра / меню внутри матча» ведут себя по-разному. Кадры вшиты в
страницу. На странице нажатие на кадр помечает «ИИ ошибся»; кнопка внизу скачивает
corrections.csv (path,channel,time,ai_label,fixed_label) - его читает train.py.
Решения хранятся в браузере (localStorage, отдельно для каждой страницы), страницу можно
закрывать и возвращаться.
"""
import argparse, base64, csv, html, json, os, random


def pick(rows, count, seed):
    """Выборка поровну из каждого сочетания «ответ + тип экрана», в случайном порядке."""
    rnd = random.Random(seed)
    by_kind = {}
    for r in rows:
        by_kind.setdefault((r["label"], r["kind"]), []).append(r)
    kinds = sorted(by_kind)
    picked, i = [], 0
    for k in kinds:
        rnd.shuffle(by_kind[k])
    # по кругу из каждого типа, пока не наберётся нужное число
    while len(picked) < min(count, len(rows)):
        k = kinds[i % len(kinds)]
        i += 1
        if by_kind[k]:
            picked.append(by_kind[k].pop())
    rnd.shuffle(picked)
    return picked


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("labels")
    ap.add_argument("out")
    ap.add_argument("--count", type=int, default=240)
    ap.add_argument("--seed", type=int, default=1)
    a = ap.parse_args()
    rows = list(csv.DictReader(open(a.labels, newline="")))
    picked = pick(rows, a.count, a.seed)
    cards = []
    for n, r in enumerate(picked):
        b64 = base64.b64encode(open(r["path"], "rb").read()).decode()
        cards.append({"id": n, "ch": r["channel"], "t": r["time"], "p": r["path"], "l": r["label"], "k": r["kind"], "img": b64})
    data = json.dumps(cards, ensure_ascii=False)
    page = TEMPLATE.replace("__DATA__", data).replace("__TITLE__", html.escape("Проверка разметки кадров"))
    with open(a.out, "w", encoding="utf-8") as f:
        f.write(page)
    print(f"страница: {len(cards)} кадров, {os.path.getsize(a.out) / 1048576:.1f} МБ -> {a.out}")


TEMPLATE = r"""<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>__TITLE__</title>
<style>
:root{--bg:#f6f7f9;--fg:#1b1f27;--muted:#5d6676;--line:#dde1e8;--ok:#0f7b6c;--bad:#c8372d;--card:#fff}
@media (prefers-color-scheme:dark){:root{--bg:#12151b;--fg:#e4e7ed;--muted:#98a1b1;--line:#2b313c;--ok:#4cc2ad;--bad:#ff6a5e;--card:#1a1e26}}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 system-ui,sans-serif}
header{position:sticky;top:0;z-index:2;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 16px;display:flex;gap:12px;flex-wrap:wrap;align-items:center}
header b{font-size:16px} button{font:inherit;padding:6px 12px;border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg);cursor:pointer}
button.main{background:var(--ok);color:#fff;border-color:var(--ok)}
main{padding:16px;display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:12px}
.card{background:var(--card);border:2px solid var(--line);border-radius:8px;overflow:hidden;cursor:pointer}
.card.err{border-color:var(--bad)} .card img{display:block;width:100%}
.meta{display:flex;justify-content:space-between;gap:8px;padding:6px 10px;font-size:13px;color:var(--muted)}
.tag{font-weight:600}.tag.GAME{color:var(--ok)}.tag.NO_GAME{color:var(--bad)}
.hint{padding:0 10px 8px;font-size:12px;color:var(--bad);min-height:16px}
</style></head><body>
<header><b>Проверка разметки</b><span id="stat"></span>
<span style="color:var(--muted)">Нажми на кадр, если ИИ ошибся (игра / не игра). Остальные считаются верными.</span>
<span style="margin-left:auto;display:flex;gap:8px"><button id="only">Только ошибки</button><button class="main" id="dl">Скачать corrections.csv</button></span></header>
<main id="grid"></main>
<script>
// у всех файлов file:// один localStorage - ключ свой у каждой страницы
const D=__DATA__,K="err:"+D.length+":"+(D[0]?D[0].p:"");let err={};try{err=JSON.parse(localStorage.getItem(K)||"{}")}catch(e){}
const save=()=>{try{localStorage.setItem(K,JSON.stringify(err))}catch(e){}};
const grid=document.getElementById("grid"),stat=document.getElementById("stat");let only=false;
function stats(){const n=Object.keys(err).length;stat.textContent=n+" ошибок из "+D.length+" ("+(100*n/D.length).toFixed(1)+"%)"}
function draw(){grid.innerHTML="";for(const c of D){if(only&&!err[c.id])continue;
 const e=document.createElement("div");e.className="card"+(err[c.id]?" err":"");
 const fix=c.l==="GAME"?"NO_GAME":"GAME";
 e.innerHTML='<img src="data:image/jpeg;base64,'+c.img+'"><div class="meta"><span class="tag '+c.l+'">ИИ: '+c.l+' / '+c.k+'</span><span>'+c.ch+'</span></div><div class="hint">'+(err[c.id]?"ошибка: на самом деле "+fix:"")+'</div>';
 e.onclick=()=>{if(err[c.id])delete err[c.id];else err[c.id]=1;save();stats();e.classList.toggle("err");e.querySelector(".hint").textContent=err[c.id]?"ошибка: на самом деле "+fix:""};
 grid.appendChild(e)}}
document.getElementById("only").onclick=()=>{only=!only;draw()};
document.getElementById("dl").onclick=()=>{let s="path,channel,time,ai_label,fixed_label\n";
 for(const c of D)if(err[c.id])s+=[c.p,c.ch,c.t,c.l,c.l==="GAME"?"NO_GAME":"GAME"].join(",")+"\n";
 const a=document.createElement("a");a.href=URL.createObjectURL(new Blob([s],{type:"text/csv"}));a.download="corrections.csv";a.click()};
stats();draw();
</script></body></html>
"""

if __name__ == "__main__":
    main()
