"""Verify immutable asset names and references in the published site."""
from hashlib import file_digest, sha256
from pathlib import Path
import re
import sys

site = Path(sys.argv[1])


def digest(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256")


# The two mutually dependent chunks share a directory fingerprint.
chunks, = (site / "unkernel").glob("_chunks-*")
pair = [digest(chunks / name).digest() for name in ("core.mjs", "client.mjs")]
assert chunks.name == "_chunks-" + sha256(b"".join(pair)).hexdigest()[:16]
for path in site.rglob("*"):
    if path.suffix in {".js", ".css", ".svg", ".woff2", ".mjs", ".wasm", ".squashfs"} and path.parent != chunks:
        assert path.stem.endswith("-" + digest(path).hexdigest()[:16]), path

for page in site.rglob("*.html"):
    for ref in re.findall(r'(?:src|href)="([^"]+)"|url\(([^)]+)\)', page.read_text()):
        url = (ref[0] or ref[1]).split("#")[0]
        if url and ":" not in url:
            assert (page.parent / url).exists(), (page, url)

# Check non-HTML imports, including the generated SVG references in docs search.
for pattern, base, expected in [
    ("demo-*.js", site, ["preview-*.js", "shell-*.js", "guest-*.squashfs", "unkernel/web-*.mjs"]),
    ("shell-*.js", site, ["xterm-*.mjs", "addon-fit-*.mjs"]),
    ("unkernel/web-*.mjs", site / "unkernel", ["unkernel-*.wasm", "_chunks-*/core.mjs"]),
    ("docs/assets/site-*.js", site / "docs", ["assets/icons-*.svg"]),
    ("docs/assets/style-*.css", site / "docs/assets", ["inter-*.woff2"]),
]:
    parent, = site.glob(pattern)
    for dependency in expected:
        target, = base.glob(dependency)
        assert target.relative_to(base).as_posix() in parent.read_text(), (parent, target)

# The blog and docs share the same source viewer, including original filenames.
blog = (site / "index.html").read_text()
guide = (site / "docs/fixtures.html").read_text()
for html in (blog, guide):
    assert html.count('id="fixture-graph"') == 1
    assert "fixture-graph -->" not in html
    assert "market.spec.cjs" in html
    for suffix in ("css", "js"):
        asset, = site.glob(f"docs/assets/fixture-*.{suffix}")
        assert asset.name in html
assert blog.split('id="fixture-sources">')[1].split('</script>')[0] == guide.split('id="fixture-sources">')[1].split('</script>')[0]
for chart in ("cilium-overhead", "cilium-throughput"):
    image, = site.glob(f"docs/assets/{chart}-*.svg")
    assert image.relative_to(site).as_posix() in blog
