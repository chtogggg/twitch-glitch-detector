#!/usr/bin/env python3
"""Страница проверки разметки для публикации артефактом на claude.ai: открывается по ссылке.

  python3 -I tools/yolo/review_artifact.py labels.csv review_page.html [--count 280] [--seed 1] [--collection marks]
      [--only frames.csv] [--width 480]

Та же выборка, что у review.py (поровну из каждого сочетания «ответ + тип экрана»), но кадры
уменьшены до 480 px (--width; меньше - если страница не влезает в 16 МБ) и разбиты на две части
по ответу модели «игра / не игра»; тип экрана не показывается, вопрос один - идёт игра или нет. Отметки «модель ошиблась» страница хранит в базе
артефакта (capabilities: {"db": {}}), коллекция из --collection, документ на кадр:
path, channel, time, ai_label, ai_kind, fixed_label. Их читает Claude (ArtifactData) и
собирает из них corrections.csv для train.py. --only берёт не выборку, а кадры из CSV с колонкой
path (например, где обученная модель спорит с разметкой). Рядом со страницей пишется <имя>.sample.csv -
список проверяемых кадров (для package.py --keep). Нужен ffmpeg.
"""
import argparse, base64, csv, html, json, os, re, subprocess, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from review import pick  # noqa: E402 - выборка общая с review.py


