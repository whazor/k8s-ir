"""Render ordered Markdown guides with relative links and a local search index."""
from html import escape, unescape
import ast
import json
import tarfile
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


def codemirror(archive):
    # Bundle only the standalone highlighter and the modes used on the site.
    modules = ["addon/runmode/runmode-standalone.js"]
    modules.extend(f"mode/{mode}/{mode}.js" for mode in ("python", "shell", "yaml", "sql", "javascript", "clike", "xml", "css", "htmlmixed"))
    with tarfile.open(archive, "r:gz") as package:
        (assets / "codemirror-license.txt").write_bytes(package.extractfile("package/LICENSE").read())
        bundle = b"\n".join(package.extractfile("package/" + name).read() for name in modules)
        (assets / "codemirror.js").write_bytes(bundle)


def fixture_rules(build):
    # This fixture uses the Python-compatible subset of Starlark. Preserve
    # whole declarations for the source viewer.
    rules = {}
    for statement in ast.parse(build).body:
        if isinstance(statement, ast.Expr) and isinstance(statement.value, ast.Call):
            for arg in statement.value.keywords:
                if arg.arg == "name":
                    rules[ast.literal_eval(arg.value)] = ast.get_source_segment(build, statement)
    return rules


files = {}
for path in map(Path, sys.argv[2:]):
    if path.name == "codemirror.tgz":
        codemirror(path)
    elif path == Path("website/BUILD.bazel"):
        files["website/BUILD.bazel"] = path.read_text()
    elif path.parent in (Path("tests/market"), Path("website")):
        files[path.name] = path.read_text()
    else:
        copyfile(path, assets / path.name)

rules = fixture_rules(files["BUILD.bazel"])
rules["//website:market_server"] = fixture_rules(files.pop("website/BUILD.bazel"))["market_server"]
previews = json.dumps({"files": files, "rules": rules}).replace("<", "\\u003c")


# The website embeds the same graph with paths relative to its own page.
graph = (source / "fixture.html").read_text()
fragment = (graph + f'<script type="application/json" id="fixture-sources">{previews}</script>\n'
            '<script defer src="assets/fixture.js"></script>')
(assets / "fixture.html").write_text(fragment)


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
    if slug == "fixtures":
        md = re.sub(r"{{fixture:([a-z ]+)}}",
                    lambda m: "\n\n".join(rules[name] for name in m[1].split()), md)
    group, symbol = meta.split(" | ")
    renderer = markdown.Markdown(extensions=["fenced_code", "tables", "toc", "sane_lists"])
    html = renderer.convert(md)
    md = md.replace("<!-- fixture-graph -->", graph)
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
        fixture_css='<link rel="stylesheet" href="assets/fixture.css">' if filename == "fixtures.html" else "",
        title=title, description=escape(summary, quote=True), top=top, menu=menu,
        outline=outline, content=html.replace("<!-- fixture-graph -->", fragment), pager=pager, markdown=filename[:-5] + ".md",
    ))
