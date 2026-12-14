#!/usr/bin/env python3
"""Render a Markdown report as one self-contained HTML page in the diffwright look.

Dark is the default; the toggle switches to light and the choice is remembered per
browser. Styling follows the diffwright palette (site/style.css): warm paper in light,
near-black #161513 in dark, teal accent.

Usage:
  scripts/report-page.py <file.md> [--out DIR] [--title TITLE] [--source LABEL]
  scripts/report-page.py <file.md> --serve [--port N] [--bind ADDR]

--serve renders into a temp dir and blocks on python3 -m http.server, printing the URL.
"""
import argparse
import datetime
import html
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

try:
    import markdown
except ImportError:  # pragma: no cover - environment guard
    sys.exit("report-page.py needs the python3-markdown package (apt: python3-markdown)")

CSS = """
:root {
  color-scheme: dark;
  --bg: #161513; --surface: #201f1c; --surface-2: #2a2925;
  --text: #ece9e2; --muted: #a9a59c; --border: #3d3b36;
  --accent: #4fd1c0; --accent-ink: #0d1a18;
  --code-bg: #26251f; --table-head: #2a2925;
  --shadow: 0 6px 24px rgba(0,0,0,.55);
}
:root[data-theme="light"] {
  color-scheme: light;
  --bg: #f7f5f0; --surface: #ffffff; --surface-2: #f0ede6;
  --text: #1f1d1a; --muted: #5d5a54; --border: #d9d4c9;
  --accent: #0f766e; --accent-ink: #ffffff;
  --code-bg: #f0ede6; --table-head: #f0ede6;
  --shadow: 0 6px 24px rgba(0,0,0,.14);
}
* { box-sizing: border-box; }
html { background: var(--bg); font-size: var(--font-size, 17px); }
body {
  margin: 0; background: var(--bg); color: var(--text);
  font: 1rem/1.62 ui-sans-serif, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  -webkit-font-smoothing: antialiased; padding-bottom: 1rem;
}
.bar {
  position: sticky; top: 0; z-index: 5; display: flex; gap: .8rem; align-items: center;
  justify-content: space-between; padding: .55rem clamp(1rem, 4vw, 2rem);
  background: color-mix(in srgb, var(--bg) 82%, transparent);
  backdrop-filter: blur(8px); border-bottom: 1px solid var(--border);
  font-size: .82rem; color: var(--muted);
}
.bar .where { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 1; }
.bar button {
  font: inherit; color: var(--text); background: var(--surface); border: 1px solid var(--border);
  border-radius: 999px; padding: .25rem .8rem; cursor: pointer; white-space: nowrap;
}
.bar button:hover { border-color: var(--accent); }
.bar button:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
main { width: var(--page-w, 90vw); max-width: none; margin: 0 auto; padding: 2rem clamp(1rem, 2vw, 2rem) 5rem; }
main > :not(.table-wrap):not(pre):not(hr) { max-width: 47rem; margin-left: auto; margin-right: auto; }
h1 { font-size: 1.85rem; line-height: 1.22; letter-spacing: -.015em; margin: .4rem 0 .9rem; }
h2 {
  font-size: 1.32rem; line-height: 1.3; margin: 2.8rem 0 .8rem; padding-top: 1.2rem;
  border-top: 1px solid var(--border);
}
h3 { font-size: 1.07rem; margin: 1.8rem 0 .5rem; }
p { margin: .8rem 0; }
ul, ol { padding-left: 1.35rem; margin: .7rem 0; }
li { margin: .28rem 0; }
li > p { margin: .3rem 0; }
strong { font-weight: 660; }
a { color: var(--accent); text-decoration: none; border-bottom: 1px solid color-mix(in srgb, var(--accent) 35%, transparent); }
a:hover { border-bottom-color: var(--accent); }
table { border-collapse: separate; border-spacing: 0; width: 100%; font-size: .94rem; }
body[data-wrap="off"] table { width: max-content; min-width: 100%; }
.table-wrap {
  position: relative; margin: 1.1rem 0 1.5rem; max-height: var(--table-h, 78vh); overflow: auto;
  border: 1px solid var(--border); border-radius: 8px; overscroll-behavior-x: contain;
}
.table-wrap:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
th, td { text-align: left; vertical-align: top; padding: .5rem .6rem; border-bottom: 1px solid var(--border); overflow-wrap: break-word; }
th {
  background: var(--table-head); font-weight: 640; white-space: normal;
  position: sticky; top: 0; z-index: 2; box-shadow: 0 1px 0 var(--border);
}
body[data-wrap="off"] th, body[data-wrap="off"] td { white-space: nowrap; }
tr:last-child td { border-bottom: 0; }
#hscroll {
  position: fixed; left: 0; right: 0; bottom: 0; height: 14px; z-index: 20; display: none;
  background: var(--bg); border-top: 1px solid var(--border); touch-action: none;
  box-shadow: 0 -8px 20px color-mix(in srgb, var(--bg) 65%, transparent);
}
#hscroll.on { display: block; }
#hscroll .thumb {
  position: absolute; top: 2px; height: 10px; border-radius: 999px; cursor: grab;
  background: color-mix(in srgb, var(--muted) 72%, transparent);
}
#hscroll .thumb:active { cursor: grabbing; background: var(--accent); }
#settings[aria-expanded="true"] { border-color: var(--accent); }
#panel {
  position: fixed; top: 3.2rem; right: clamp(1rem, 2vw, 2rem); z-index: 30;
  width: min(21rem, calc(100vw - 2rem)); padding: .9rem 1rem 1rem;
  background: var(--surface); color: var(--text); border: 1px solid var(--border);
  border-radius: 10px; box-shadow: var(--shadow); font-size: .86rem;
}
#panel[hidden] { display: none; }
#panel h2 { font-size: .98rem; margin: 0 0 .8rem; padding: 0; border: 0; }
#panel .field { margin: .7rem 0; }
#panel .field .top { display: flex; justify-content: space-between; align-items: baseline; gap: .6rem; }
#panel output { color: var(--muted); font-variant-numeric: tabular-nums; }
#panel input[type="range"] { width: 100%; margin: .35rem 0 0; accent-color: var(--accent); }
#panel .check { display: flex; align-items: center; gap: .5rem; margin: .8rem 0; }
#panel .check input { accent-color: var(--accent); }
#panel .actions { display: flex; justify-content: space-between; gap: .6rem; margin-top: 1rem; }
#panel .actions button {
  font: inherit; color: var(--text); background: var(--surface-2); border: 1px solid var(--border);
  border-radius: 999px; padding: .3rem .9rem; cursor: pointer;
}
#panel .actions button:hover { border-color: var(--accent); }
blockquote { margin: 1.1rem 0; padding: .2rem 1rem; border-left: 3px solid var(--border); color: var(--muted); }
code { font: .9em ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background: var(--code-bg); padding: .12em .34em; border-radius: 4px; }
pre { background: var(--surface-2); border: 1px solid var(--border); padding: 1rem; border-radius: 8px; overflow-x: auto; }
pre code { background: none; padding: 0; font-size: .88em; }
hr { border: 0; border-top: 1px solid var(--border); margin: 2.6rem 0; }
img { max-width: 100%; height: auto; }
.foot { margin-top: 3rem; padding-top: 1rem; border-top: 1px solid var(--border); color: var(--muted); font-size: .8rem; }
@media print { .bar { display: none; } body { background: #fff; color: #000; } a { color: #000; } #hscroll { display: none !important; } .table-wrap { max-height: none; overflow: visible; border: 0; } main { width: auto; } main > :not(.table-wrap):not(pre):not(hr) { max-width: none; } #panel { display: none !important; } }
"""

