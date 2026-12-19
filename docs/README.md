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
