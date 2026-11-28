"""Render the project's Markdown docs into standalone artifact pages.

Usage: python3 -I md2page.py <src.md> <out.html> <title> <kicker> [links.json]
links.json maps "README.md" etc. to artifact URLs for cross-links.
"""
import html
import json
import re
import sys

src, out, title, kicker = sys.argv[1:5]
links = json.load(open(sys.argv[5])) if len(sys.argv) > 5 else {}

STYLE = r"""
<style>
/* Layout: one reading column, a thin "on-air" header strip with project facts, sections separated by space and hairlines. */
:root{
  --bg:#f6f7f9; --surface:#ffffff; --fg:#1b1f27; --muted:#5d6676; --line:#dde1e8;
  --accent:#0f7b6c; --accent-soft:#e3f2ef; --code-bg:#eef1f5; --tally:#c8372d;
  --f-display:"Unbounded","IBM Plex Sans",system-ui,sans-serif;
  --f-body:"IBM Plex Sans",system-ui,-apple-system,"Segoe UI",sans-serif;
  --f-mono:"JetBrains Mono",ui-monospace,"SFMono-Regular",Menlo,monospace;
}
@media (prefers-color-scheme: dark){:root:not([data-theme="light"]){
  --bg:#12151b; --surface:#1a1e26; --fg:#e4e7ed; --muted:#98a1b1; --line:#2b313c;
  --accent:#4cc2ad; --accent-soft:#183a35; --code-bg:#20252f; --tally:#ff6a5e; color-scheme:dark}}
:root[data-theme="dark"]{
  --bg:#12151b; --surface:#1a1e26; --fg:#e4e7ed; --muted:#98a1b1; --line:#2b313c;
  --accent:#4cc2ad; --accent-soft:#183a35; --code-bg:#20252f; --tally:#ff6a5e; color-scheme:dark}
body{background:var(--bg);color:var(--fg);font:16px/1.6 var(--f-body);
  padding-left:max(16px,env(safe-area-inset-left,0px));padding-right:max(16px,env(safe-area-inset-right,0px));padding-block:0 64px}
.wrap{max-width:46rem;margin:0 auto}
.strip{display:flex;flex-wrap:wrap;gap:8px 18px;align-items:center;padding-block:14px;border-bottom:1px solid var(--line);
  font:500 12px/1.4 var(--f-mono);color:var(--muted);letter-spacing:.02em}
.strip .tally{display:inline-flex;align-items:center;gap:6px;color:var(--fg)}
.strip .tally::before{content:"";width:8px;height:8px;border-radius:50%;background:var(--tally)}
.strip nav{margin-left:auto;display:flex;gap:14px;flex-wrap:wrap}
.strip a{color:var(--muted);text-decoration:none}
.strip a:hover,.strip a:focus-visible{color:var(--accent)}
.strip a[aria-current]{color:var(--fg)}
h1{font:600 clamp(26px,5vw,34px)/1.2 var(--f-display);letter-spacing:-.01em;margin:36px 0 6px;text-wrap:balance}
.meta{font:13px/1.4 var(--f-mono);color:var(--muted);margin:0 0 28px}
h2{font:600 20px/1.3 var(--f-body);margin:44px 0 12px;padding-top:20px;border-top:1px solid var(--line);text-wrap:balance}
h3{font:600 16px/1.4 var(--f-body);margin:24px 0 8px;color:var(--accent);text-transform:uppercase;letter-spacing:.06em;font-size:13px}
p,ul,ol{margin:0 0 14px}
ul,ol{padding-left:1.3em}
li{margin:4px 0}
li::marker{color:var(--muted)}
a{color:var(--accent)}
a:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:2px}
strong{font-weight:600}
em{color:var(--muted)}
code{font:0.88em var(--f-mono);background:var(--code-bg);padding:1px 5px;border-radius:4px;overflow-wrap:anywhere}
pre{background:var(--code-bg);border:1px solid var(--line);border-radius:8px;padding:14px 16px;overflow-x:auto;margin:0 0 16px}
pre code{background:none;padding:0;font-size:13.5px;line-height:1.55;overflow-wrap:normal;white-space:pre}
p.alert{background:var(--surface);border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:6px;padding:12px 14px}
p.alert strong:first-child{display:block;font-size:17px;margin-bottom:2px}
p.todo{background:var(--accent-soft);border-radius:6px;padding:10px 14px}
.table{overflow-x:auto;margin:0 0 16px}
table{border-collapse:collapse;width:100%;font-size:15px}
th,td{text-align:left;vertical-align:top;padding:8px 12px;border-bottom:1px solid var(--line)}
th{font:600 12px/1.4 var(--f-body);text-transform:uppercase;letter-spacing:.06em;color:var(--muted)}
td:first-child{white-space:nowrap}
.version{display:inline-block;font:500 12px var(--f-mono);color:var(--muted);border:1px solid var(--line);border-radius:999px;padding:2px 10px}
@media (prefers-reduced-motion: reduce){*{transition:none!important}}
</style>
"""

