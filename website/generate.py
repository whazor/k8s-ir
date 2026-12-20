"""Render the site with stable page URLs and content-addressed dependencies."""
from pathlib import Path
from shutil import copyfile
from string import Template
import hashlib
import sys
import tarfile

import markdown

out, docs, guest, sdk, xterm, fit = map(Path, sys.argv[1:])
source = Path(__file__).parent


def publish(name, data):
    """Hash the final bytes, after substituting any child asset URLs."""
    path = Path(name)
    digest = hashlib.sha256(data).hexdigest()[:16]
    url = path.with_stem(f"{path.stem}-{digest}")
    (out / url).parent.mkdir(parents=True, exist_ok=True)
    (out / url).write_bytes(data)
    return url.as_posix()


def rewrite(text, urls):
    for old, new in urls.items():
        text = text.replace(old, new)
    return text


# Keep the original docs target independent of the site's cache policy.
assets = docs / "assets"
(out / "docs/assets").mkdir(parents=True)
doc_urls = {}
for path in sorted(assets.iterdir()):
    if path.name == "fixture.html":
        continue
    if path.suffix == ".txt":
        copyfile(path, out / "docs/assets" / path.name)
    elif path.suffix not in (".css", ".js"):
        url = publish("docs/assets/" + path.name, path.read_bytes())
        doc_urls["assets/" + path.name] = url.removeprefix("docs/")

# CSS resolves fonts relative to the stylesheet. JS builds SVG links relative
# to the current document, including the fragment that identifies each icon.
for path in sorted(assets.iterdir()):
    if path.suffix in (".css", ".js"):
        refs = {Path(k).name: Path(v).name for k, v in doc_urls.items()} if path.suffix == ".css" else doc_urls
        data = rewrite(path.read_text(), refs).encode()
        url = publish("docs/assets/" + path.name, data)
        doc_urls["assets/" + path.name] = url.removeprefix("docs/")

for page in docs.iterdir():
    if page.is_file():
        (out / "docs" / page.name).write_text(rewrite(page.read_text(), doc_urls))

urls = {"docs/" + k: "docs/" + v for k, v in doc_urls.items()}
for archive, name in [(xterm, "xterm"), (fit, "addon-fit")]:
    with tarfile.open(archive, "r:gz") as package:
        (out / (name + "-LICENSE")).write_bytes(package.extractfile("package/LICENSE").read())
        members = ["lib/" + name + ".mjs"]
        if name == "xterm":
            members.append("css/xterm.css")
        for member in members:
            filename = Path(member).name
            urls[filename] = publish(filename, package.extractfile("package/" + member).read())

# Unkernel's core and client import each other. Version their directory
# together so their relative imports stay intact, independent of the WASM.
with tarfile.open(sdk, "r:gz") as package:
    wasm = publish("unkernel/unkernel.wasm", package.extractfile("package/dist/unkernel.wasm").read())
    chunks = [package.extractfile("package/dist/_chunks/" + name).read()
              for name in ("core.mjs", "client.mjs")]
    digest = hashlib.sha256(b"".join(hashlib.sha256(data).digest() for data in chunks)).hexdigest()[:16]
    directory = out / "unkernel" / ("_chunks-" + digest)
    directory.mkdir()
    for name, data in zip(("core.mjs", "client.mjs"), chunks):
        (directory / name).write_bytes(data)
    web = package.extractfile("package/dist/web.mjs").read().decode()
    web = web.replace("./_chunks/", "./" + directory.name + "/").replace("./unkernel.wasm", "./" + Path(wasm).name)
    urls["unkernel/web.mjs"] = publish("unkernel/web.mjs", web.encode())
    for name in ("LICENSE", "LICENSE-MIT", "THIRD-PARTY.md"):
        (out / "unkernel" / name).write_bytes(package.extractfile("package/" + name).read())

# Unkernel reserves the query string for its byte range cache.
with guest.open("rb") as stream:
    digest = hashlib.file_digest(stream, "sha256").hexdigest()[:16]
urls[guest.name] = f"guest-{digest}.squashfs"
copyfile(guest, out / urls[guest.name])
for name in ("preview.js", "shell.js", "demo.js"):
    data = rewrite((source / name).read_text(), {"./" + k: "./" + v for k, v in urls.items()})
    urls[name] = publish(name, data.encode())

renderer = markdown.Markdown(extensions=["fenced_code", "tables", "toc", "sane_lists"])
article = renderer.convert((source.parent / "BLOG.md").read_text())
# Frame the illustration within the supplied screenshot, above the benchmarks.
illustration = """<div style="position:relative;aspect-ratio:768/259;overflow:hidden;border-radius:16px">
  <img src="docs/assets/k8s-ir.png" alt="A Kubernetes server connected to four smaller machines" style="position:absolute;width:106.12%;max-width:none;left:-3.39%;top:-22.78%">
</div>"""
source_link = '<a href="https://github.com/whazor/k8s-ir">View the source on GitHub</a>'
article = article.replace('</p>\n<h2 id="benchmarks">', f' {source_link}</p>\n{illustration}\n<h2 id="benchmarks">', 1)
# Keep the embedded source files verbatim when fingerprinting the demo scripts.
graph = (assets / "fixture.html").read_text()
graph = rewrite(graph, {key: "docs/" + url for key, url in doc_urls.items()})
template = Template((source / "template.html").read_text())
for name, title, body in [
    ("index.html", renderer.toc_tokens[0]["name"], f"<article>{article}</article>"),
    ("try.html", "Try k8s-ir", Template((source / "try.html").read_text()).substitute(
        kernel_bytes=(out / wasm).stat().st_size)),
]:
    fixture_css = '<link rel="stylesheet" href="docs/assets/fixture.css">' if name == "index.html" else ""
    page = template.substitute(title=title, article=body, fixture_css=fixture_css)
    (out / name).write_text(rewrite(page, urls).replace("<!-- fixture-graph -->", graph))