JS = """
(function () {
  var KEY = 'report-page-theme';
  var root = document.documentElement;
  var saved = null;
  try { saved = localStorage.getItem(KEY); } catch (e) {}
  if (saved === 'light' || saved === 'dark') root.dataset.theme = saved;
  else root.dataset.theme = 'dark';
  var btn = document.getElementById('theme');
  function label() {
    var dark = root.dataset.theme !== 'light';
    btn.textContent = dark ? '\\u263e Dark' : '\\u2600 Light';
    btn.setAttribute('aria-label', dark ? 'Switch to light theme' : 'Switch to dark theme');
  }
  btn.addEventListener('click', function () {
    root.dataset.theme = root.dataset.theme === 'light' ? 'dark' : 'light';
    try { localStorage.setItem(KEY, root.dataset.theme); } catch (e) {}
    label();
  });
  label();
})();

(function () {
  var main = document.querySelector('main');
  if (!main) return;
  var wraps = [];
  var bar = document.createElement('div');
  bar.id = 'hscroll';
  var thumb = document.createElement('div');
  thumb.className = 'thumb';
  bar.appendChild(thumb);
  document.body.appendChild(bar);

  var active = null, dragging = false, startX = 0, startLeft = 0, trackW = 0, thumbW = 0;

  function overflowing(w) { return w.scrollWidth - w.clientWidth > 1; }
  function onScreen(w) {
    var r = w.getBoundingClientRect();
    return r.bottom > 0 && r.top < window.innerHeight;
  }
  function pick() {
    if (active && overflowing(active) && onScreen(active)) return active;
    for (var i = 0; i < wraps.length; i++) {
      if (overflowing(wraps[i]) && onScreen(wraps[i])) return wraps[i];
    }
    return null;
  }
  function update() {
    var w = pick();
    if (!w) { bar.classList.remove('on'); return; }
    var vw = document.documentElement.clientWidth;
    var cw = w.clientWidth, sw = w.scrollWidth;
    thumbW = Math.max(48, Math.round(vw * cw / sw));
    trackW = vw - thumbW;
    thumb.style.width = thumbW + 'px';
    var ratio = (sw - cw) ? w.scrollLeft / (sw - cw) : 0;
    thumb.style.transform = 'translateX(' + Math.round(trackW * ratio) + 'px)';
    bar.classList.add('on');
  }
  function scrollTo(x) {
    var w = pick();
    if (!w) return;
    var max = w.scrollWidth - w.clientWidth;
    w.scrollLeft = Math.max(0, Math.min(max, x));
    update();
  }
  document.querySelectorAll('main table').forEach(function (t) {
    var w = document.createElement('div');
    w.className = 'table-wrap';
    w.tabIndex = 0;
    w.setAttribute('role', 'region');
    w.setAttribute('aria-label', 'Scrollable table');
    t.parentNode.insertBefore(w, t);
    w.appendChild(t);
    wraps.push(w);
    w.addEventListener('pointerenter', function () { active = w; update(); });
    w.addEventListener('focus', function () { active = w; update(); });
    w.addEventListener('scroll', update, { passive: true });
  });
  bar.addEventListener('pointerdown', function (e) {
    var w = pick();
    if (!w) return;
    var max = w.scrollWidth - w.clientWidth;
    if (e.target === thumb) {
      dragging = true; startX = e.clientX; startLeft = w.scrollLeft;
      try { thumb.setPointerCapture(e.pointerId); } catch (err) {}
      e.preventDefault();
      return;
    }
    var x = e.clientX - thumbW / 2;
    scrollTo(trackW > 0 ? (x / trackW) * max : 0);
  });
  bar.addEventListener('pointermove', function (e) {
    if (!dragging) return;
    var w = pick();
    if (!w) return;
    var max = w.scrollWidth - w.clientWidth;
    var dx = e.clientX - startX;
    scrollTo(startLeft + (trackW > 0 ? (dx / trackW) * max : 0));
  });
  bar.addEventListener('pointerup', function () { dragging = false; });
  bar.addEventListener('pointercancel', function () { dragging = false; });
  window.addEventListener('resize', update, { passive: true });
  window.addEventListener('scroll', update, { passive: true });
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(update);
  }
  update();
})();

(function () {
  var KEY = 'report-page-settings';
  var def = { width: 90, size: 17, tableH: 78, wrap: true };
  var root = document.documentElement;
  var s = {};
  Object.keys(def).forEach(function (k) { s[k] = def[k]; });
  try {
    var raw = localStorage.getItem(KEY);
    if (raw) {
      var saved = JSON.parse(raw);
      Object.keys(def).forEach(function (k) {
        if (saved[k] !== undefined && saved[k] !== null) s[k] = saved[k];
      });
    }
  } catch (e) {}
  var btn = document.getElementById('settings');
  var panel = document.getElementById('panel');
  var width = document.getElementById('set-width');
  var size = document.getElementById('set-size');
  var tableH = document.getElementById('set-table');
  var wrap = document.getElementById('set-wrap');
  var outWidth = document.getElementById('out-width');
  var outSize = document.getElementById('out-size');
  var outTable = document.getElementById('out-table');
  function paint() {
    root.style.setProperty('--page-w', s.width + 'vw');
    root.style.setProperty('--font-size', s.size + 'px');
    root.style.setProperty('--table-h', s.tableH + 'vh');
    document.body.dataset.wrap = s.wrap ? 'on' : 'off';
    width.value = s.width; size.value = s.size; tableH.value = s.tableH; wrap.checked = !!s.wrap;
    outWidth.textContent = s.width + '%';
    outSize.textContent = s.size + ' px';
    outTable.textContent = s.tableH + '%';
  }
  function save() {
    try { localStorage.setItem(KEY, JSON.stringify(s)); } catch (e) {}
    window.dispatchEvent(new Event('resize'));
  }
  function open(show) {
    panel.hidden = !show;
    btn.setAttribute('aria-expanded', show ? 'true' : 'false');
    if (show) width.focus();
  }
  btn.addEventListener('click', function () { open(panel.hidden); });
  document.getElementById('set-close').addEventListener('click', function () { open(false); btn.focus(); });
  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape' && !panel.hidden) { open(false); btn.focus(); }
  });
  document.addEventListener('pointerdown', function (e) {
    if (!panel.hidden && !panel.contains(e.target) && e.target !== btn) open(false);
  });
  width.addEventListener('input', function () { s.width = +width.value; paint(); save(); });
  size.addEventListener('input', function () { s.size = +size.value; paint(); save(); });
  tableH.addEventListener('input', function () { s.tableH = +tableH.value; paint(); save(); });
  wrap.addEventListener('change', function () { s.wrap = wrap.checked; paint(); save(); });
  document.getElementById('set-reset').addEventListener('click', function () {
    Object.keys(def).forEach(function (k) { s[k] = def[k]; });
    paint(); save();
  });
  paint();
})();
"""

