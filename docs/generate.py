"""Render ordered Markdown guides with relative links and a local search index."""
from html import escape, unescape
import json
from pathlib import Path
import re
from shutil import copyfile
from string import Template
import sys

import markdown

source = Path(__file__).parent
out = Path(sys.argv[1])
assets = out / "assets"
assets.mkdir(parents=True, exist_ok=True)
for path in map(Path, sys.argv[2:]):
    copyfile(path, assets / path.name)


def icon(name):
    return f'<svg aria-hidden="true" class="icon"><use href="assets/icons.svg#{name}"/></svg>'


def text(html):
    return " ".join(unescape(re.sub(r"<[^>]*>", " ", html)).split())


pages, groups, search = {}, {}, []
for path in sorted((source / "pages").glob("*.md")):
    slug = path.stem.split("-", 1)[1]
    filename = slug + ".html"
    if filename in pages:
        raise ValueError(f"duplicate page {slug}")
    meta, md = path.read_text().split("\n\n", 1)
    group, symbol = meta.split(" | ")
    renderer = markdown.Markdown(extensions=["fenced_code", "tables", "toc", "sane_lists"])
    html = renderer.convert(md)
    heading, = renderer.toc_tokens
    title = heading["name"]
    toc = heading["children"]
    summary = text(re.search(r"<p>(.*?)</p>", html, re.S)[1])
    groups.setdefault(group, []).append(filename)
    pages[filename] = (title, symbol, summary, html, toc)
    (out / (slug + ".md")).write_text(md)
    sections = re.split(r"(?=<h2 )", html)
    for section, block in zip([heading] + toc, sections, strict=True):
        url = filename if section is heading else filename + "#" + section["id"]
        search.append([url, title, section["name"], text(block)])

(assets / "search.js").write_text("const searchIndex = " + json.dumps(search) + ";\n")
template = Template((source / "template.html").read_text())
nav = ["index.html", "benchmarks.html", "conformance.html"]
for i, (filename, (title, _, summary, html, toc)) in enumerate(pages.items()):
    active = filename if filename in nav else nav[0]
    top = ""
    for dest in nav:
        label = "Documentation" if dest == nav[0] else pages[dest][0]
        state = ' aria-current="true"' if active == dest else ''
        top += f'<a href="{dest}"{state}>{label}</a>'
    menu = ""
    for group, links in groups.items():
        menu += f'<div class="group"><h2>{escape(group)}</h2>'
        for dest in links:
            label, symbol = pages[dest][:2]
            state = ' aria-current="page"' if filename == dest else ''
            menu += f'<a href="{dest}"{state}>{icon(symbol)}{label}</a>'
        menu += "</div>"
    outline = "".join(f'<a href="#{s["id"]}">{s["name"]}</a>' for s in toc)
    pager = ""
    for delta, caption in [(-1, "Previous"), (1, "Next")]:
        if 0 <= i + delta < len(pages):
            dest = list(pages)[i + delta]
            pager += (f'<a href="{dest}" class="{caption.lower()}" aria-label="{caption} page, {pages[dest][0]}">'
                      f'{icon("arrow")}{pages[dest][0]}</a>')
    (out / filename).write_text(template.substitute(
        title=title, description=escape(summary, quote=True), top=top, menu=menu,
        outline=outline, content=html, pager=pager, markdown=filename[:-5] + ".md",
    ))
