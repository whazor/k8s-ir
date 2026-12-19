"""Render BLOG.md as the homepage alongside the existing documentation."""
from pathlib import Path
from shutil import copytree
from string import Template
import sys
import tarfile

import markdown

out, docs, guest, sdk, xterm, fit = map(Path, sys.argv[1:])
copytree(docs, out / "docs")
source = Path(__file__).parent
renderer = markdown.Markdown(extensions=["fenced_code", "tables", "toc", "sane_lists"])
article = renderer.convert((source.parent / "BLOG.md").read_text())
template = Template((source / "template.html").read_text())
(out / "index.html").write_text(template.substitute(
    title=renderer.toc_tokens[0]["name"], article=f"<article>{article}</article>",
))
(out / "try.html").write_text(template.substitute(
    title="Try k8s-ir", article=(source / "try.html").read_text(),
))
(out / "demo.js").write_bytes((source / "demo.js").read_bytes())
(out / "preview.js").write_bytes((source / "preview.js").read_bytes())
(out / "shell.js").write_bytes((source / "shell.js").read_bytes())
(out / guest.name).write_bytes(guest.read_bytes())

# Only the browser runtime. No CDN, distribution image or remote network bridge.
with tarfile.open(sdk, "r:gz") as package:
    for name in ["web.mjs", "_chunks/core.mjs", "_chunks/client.mjs", "unkernel.wasm",
                 "LICENSE", "LICENSE-MIT", "THIRD-PARTY.md"]:
        path = out / "unkernel" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        prefix = "package/dist/" if name.endswith((".mjs", ".wasm")) else "package/"
        path.write_bytes(package.extractfile(prefix + name).read())

for archive, name in [(xterm, "xterm"), (fit, "addon-fit")]:
    with tarfile.open(archive, "r:gz") as package:
        for member in ["lib/" + name + ".mjs", "LICENSE"] + (["css/xterm.css"] if archive == xterm else []):
            dest = name + "-LICENSE" if member == "LICENSE" else Path(member).name
            (out / dest).write_bytes(package.extractfile("package/" + member).read())