FONTS = ('<link rel="preconnect" href="https://fonts.googleapis.com">'
         '<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>'
         '<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans:ital,wght@0,400;0,500;0,600;1,400'
         '&family=JetBrains+Mono:wght@400;500&family=Unbounded:wght@600&display=swap">')


def inline(text):
    parts = re.split(r"(`[^`]+`)", text)
    res = []
    for part in parts:
        if part.startswith("`") and part.endswith("`") and len(part) > 1:
            res.append("<code>" + html.escape(part[1:-1]) + "</code>")
            continue
        s = html.escape(part, quote=False)

        def link(m):
            label, href = m.group(1), m.group(2)
            href = links.get(href, href if href.startswith("http") else None)
            return f'<a href="{html.escape(href)}">{label}</a>' if href else f"<strong>{label}</strong>"
        s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", link, s)
        s = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", s)
        s = re.sub(r"(?<![\w*])_(.+?)_(?!\w)", r"<em>\1</em>", s)
        res.append(s)
    return "".join(res)


lines = open(src, encoding="utf-8").read().splitlines()
body, para, items, list_tag = [], [], [], None
version = ""
h1 = title
i = 0


def flush():
    global para, items, list_tag
    if para:
        text = " ".join(para)
        cls = ""
        if text.startswith("**") and " - " in text:
            cls = ' class="alert"'
        elif text.startswith("_") and text.endswith("_"):
            cls = ' class="todo"'
        body.append(f"<p{cls}>{inline(text)}</p>")
        para = []
    if items:
        body.append(f"<{list_tag}>" + "".join(f"<li>{inline(t)}</li>" for t in items) + f"</{list_tag}>")
        items, list_tag = [], None


while i < len(lines):
    ln = lines[i]
    s = ln.strip()
    if s.startswith("```"):
        flush()
        indent = len(ln) - len(ln.lstrip())
        i += 1
        code = []
        while i < len(lines) and not lines[i].strip().startswith("```"):
            code.append(lines[i][indent:] if lines[i][:indent].strip() == "" else lines[i])
            i += 1
        body.append("<pre><code>" + html.escape("\n".join(code)) + "</code></pre>")
        i += 1
        continue
    if s.startswith("|"):
        flush()
        rows = []
        while i < len(lines) and lines[i].strip().startswith("|"):
            cells = [c.strip() for c in lines[i].strip().strip("|").split("|")]
            if not all(re.fullmatch(r":?-{3,}:?", c) for c in cells):
                rows.append(cells)
            i += 1
        head, rest = rows[0], rows[1:]
        t = '<div class="table"><table><thead><tr>' + "".join(f"<th>{inline(c)}</th>" for c in head) + "</tr></thead><tbody>"
        t += "".join("<tr>" + "".join(f"<td>{inline(c)}</td>" for c in r) + "</tr>" for r in rest)
        body.append(t + "</tbody></table></div>")
        continue
    if not s:
        flush()
    elif s.startswith("Версия: "):
        flush()
        version = s.split(" ")[1]
    elif s.startswith("# "):
        flush()
        h1 = s[2:]
    elif s.startswith("## "):
        flush()
        body.append(f"<h2>{inline(s[3:])}</h2>")
    elif s.startswith("### "):
        flush()
        body.append(f"<h3>{inline(s[4:])}</h3>")
    elif re.match(r"^(- |\d+\. )", s) and len(ln) - len(ln.lstrip()) == 0:
        if para:
            flush()
        tag = "ol" if s[0].isdigit() else "ul"
        if list_tag and list_tag != tag:
            flush()
        list_tag = tag
        items.append(re.sub(r"^(- |\d+\. )", "", s))
    elif items and ln.startswith("  "):
        items[-1] += " " + s
    else:
        if items:
            flush()
        para.append(s)
    i += 1
flush()

nav_items = [("README.md", "README"), ("CHANGELOG.md", "CHANGELOG"), ("ALERTS.md", "Алерты")]
me = src.rsplit("/", 1)[-1]
nav = "".join(
    (f'<a href="{html.escape(links[f])}"{" aria-current=\"page\"" if f == me else ""}>{label}</a>'
     if f in links else "")
    for f, label in nav_items)

page = f"""<title>{html.escape(title)}</title>
<meta name="claude:viewport-fit-sides" content="cover">
{FONTS}
{STYLE}
<div class="wrap">
  <header class="strip"><span class="tally">twitch-glitch-detector</span><span>{html.escape(kicker)}</span><nav>{nav}</nav></header>
  <h1>{inline(h1)}</h1>
  <p class="meta">{('<span class="version">v' + html.escape(version) + '</span>') if version else ''}</p>
  {''.join(body)}
</div>
"""
open(out, "w", encoding="utf-8").write(page)
print(out, len(page))
