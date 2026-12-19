"""Render BLOG.md as the homepage alongside the existing documentation."""
from pathlib import Path
from shutil import copyfile, copytree
from string import Template
import hashlib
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


def publish(name, data):
    """Keep cached modules and the guest in sync with their importer."""
    (out / name).write_bytes(data)
    return name + "?v=" + hashlib.sha256(data).hexdigest()[:16]


# Unkernel appends a per-block query for range caching. Version the path itself.
with guest.open("rb") as stream:
    digest = hashlib.file_digest(stream, "sha256").hexdigest()[:16]
image = f"guest-{digest}.squashfs"
copyfile(guest, out / image)
demo = (source / "demo.js").read_text().replace("./guest.squashfs", "./" + image)
for asset in [source / "preview.js", source / "shell.js"]:
    url = publish(asset.name, asset.read_bytes())
    demo = demo.replace(f'"./{asset.name}"', f'"./{url}"')
entry = publish("demo.js", demo.encode())
page = (source / "try.html").read_text().replace('src="demo.js"', f'src="{entry}"')
(out / "try.html").write_text(template.substitute(title="Try k8s-ir", article=page))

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