def thumb(path, width=480):
    out = subprocess.run(["ffmpeg", "-loglevel", "error", "-i", path, "-vf", f"scale={width}:-2", "-q:v", "5",
                          "-f", "image2pipe", "-vcodec", "mjpeg", "-"], capture_output=True, check=True).stdout
    return base64.b64encode(out).decode()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("labels")
    ap.add_argument("out")
    ap.add_argument("--count", type=int, default=280)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--only", help="CSV с колонкой path: показать эти кадры вместо выборки")
    ap.add_argument("--width", type=int, default=480, help="ширина картинок, px")
    ap.add_argument("--collection", default="marks", help="коллекция базы для отметок (новый круг проверки - новое имя)")
    a = ap.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_.~:@+-]{1,200}", a.collection):
        sys.exit("--collection: только буквы, цифры и _ - . ~ : @ +")
    rows = list(csv.DictReader(open(a.labels, newline="")))
    if a.only:
        only = {r["path"] for r in csv.DictReader(open(a.only, newline=""))}
        picked = [r for r in rows if r["path"] in only]
    else:
        picked = pick(rows, a.count, a.seed)
    with open(os.path.splitext(a.out)[0] + ".sample.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader()
        w.writerows(picked)
    cards = []
    for r in picked:
        # id документа в базе: только буквы, цифры и _ - . ~ : @ +
        cid = re.sub(r"[^A-Za-z0-9_.~:@+-]", "_", f"{r['channel']}-{r['time']}")
        cards.append({"id": cid, "ch": r["channel"], "t": r["time"], "p": r["path"], "g": r["game"],
                      "l": r["label"], "k": r["kind"], "img": thumb(r["path"], a.width)})
    page = TEMPLATE.replace("__DATA__", json.dumps(cards, ensure_ascii=False)) \
                   .replace("__TITLE__", html.escape("Проверка разметки кадров")).replace("__COLL__", a.collection)
    with open(a.out, "w", encoding="utf-8") as f:
        f.write(page)
    print(f"страница: {len(cards)} кадров, {os.path.getsize(a.out) / 1048576:.1f} МБ -> {a.out}")


TEMPLATE = r"""<title>__TITLE__</title>
<meta name="claude:viewport-fit-sides" content="cover">
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans:wght@400;500;600&family=IBM+Plex+Mono:wght@400;500&display=swap">
<style>
/* Две ленты по ответу модели «игра / не игра»: ищешь кадры с обратным ответом */
:root{
  --bg:#f3f5f7;--panel:#ffffff;--fg:#17202a;--muted:#5a6573;--line:#d8dee5;
  --game:#0b7a63;--nogame:#8a4b12;--bad:#c62f2f;--bad-bg:#fdeceb;--focus:#2f6fd0;
  --sans:"IBM Plex Sans",system-ui,-apple-system,"Segoe UI",sans-serif;
  --mono:"IBM Plex Mono",ui-monospace,"SFMono-Regular",Menlo,monospace;
}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){
  --bg:#11161c;--panel:#192029;--fg:#e3e8ee;--muted:#93a0b0;--line:#2a333e;
  --game:#46c3a6;--nogame:#e0a368;--bad:#ff6b63;--bad-bg:#3a1f22;--focus:#7aa7ff;color-scheme:dark}}
:root[data-theme="dark"]{
  --bg:#11161c;--panel:#192029;--fg:#e3e8ee;--muted:#93a0b0;--line:#2a333e;
  --game:#46c3a6;--nogame:#e0a368;--bad:#ff6b63;--bad-bg:#3a1f22;--focus:#7aa7ff;color-scheme:dark}
body{background:var(--bg);color:var(--fg);font:15px/1.5 var(--sans)}
body::before{content:"";position:fixed;inset:0 0 auto;height:env(safe-area-inset-top,0px);z-index:10;background:var(--panel)}
.wrap{padding-left:max(16px,env(safe-area-inset-left,0px));padding-right:max(16px,env(safe-area-inset-right,0px))}
header{position:sticky;top:env(safe-area-inset-top,0px);z-index:5;background:var(--panel);border-bottom:1px solid var(--line)}
header .wrap{padding-block:12px;display:flex;flex-wrap:wrap;gap:8px 16px;align-items:center}
h1{font-size:17px;font-weight:600;margin:0;text-wrap:balance}
.count{font-family:var(--mono);font-variant-numeric:tabular-nums;font-size:14px}
.count b{color:var(--bad)}
.save{font-size:13px;color:var(--muted)}
.save.warn{color:var(--bad)}
.spacer{flex:1}
button{font:inherit;font-size:14px;padding:6px 12px;border:1px solid var(--line);border-radius:6px;background:var(--panel);color:var(--fg);cursor:pointer}
button[aria-pressed="true"]{border-color:var(--bad);color:var(--bad)}
button:focus-visible,.card:focus-visible{outline:2px solid var(--focus);outline-offset:2px}
.intro{padding-block:16px 4px;max-width:70ch;color:var(--muted);display:grid;gap:6px}
.intro p{margin:0}
.intro b{color:var(--fg)}
.rules{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:8px 24px}
.rules h3{font-size:14px;margin:4px 0 2px;letter-spacing:.03em;text-transform:uppercase}
.rules h3.GAME{color:var(--game)}.rules h3.NO_GAME{color:var(--nogame)}
.rules ul{margin:0;padding-left:18px;display:grid;gap:2px}
section{padding-block:18px 6px}
.ghead{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 12px;margin-bottom:10px}
h2{font-size:17px;font-weight:600;margin:0}
h2.GAME{color:var(--game)}h2.NO_GAME{color:var(--nogame)}
.gnote{font-size:14px;flex-basis:100%;max-width:75ch}
.gcount{font-family:var(--mono);font-size:12px;color:var(--muted);font-variant-numeric:tabular-nums}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:10px}
.card{background:var(--panel);border:2px solid var(--line);border-radius:6px;overflow:hidden;cursor:pointer;position:relative;min-width:0}
.card img{display:block;width:100%;height:auto;aspect-ratio:16/9;object-fit:cover;max-width:100%}
.card .meta{display:flex;justify-content:space-between;gap:8px;padding:5px 9px;font-size:12px;color:var(--muted);font-family:var(--mono)}
.card .meta span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.card.err{border-color:var(--bad);background:var(--bad-bg)}
.card .flag{display:none;position:absolute;top:8px;left:8px;background:var(--bad);color:#fff;font-size:12px;font-weight:600;padding:2px 8px;border-radius:4px}
.card.err .flag{display:block}
.card.err img{opacity:.85}
.empty{color:var(--muted);font-size:14px;padding-block:8px}
footer{padding-block:24px 32px;color:var(--muted);font-size:13px}
@media (prefers-reduced-motion:no-preference){.card{transition:border-color .12s}}
</style>

<header><div class="wrap">
  <h1>Проверка разметки кадров</h1>
  <span class="count" id="count"></span>
  <span class="save" id="save">Подключаю сохранение…</span>
  <span class="spacer"></span>
  <button id="only" type="button" aria-pressed="false">Только отмеченные</button>
</div></header>

<main class="wrap">
  <div class="intro">
    <p><b>Один вопрос к каждому кадру: идёт игра или нет?</b> Кадры разбиты на две части по ответу модели. В части «модель: игра» отметь кадры, где игры нет. В части «модель: не игра» отметь кадры, где на самом деле игра. Тип экрана не важен. Нажми ещё раз, чтобы снять отметку.</p>
    <div class="rules">
      <div><h3 class="GAME">Игра</h3><ul>
        <li>Большая часть экрана — картинка из игры во время матча: геймплей, вид наблюдателя.</li>
        <li>Маленькая вебка стримера или игроков поверх игры ответ не меняет.</li>
        <li>Экраны идущего матча из самой игры: пауза (в том числе Timeout), скорборд по Tab, меню покупки в CS2.</li>
      </ul></div>
      <div><h3 class="NO_GAME">Не игра</h3><ul>
        <li>Студия, ведущие, интервью. Камера на игроков за компьютерами, даже если на их мониторах игра.</li>
        <li>Графика трансляции: перерыв и отсчёт, счёт серии, итоги карты и таблицы статистики, анонсы, викторины («Куда упадёт смок?»), плашка DRAFT STAGE с вебкой, заставка REPLAY.</li>
        <li>Повторы (replay), хайлайты, пролёты камеры по карте. Перерыв, где игра или вид из глаз идёт в окне рядом с отсчётом «Продолжим через», рекламой и камерой студии.</li>
        <li>Реклама. Меню клиента вне матча: главное меню, инвентарь, магазин, итоги после матча. Драфт героев в Dota 2 - и в клиенте, и на графике трансляции.</li>
      </ul></div>
    </div>
    <p>Если не согласен с каким-то правилом, отмечай, как считаешь правильным, и напиши мне в чат.</p>
  </div>
  <div id="groups"></div>
  <footer>Отметки сохраняются сами. Когда закончишь, напиши в чат «готово».</footer>
</main>

<script>
const D=__DATA__,COLL="__COLL__";
// похожие кадры рядом; тип экрана на странице не показываем, вопрос только «игра или нет»
const KORDER=["GAMEPLAY","INGAME_MENU","STUDIO","BREAK","OTHER","AD","CLIP","DESKTOP"];
const kord=k=>{const i=KORDER.indexOf(k);return i<0?99:i};
D.sort((a,b)=>kord(a.k)-kord(b.k));
const GROUPS=[
  ["GAME","Модель: игра","Отметь кадры, где игры нет."],
  ["NO_GAME","Модель: не игра","Отметь кадры, где на самом деле идёт игра."],
];
let marks={},only=false,db=null,col=null,canWrite=true;
const LS="review-marks-"+COLL;
try{marks=JSON.parse(localStorage.getItem(LS)||"{}")}catch(e){}
const $=id=>document.getElementById(id);
const fixOf=c=>c.l==="GAME"?"NO_GAME":"GAME";
function setSave(t,warn){const s=$("save");s.textContent=t;s.classList.toggle("warn",!!warn)}
function counts(){const n=D.filter(c=>marks[c.id]).length;$("count").innerHTML="Отмечено ошибок: <b>"+n+"</b> из "+D.length;
  for(const g of GROUPS){const el=document.querySelector('[data-g="'+g[0]+'"] .gcount');if(!el)continue;
    const cs=D.filter(c=>c.l===g[0]);el.textContent=cs.filter(c=>marks[c.id]).length+" отмечено из "+cs.length}}
function cardEl(c){const e=document.createElement("div");e.className="card"+(marks[c.id]?" err":"");e.tabIndex=0;e.setAttribute("role","button");
  e.dataset.id=c.id;e.setAttribute("aria-pressed",marks[c.id]?"true":"false");
  const img=document.createElement("img");img.src="data:image/jpeg;base64,"+c.img;img.alt=c.ch+" "+c.t;img.loading="lazy";img.width=480;img.height=270;
  const flag=document.createElement("div");flag.className="flag";flag.textContent="ошибка: на самом деле "+(fixOf(c)==="GAME"?"игра":"не игра");
  const meta=document.createElement("div");meta.className="meta";
  const a=document.createElement("span");a.textContent=c.ch;const b=document.createElement("span");b.textContent=c.g+" · "+c.t.slice(6,8)+"."+c.t.slice(4,6)+" "+c.t.slice(9,11)+":"+c.t.slice(11,13);
  meta.append(a,b);e.append(img,flag,meta);
  const act=()=>toggle(c,e);e.onclick=act;e.onkeydown=ev=>{if(ev.key==="Enter"||ev.key===" "){ev.preventDefault();act()}};
  return e}
function draw(){const root=$("groups");root.textContent="";
  for(const g of GROUPS){const cs=D.filter(c=>c.l===g[0]&&(!only||marks[c.id]));if(!cs.length)continue;
    const s=document.createElement("section");s.dataset.g=g[0];
    const h=document.createElement("div");h.className="ghead";
    const t=document.createElement("h2");t.className=g[0];t.textContent=g[1];
    const n=document.createElement("span");n.className="gcount";
    const p=document.createElement("div");p.className="gnote";p.textContent=g[2];
    h.append(t,n,p);
    const grid=document.createElement("div");grid.className="grid";for(const c of cs)grid.append(cardEl(c));
    s.append(h,grid);root.append(s)}
  if(only&&!D.some(c=>marks[c.id])){const p=document.createElement("p");p.className="empty";p.textContent="Отмеченных кадров пока нет.";root.append(p)}
  counts()}
let pending=0;
async function toggle(c,e){if(db&&!canWrite)return;
  const on=!marks[c.id];if(on)marks[c.id]=true;else delete marks[c.id];
  e.classList.toggle("err",on);e.setAttribute("aria-pressed",on?"true":"false");counts();
  try{localStorage.setItem(LS,JSON.stringify(marks))}catch(err){}
  if(!col)return;
  pending++;setSave("Сохраняю…");
  try{const ref=col.doc(c.id);
    if(on)await ref.set({path:c.p,channel:c.ch,time:c.t,game:c.g,ai_label:c.l,ai_kind:c.k,fixed_label:fixOf(c)});
    else await ref.delete();
    pending--;if(!pending)setSave("Сохранено")}
  catch(err){pending--;
    if(err&&err.code==="invalid_argument"){canWrite=false;setSave("Нет прав на запись: отметки не сохраняются",true)}
    else setSave("Не сохранилось, нажми на кадр ещё раз",true)}}
$("only").onclick=()=>{only=!only;$("only").setAttribute("aria-pressed",only?"true":"false");draw()};
draw();
(async()=>{
  try{db=window.claude?await window.claude.use("db"):null}catch(e){db=null}
  if(!db){setSave("Сохранение недоступно: отметки остаются только в этом браузере",true);return}
  col=db.collection(COLL);
  const timer=setTimeout(()=>setSave("Не удаётся связаться с сохранением, отметки пока только в браузере",true),10000);
  col.onSnapshot(snap=>{if(!snap.metadata.fromCache){clearTimeout(timer);if(!pending)setSave("Сохранено")}
      const m={};for(const d of snap.docs)m[d.id]=true;
      if(snap.metadata.hasPendingWrites)return;
      marks=m;try{localStorage.setItem(LS,JSON.stringify(marks))}catch(e){}
      for(const e of document.querySelectorAll(".card")){const on=!!marks[e.dataset.id];e.classList.toggle("err",on);e.setAttribute("aria-pressed",on?"true":"false")}
      if(only)draw();else counts()},
    err=>{clearTimeout(timer);setSave("Сохранение отключилось, отметки только в браузере",true);col=null});
})();
</script>
"""

if __name__ == "__main__":
    main()