def render(md_path: pathlib.Path, title: str | None, source: str | None) -> str:
    text = md_path.read_text(encoding="utf-8")
    body = markdown.markdown(
        text,
        extensions=["tables", "fenced_code", "sane_lists", "attr_list", "toc"],
        extension_configs={"toc": {"permalink": False}},
    )
    # The report's own H1 is the page title; do not repeat it in the bar.
    heading = title
    if not heading:
        m = re.search(r"^#\s+(.+)$", text, re.M)
        heading = m.group(1).strip() if m else md_path.stem
    where = source or str(md_path)
    stamp = datetime.date.today().isoformat()
    return f"""<!doctype html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(re.sub(r"<[^>]+>", "", heading))}</title>
<style>{CSS}</style>
</head>
<body>
<div class="bar"><span class="where">{html.escape(where)} &middot; {stamp}</span><button id="settings" type="button" aria-expanded="false" aria-controls="panel">&#9881; Settings</button><button id="theme" type="button">&#9790; Dark</button></div>
<div id="panel" role="dialog" aria-label="Display settings" hidden>
  <h2>Display settings</h2>
  <div class="field">
    <div class="top"><label for="set-width">Page width</label><output id="out-width">90%</output></div>
    <input id="set-width" type="range" min="60" max="100" step="1" value="90">
  </div>
  <div class="field">
    <div class="top"><label for="set-size">Text size</label><output id="out-size">17 px</output></div>
    <input id="set-size" type="range" min="14" max="22" step="1" value="17">
  </div>
  <div class="field">
    <div class="top"><label for="set-table">Table height</label><output id="out-table">78%</output></div>
    <input id="set-table" type="range" min="40" max="95" step="1" value="78">
  </div>
  <label class="check"><input id="set-wrap" type="checkbox" checked> Wrap long cell text</label>
  <div class="actions"><button id="set-reset" type="button">Reset</button><button id="set-close" type="button">Close</button></div>
</div>
<main>
{body}
<div class="foot">Rendered by crafting-guild scripts/report-page.py &middot; diffwright palette, dark by default.</div>
</main>
<script>{JS}</script>
</body>
</html>
"""

