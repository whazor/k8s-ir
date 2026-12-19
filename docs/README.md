# Documentation site

Run `bazel run //docs:serve -- 8000` and open [the preview](http://127.0.0.1:8000).
After editing, run `bazel build //docs` and refresh the browser.
The static output in `bazel-bin/docs/site` includes the search index, Inter font
and its license. Serve this directory over HTTP at any base path.

Add a numbered Markdown file under `pages/`. The number controls the reading
order. A filename such as `13-storage.md` becomes `storage.html`. Use a section
name and an icon ID from `assets/icons.svg` on the first line.

```markdown
Guides | storage

# Storage

A short explanation of what the reader will do.

## Prepare a volume

The first step goes here.
```

Use one top-level heading and link to generated pages with relative URLs.
Run `bazel test //docs:links` to check the pages, fragments, assets and search index.

Code blocks use the self-hosted CodeMirror standalone highlighter shared
with the website. Set a language on each Markdown fence. The source previews
in the Bazel diagram use the files in `//tests/market:diagram_sources`.
A diagram button's `data-source` starts with its rule or file. The remaining
entries share a second pane that opens on the first related source.
The docs generator extracts declarations from the
Python-compatible subset of Starlark used in that BUILD file.
