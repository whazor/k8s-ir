"""Check every generated page, fragment link and advertised Markdown source."""
from html.parser import HTMLParser
import json
from pathlib import Path
import sys
from urllib.parse import urlsplit


class Links(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.ids = set()
        self.urls = []
        self.previews = set()
        self.feed(path.read_text())
        self.close()

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if "data-source" in values:
            self.previews.update(values["data-source"].split())
        if "id" in values:
            assert values["id"] not in self.ids, values["id"]
            self.ids.add(values["id"])
        for attr in ("href", "src"):
            if attr in values:
                self.urls.append(values[attr])


site = Path(sys.argv[1])
pages = {path: Links(path) for path in site.glob("*.html")}
fixture = site / "fixtures.html"
payload = fixture.read_text().split('id="fixture-sources">', 1)[1].split('</script>', 1)[0]
sources = json.loads(payload)
assert pages[fixture].previews
for key in pages[fixture].previews:
    assert sources["files"].get(key) or sources["rules"].get(key), key
for path, page in pages.items():
    assert {"assets/codemirror.js", "assets/highlight.js", "assets/highlight.css"} <= set(page.urls), path

index = site / "index.html"
data = (site / "assets/search.js").read_text().split(" = ", 1)[1]
results = json.loads(data.strip().removesuffix(";"))
assert {site / url.split("#")[0] for url, *_ in results} == pages.keys()
pages[index].urls.extend(url for url, *_ in results)
for path in list(pages):
    for url in pages[path].urls:
        ref = urlsplit(url)
        assert not ref.scheme and not ref.netloc, (path, url)
        target = path.parent / ref.path if ref.path else path
        assert target.is_file(), (path, url)
        if ref.fragment:
            if target not in pages:
                pages[target] = Links(target)
            assert ref.fragment in pages[target].ids, (path, url)
print(f"Verified {len(results)} search entries and all local links.")