def main() -> int:
    ap = argparse.ArgumentParser(description="Render a Markdown report as one HTML page (dark by default).")
    ap.add_argument("file", type=pathlib.Path)
    ap.add_argument("--out", type=pathlib.Path, help="directory to write index.html into (default: beside the file, .page/)")
    ap.add_argument("--title")
    ap.add_argument("--source", help="label in the top bar (default: the file path)")
    ap.add_argument("--serve", action="store_true", help="render to a temp dir and serve it")
    ap.add_argument("--port", type=int, default=8811)
    ap.add_argument("--bind", default="127.0.0.1")
    args = ap.parse_args()
    if not args.file.is_file():
        sys.exit(f"no such file: {args.file}")

    page = render(args.file.resolve(), args.title, args.source)
    if args.serve:
        out = pathlib.Path(tempfile.mkdtemp(prefix="report-page-"))
    else:
        out = args.out or (args.file.resolve().parent / ".page")
    out.mkdir(parents=True, exist_ok=True)
    (out / "index.html").write_text(page, encoding="utf-8")
    print(out / "index.html")
    if args.serve:
        url = f"http://{args.bind}:{args.port}/"
        print(url, flush=True)
        try:
            subprocess.run(
                [sys.executable, "-m", "http.server", str(args.port), "--bind", args.bind, "--directory", str(out)],
                check=False,
            )
        except KeyboardInterrupt:
            pass
        finally:
            shutil.rmtree(out, ignore_errors=True)
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
