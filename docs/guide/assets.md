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
export function render(ctx, page) {
  page.html(`<html><head><link rel="stylesheet" href="/assets/css/site.css"></head>
<body><img src="/assets/img/logo.png" alt=""></body></html>`);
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

Wherever a browser takes a URL from what you wrote, and the URL is a
whole path of `assets/`.

**In markup**, in an attribute's value: the value itself, or each URL
of a `srcset`.

```html
<link rel="stylesheet" href="/assets/css/site.css">
<img src="/assets/img/logo.png" srcset="/assets/img/logo.png 1x, /assets/img/logo-2x.png 2x">
<a href="/assets/img/map.svg#north">The north</a>
```

A path ends at white space or the end of the value; in a `srcset` a
comma ends it too. A `#fragment` is kept after the address.

**In CSS**: a stylesheet under `assets/`, a `<style>` element, a
`style` attribute. Every place CSS takes a URL: `url(...)`,
`@import`, `image-set(...)`, `src(...)`.

```css
@import "base.css";
.hero { background: url(/assets/img/hero.jpg); }
.icon { background: image-set("../img/icon.png" 1x, "../img/icon-2x.png" 2x); }
```

```html
<div style="background: url(/assets/img/hero.jpg)"></div>
```

In a stylesheet a relative path is read from the stylesheet's own
place. In a page's `<style>` or `style` only `/assets/...` is the
project's: a relative path there is relative to the page's address,
which the build does not know.

**In a string that is the path and nothing else**, wherever the string
goes. This is how a page chooses a file when it is made:

```ts
const sheet = ctx.dark ? "/assets/css/dark.css" : "/assets/css/light.css";
return `<link rel="stylesheet" href="${sheet}">`;
```

Left as written everywhere: a whole URL (`https://...`, `//host/...`,
`data:...`), any other absolute path, a lone `#fragment`, and anything
in a comment or in text a visitor reads (`<p>/assets/x.png</p>`).

## A path the build cannot rewrite stops the build

The server serves nothing at a plain path, so a path under `/assets/`
that would reach a browser as you wrote it is a broken link. The build
refuses each, where it is written:

- **A path put together from parts**
  (`asset_path_built`): `/assets/img/${name}.png`, `"/assets/" + name`,
  `${base}/assets/app.css`. Write each file's path whole and choose
  among the whole paths, as above.
- **A path in code** (`asset_path_in_code`): in a handler attribute, a
  `{{ }}`, a `<script>`, or the code of `page.run()`. Name the file in an
  attribute the code reads, or give the code the path as a value.
- **A path that is part of something else** (`asset_path_left`): a
  string with other text round the path (`"see /assets/a.png"`), a CSS
  value outside `url()` (`content: "/assets/a.png"`,
  `--image: /assets/a.png`), a word after a `=` (`content="0;
  url=/assets/a.png"`).
- **A path that is not written as it is read**
  (`asset_path_escaped`): with a CSS escape (`url(\2f assets/a.png)`),
  a character reference (`&#47;assets/a.png`), a `\`, a `..` on the
  way (`/x/../assets/a.png`), or a line's end inside it.
- **A path in another case** (`/Assets/a.png`) names no file
  (`asset_not_found`).

What the build does not read, and so cannot refuse: a path made of
strings none of which holds `/assets/` whole (`"/ass" + "ets/a.png"`),
one written with a JavaScript escape inside code, one made in the
browser, a relative path in a page that happens to lead to `/assets/`,
markup a Zig handler writes, and what a file of `assets/` that is not
a stylesheet names (an SVG's `href`, a script's `fetch`). Such a path
is answered as any address the server does not know, and `tiger-web
dev` says in its log which path was asked for and why.

## How a file is answered

| Header | Why |
|---|---|
| `Content-Type` | from the extension, by the table below: never guessed |
| `Content-Length` | the file's size |
| `Cache-Control: public, max-age=31536000, immutable` | the address holds the digest, so the bytes at it never change |
| `X-Content-Type-Options: nosniff` | a file is what its type says: a script only when it is sent as one |
| `Content-Security-Policy: sandbox` | a file opened as a document of its own (an SVG's address in the address bar) runs no script and cannot act as your site; a file a page loads is under the page's policy, and is not affected |

No cookie is read or set: a file is the same for every visitor.

A route may not be under `/assets/` or begin `/kissly-`
(`route_pattern_reserved`): the server answers those from its files
before it matches a route.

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

A file is at most 4 MiB, the files 16 MiB together as they are served
(a stylesheet's addresses are longer than the paths you wrote), and
there are at most 1,023 of them. A larger file wants ranges and downloads that
resume: serve it from a store made for files and name it by its whole
URL.

The build lists at most 4,096 directories under `assets/`, and is given
at most 16,384 entries of them, hidden ones counted; past either it
stops and names the directory it was listing. A hidden directory is
never listed, nor is one whose path is so long that no file in it could
have an address of 256 bytes.

A file that no page names is compiled in and served at its address all
the same.

The build runs no bundler, compressor or minifier: a file is served as
it is, but for a stylesheet's addresses.

## What stops the build

Each is said where the file is named, or against the file itself
([Build errors](build-errors.md)):

| Error | When |
|---|---|
| `asset_not_found` | a page or a stylesheet names a file that is not in `assets/` |
| `asset_path_built`, `asset_path_in_code`, `asset_path_left`, `asset_path_escaped` | a path the build cannot rewrite, above |
| `asset_path_query` | a path has a `?`: the digest is what a query was for |
| `asset_url_outside` | a stylesheet's relative path leaves `assets/` |
| `asset_cycle` | stylesheets import each other in a circle |
| `asset_extension_unknown` | a file's extension is not in the table |
| `asset_too_large`, `assets_too_large`, `assets_too_many` | the limits above |
| `asset_name_refused`, `asset_name_too_long` | a name an address cannot hold |
| `asset_not_file` | a link, or anything else that is not a file |
| `asset_unreadable` | a file or a directory the build is not allowed to read |
| `assets_not_directory` | `assets` is a file or a link: no link is followed |
| `asset_directory_too_deep` | a directory too deep for any file in it to have an address |
| `assets_too_many_directories`, `assets_too_many_entries` | more directories or entries than the build lists |
