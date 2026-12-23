# A project's own files: `assets/`

A stylesheet, a font, an image, a script of a library: put it in the
project's `assets/` directory and name it by its plain path.

```
my-project/
  assets/
    css/site.css
    fonts/page.woff2
    img/logo.png
  src/
    home.ts
```

```ts
// [render] .show_home
export function render(ctx) {
  return `<html><head><link rel="stylesheet" href="/assets/css/site.css"></head>
<body><img src="/assets/img/logo.png" alt=""></body></html>`;
}
```

```css
/* assets/css/site.css */
@font-face {
  font-family: "Page";
  src: url(../fonts/page.woff2) format("woff2");
}
```

`tiger-web build` compiles every file of `assets/` into the project's
server, and the server sends each from its own memory. Nothing is read
from the disk when a request comes, and no path is taken from a
request: a server that is deployed is one file, as before.

## The address holds the file's digest

The build does not serve `/assets/css/site.css`. It serves

```
/assets/css/site.3f9a0c51d2e4b6a8091c2d3e4f5a6b7c.css
```

where the 32 digits are the first 16 bytes of the SHA-256 of the bytes
served, and it rewrites the plain path to that address in the copy of
your handlers that runs. Your files are not changed.

The server answers the address with `Cache-Control: public,
max-age=31536000, immutable`: a browser that has the file never asks
for it again. When the file changes its address changes, so nothing
has to be invalidated, and there is no `?v=2` to keep.

A stylesheet is served with the addresses of the files it names, so
its own address follows theirs: change one byte of the font above and
the font, the stylesheet and the page's link all get new addresses.

## Where the build rewrites a path

**In markup**, in an attribute's value, a path that starts with
`/assets/` and begins the value or follows white space or a comma:

```html
<link rel="stylesheet" href="/assets/css/site.css">
<img src="/assets/img/logo.png" srcset="/assets/img/logo.png 1x, /assets/img/logo-2x.png 2x">
<a href="/assets/img/map.svg#north">The north</a>
```

The path runs to white space, a comma, a `#` or the end of the value.
A `#fragment` is kept after the address.

**In a stylesheet** under `assets/`, in `url(...)` and `@import`:

```css
@import "base.css";
.hero { background: url(/assets/img/hero.jpg); }
.icon { background: url(../img/icon.svg#check); }
```

A relative path is read from the stylesheet's own place.

Left as written, in both: a whole URL (`https://...`, `//host/...`,
`data:...`), any other absolute path, and a lone `#fragment`.

Not rewritten:

- text outside an attribute (`<p>/assets/x.png</p>` stays as it is);
- a path a `${}` hole is part of, or one in an attribute that holds a
  `{{ }}` or is a handler: it is put together when the page is made;
- a `style="..."` attribute's `url(...)` and a `<style>` element's
  text: name files from a stylesheet in `assets/`;
- markup a Zig handler writes.

A plain path that reaches the server was not rewritten. It is answered
as any address the server does not know, and `tiger-web dev` says in
its log which path was asked for.

## The files the build takes

The extension decides the content type, from a fixed table, in
lowercase:

| Extension | Content type |
|---|---|
| `avif` | `image/avif` |
| `css` | `text/css; charset=utf-8` |
| `gif` | `image/gif` |
| `ico` | `image/x-icon` |
| `jpeg`, `jpg` | `image/jpeg` |
| `js`, `mjs` | `text/javascript; charset=utf-8` |
| `json`, `map` | `application/json; charset=utf-8` |
| `otf` | `font/otf` |
| `png` | `image/png` |
| `svg` | `image/svg+xml` |
| `ttf` | `font/ttf` |
| `txt` | `text/plain; charset=utf-8` |
| `webp` | `image/webp` |
| `woff` | `font/woff` |
| `woff2` | `font/woff2` |

A file with any other extension stops the build. There is no HTML: a
document is a `render`'s.

A name holds letters, digits, `.`, `_` and `-`. A name that begins
with a dot (`.DS_Store`, `.gitkeep`), or is under a directory that
does, is passed over.

A file is at most 4 MiB, the files 16 MiB together, and there are at
most 1,023 of them. A larger file wants ranges and downloads that
resume: serve it from a store made for files and name it by its whole
URL.

A file that no page names is compiled in and served at its address all
the same.

The build runs no bundler, compressor or minifier: a file is served as
it is, but for a stylesheet's addresses.

## What stops the build

Each is said where the file is named, or against the file itself
([Build errors](build-errors.md)):

| Error | When |
|---|---|
| `asset_not_found` | markup or a stylesheet names a file that is not in `assets/` |
| `asset_path_query` | a path has a `?`: the digest is what a query was for |
| `asset_url_outside` | a stylesheet's relative path leaves `assets/` |
| `asset_cycle` | stylesheets import each other in a circle |
| `asset_extension_unknown` | a file's extension is not in the table |
| `asset_too_large`, `assets_too_large`, `assets_too_many` | the limits above |
| `asset_name_refused`, `asset_name_too_long` | a name an address cannot hold |
| `asset_not_file` | a link, or anything else that is not a file |
