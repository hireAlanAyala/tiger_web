"""Builds the whole of kissly.dev, the folder site/out, from its sources:

  site/landing/index.html     -> out/<language>.html       a language's home page
  site/landing/* (the rest)   -> out/                      as it is
  site/docs/*.md, recipes/,   -> out/<language>/docs/<page>.html, a page that
  essays/, snippets/,            shows code of the language, and
  template.html                  out/docs/<page>.html, one that is the same in
                                 every language (SHARED), once
                              -> out/<language>/docs.html (the list of pages),
                                 and beside its pages kissly-docs.md (all of
                                 them as Markdown) and llms.txt
  docs/guide/reference-*.md   -> the Reference pages, shared
  the addresses of before     -> out/_redirects, which the host reads
  site/install.sh             -> out/install     kissly.dev/install, the script
                                 of the newest release, as that release has it.
                                 Not there before the first one: then neither is
                                 the address (docs/internal/decision-install.md)

The host (Cloudflare Pages) serves actions.html as /actions, and 404.html
where there is nothing. Plan: docs/plans/languages-and-addresses.md.

Run: python3 site/build.py, with the packages of site/requirements.txt
(pip install --require-hashes -r site/requirements.txt). The same sources
give the same bytes: nothing of the date, the machine or the order of a
directory goes into a file. site/out is not committed; .github/workflows/
site.yml builds it and deploys it. The reference pages are written from the
code by `./zig/zig build reference` and committed; CI checks they are fresh.
A source that is missing (a page, a snippet of a language) stops the build.
Test: python3 site/build_test.py."""
import html, os, re, shutil
import markdown
from pygments import highlight
from pygments.formatters import HtmlFormatter
from pygments.lexers import get_lexer_by_name

SITE = os.path.dirname(os.path.abspath(__file__))
GUIDE = os.path.join(os.path.dirname(SITE), "docs", "guide")

# The language `/` opens on: this line alone decides it, and moves nothing
# else. Rust, once its adapter is done (owner, 2027-01-01).
LANGUAGE_OPENING = "typescript"
# The languages that are published. To add one, at the end: its row in LANGS,
# its key here, its snippets (site/docs/snippets/*/<language>.*), and its own
# copy of each page whose code is in the page (site/docs/<language>/recipes/
# *.md). The build names each that is missing. The first is the one the site
# began with: the addresses of before lead to it, and the links of a shared
# page are written for it. So it stays first.
LANGUAGES = ["typescript"]
# Every language there is code of: its key, its name, the ending of its files.
LANGS = [("rust", "Rust", "rs"), ("typescript", "TypeScript", "ts"), ("go", "Go", "go"), ("python", "Python", "py"), ("c", "C", "c")]

def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()
def write(path, text):
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)
# The essays by subject (owner, 2026-12-31): a drop-down each in the menu,
# a heading each on the essays' page, which is written here and is no file.
# A subject has three essays or more; one past seven or so is split.
ESSAYS = [("Correctness", ['essays/does-it-work.md', 'essays/prod-is-untested.md', 'essays/safe-database-unsafe-server.md', 'essays/determinism.md', 'essays/check-it-again.md']),
          ("Clear code", ['essays/hidden-control-flow.md', 'essays/implicit-code.md', 'essays/explicitness-is-about-control.md']),
          ("The client", ['essays/two-copies-of-the-truth.md', 'essays/client-state-sucks.md', 'essays/the-best-ui-developer.md']),
          ("Philosophy", ['essays/the-linux-way.md', 'essays/primitives.md', 'essays/responsibility.md', 'essays/agents-should-decide-less.md', 'essays/your-software-is-guessing.md'])]
ESSAYS_PAGE = "essays.md"
GROUPS = [("Fast track", ['01-why-kissly.md', '02-actions.md', 'the-page.md', '03-constraints.md', '04-any-language.md', '05-a-bug-played-back.md', '06-fast-and-checked.md', '07-what-kissly-promises.md']),
          ("Deep dive", ['08-software-that-cant-fail.md', '09-testing.md', '10-workers.md', 'small-workers.md', '11-crons.md', 'the-database.md', '12-limits.md', '13-dev-tools-and-the-cli.md', '14-credits.md']),
          ("Recipes", ['recipes/one-source-of-truth.md', 'recipes/chaining-actions.md', 'recipes/ask-dont-trust.md', 'recipes/keep-old-promises.md']),
          ("Essays", [ESSAYS_PAGE] + [f for _, fs in ESSAYS for f in fs]),
          # Written from the code, not by hand: see the top of this file.
          ("Reference", ['reference-cli.md', 'reference-limits.md'])]
SECTIONS = [f for _, fs in GROUPS for f in fs]
# The pages that show no code of one language: the same in every language, so
# kept once, at /docs/<page>. The build refuses a page on the wrong side.
# Moving a page over the line moves its address: redirect the old one.
SHARED = {'01-why-kissly.md', '04-any-language.md', '06-fast-and-checked.md', '07-what-kissly-promises.md', 'the-database.md', '14-credits.md',
          ESSAYS_PAGE, *[f for _, fs in ESSAYS for f in fs], *dict(GROUPS)["Reference"]}

def section_id(f):
    return re.sub(r"^\d+-|\.md$", "", os.path.basename(f))
def address(f, lang):
    return f"/docs/{section_id(f)}" if f in SHARED else f"/{lang}/docs/{section_id(f)}"
def lang_name(lang):
    return {k: label for k, label, _ in LANGS}[lang]

# Every essay is signed (owner, 2026-12-31): here, so that a new one is too.
ESSAY_AUTHOR = "Alan Marks"
def signed(f, text, name, source):
    # The name comes after the essay's last word, and before its sources.
    if not f.startswith("essays/"):
        return text
    at = text.find(source)
    return text + name if at < 0 else text[:at] + name + text[at:]

def code_css():
    return (HtmlFormatter(style="friendly").get_style_defs(".codehilite") + "\n@media (prefers-color-scheme: dark){" + HtmlFormatter(style="github-dark").get_style_defs(".codehilite") + "}")
PILLS = {"// match POST /todos": "Generates the URL for this route", "// match DELETE /todos/:id": "Generates the URL for this route"}
def pills(h, seen):
    # each label shows once, on its first line in a language's docs
    for code, label in PILLS.items():
        tag = f'<span class="c1">{code}</span>'
        if label not in seen and tag in h:
            h = h.replace(tag, f'<span class="c1 pill" data-pill="{html.escape(label)}">{code}</span>', 1)
            seen.add(label)
    return h

CODE = re.compile(r"<!--CODE (\w+)-->")
FENCE = re.compile(r"^```(\w+)$", re.M)

class Docs:
    """One language's docs: its pages' Markdown, with that language's code."""
    def __init__(self, site, guide, lang):
        self.here, self.guide, self.lang = os.path.join(site, "docs"), guide, lang
        self.mds = {f: self.source_read(f) for f in SECTIONS}
        self.titles = {f: md.splitlines()[0][2:] for f, md in self.mds.items()}
        self.addresses = {section_id(f): address(f, lang) for f in SECTIONS}
        if len(self.addresses) != len(SECTIONS):
            raise SystemExit("two pages have one name, so one address")
    def snippet_path(self, name, ending, lang):
        return os.path.join(self.here, "snippets", name, f"{lang}.{ending}")
    def snippet(self, m):
        # The language's own file: code; .txt, what a command prints; .html,
        # markup that is put in as it is.
        ending = {k: e for k, _, e in LANGS}[self.lang]
        for end, fence in ((ending, self.lang), ("txt", "text"), ("html", None)):
            path = self.snippet_path(m.group(1), end, self.lang)
            if os.path.exists(path):
                text = read(path).rstrip("\n")
                return text if fence is None else f"```{fence}\n{text}\n```"
        raise SystemExit(f"site/docs/snippets/{m.group(1)}/{self.lang}.{ending} is missing (or .txt, or .html)")
    def source_read(self, f):
        if f == ESSAYS_PAGE:
            return self.essays_page()
        own = os.path.join(self.here, self.lang, f)
        text = read(own if os.path.exists(own) else os.path.join(self.guide if f.startswith("reference-") else self.here, f)).strip() + "\n"
        # The languages whose code is in the page itself.
        fences = {k for k, _, e in LANGS for fence in FENCE.findall(text) if fence in (k, e)}
        for other in sorted(fences - {self.lang}):
            raise SystemExit(f"{f} shows {lang_name(other)}: {lang_name(self.lang)} needs its own, site/docs/{self.lang}/{f}")
        if (f in SHARED) == bool(fences or CODE.search(text)):
            raise SystemExit(f"{f}: a page is in SHARED when it shows no code of one language, and only then")
        return CODE.sub(self.snippet, text)
    def essays_page(self):
        lines = ["# Essays"]
        for subject, fs in ESSAYS:
            lines += ["", f"## {subject}", ""]
            lines += [f"- [{self.source_read(e).splitlines()[0][2:]}](#{section_id(e)})" for e in fs]
        return "\n".join(lines) + "\n"

    def section(self, f, seen):
        """A page's text. A chapter names another page as `#name`."""
        def link(m):
            if m.group(1) not in self.addresses:
                raise SystemExit(f"{f}: no page is named #{m.group(1)}")
            return f'<a href="{self.addresses[m.group(1)]}"'
        body = markdown.markdown(self.mds[f], extensions=["tables", "fenced_code", "codehilite", "admonition"], extension_configs={"codehilite": {"guess_lang": False}})
        body = signed(f, body, f'<p class="signed">{ESSAY_AUTHOR}</p>', "<p>Source: ")
        body = re.sub(r'<a href="#([^"]*)"', link, body)
        body = re.sub(r"<!--LANGS (\w+)-->", self.langs, body)
        return f'<section id="{section_id(f)}">{pills(body, seen)}</section>'
    def langs(self, m):
        # The one action in every language, on the page about that.
        opts = "".join(f'<option value="{k}">{label}</option>' for k, label, _ in LANGS)
        blocks = "".join(
            f'<div class="lang-code" data-lang="{k}"{"" if i == 0 else " hidden"}>'
            + highlight(read(self.snippet_path(m.group(1), ext, k)).expandtabs(4), get_lexer_by_name(k), HtmlFormatter(cssclass="codehilite"))
            + "</div>" for i, (k, _, ext) in enumerate(LANGS))
        return f'<div class="lang-pick"><label>Language <select class="lang-select">{opts}</select></label>{blocks}</div>'
    def langs_md(self, m):
        return "\n\n".join(f"**{label}**\n\n```{k}\n" + read(self.snippet_path(m.group(1), ext, k)).rstrip() + "\n```" for k, label, ext in LANGS)

    def link(self, f, shown=None):
        here = ' aria-current="page"' if f == shown else ""
        return f'<a href="{address(f, self.lang)}"{here}>{html.escape(self.titles[f])}</a>'
    def nav(self, shown, ids=False):
        # With `ids`, the page that lists them all: an address of the docs
        # from before, when they were one page, names its text there.
        def item(f):
            return f'<li id="{section_id(f)}">{self.link(f)}</li>' if ids else f"<li>{self.link(f, shown)}</li>"
        def items(fs):
            return "<ol>" + "".join(item(f) for f in fs) + "</ol>"
        essays_id = f' id="{section_id(ESSAYS_PAGE)}"' if ids else ""
        out = ""
        for g, fs in GROUPS:
            if g == "Essays":
                out += f'<p{essays_id}>{self.link(ESSAYS_PAGE, shown)}</p>'
                out += "".join(f'<details{" open" if shown in es or ids else ""}><summary>{html.escape(subject)}</summary>{items(es)}</details>' for subject, es in ESSAYS)
            else:
                out += f"<p>{html.escape(g)}</p>" + items(fs)
        return out
    def pager(self, f):
        i = SECTIONS.index(f)
        def to(name, word, j):
            return f'<a class="{name}" href="{address(SECTIONS[j], self.lang)}"><span>{word}</span>{html.escape(self.titles[SECTIONS[j]])}</a>'
        return (to("prev", "Previous", i - 1) if i > 0 else "") + (to("next", "Next", i + 1) if i + 1 < len(SECTIONS) else "")

    def markdown_whole(self):
        return re.sub(r"<!--LANGS (\w+)-->", self.langs_md,
            "# Kissly docs\n\n" + "\n".join(signed(f, demote(md) + "\n", f"*{ESSAY_AUTHOR}*\n\n", "Source: ").rstrip() + "\n" for f, md in self.mds.items()))

def demote(md):
    # one '# Title' per Markdown file (repo tidy rule): pages become '## ...'
    out, fenced = [], False
    for line in md.splitlines():
        if line.startswith("```"):
            fenced = not fenced
        out.append("#" + line if not fenced and line.startswith("#") else line)
    return "\n".join(out) + "\n"

def redirects(lang, opening):
    """`/`, to the language it opens on, and the addresses of before the
    languages, to the first. 302, not for ever: a browser remembers a 301. It
    keeps the address's `#` part over a redirect."""
    docs = f"/{lang}/docs"
    pairs = [("/", f"/{opening}"), ("/index.html", f"/{opening}"),
             ("/docs", docs), ("/docs/", docs), ("/docs/index.html", docs),
             ("/docs/kissly-docs.md", f"{docs}/kissly-docs.md"), ("/docs/llms.txt", f"{docs}/llms.txt")]
    # The guide in every project links a recipe so.
    pairs += [(f"/docs/recipes/{section_id(f)}", address(f, lang)) for f in dict(GROUPS)["Recipes"]]
    return "".join(f"{old} {new} 302\n" for old, new in pairs)

NOT_FOUND = "# Not found\n\nThere is no page at this address. The menu has every page.\n"

def build(site, guide, out, languages, opening):
    """Writes the site of `languages` to `out`, which it makes again whole."""
    if opening not in languages:
        raise SystemExit(f"`/` opens on {opening}, which is not published: {', '.join(languages)}")
    landing_dir = os.path.join(site, "landing")
    first = languages[0]
    docs = {lang: Docs(site, guide, lang) for lang in languages}
    template = read(os.path.join(site, "docs", "template.html")).replace("{{CODECSS}}", code_css())
    def page(d, title, links, sections, pager, shared):
        # The reader's choice of a language, once there is one to make.
        pick = "" if len(languages) == 1 else '<select id="language" aria-label="Language">' + "".join(
            f'<option value="{k}"{" selected" if k == d.lang else ""}>{lang_name(k)}</option>' for k in languages) + "</select>"
        parts = {"LANGUAGE": d.lang, "SHARED": " data-shared" if shared else "", "PICK": pick, "TITLE": html.escape(title),
                 "HOME": f"/{d.lang}", "DOCS": address(SECTIONS[0], d.lang), "MARKDOWN": f"/{d.lang}/docs/kissly-docs.md",
                 "LINKS": links, "PAGER": pager, "SECTIONS": sections}
        return re.sub(r"\{\{([A-Z]+)\}\}", lambda m: parts[m.group(1)], template)

    # Built whole each time, so a file whose source has gone does not stay.
    if os.path.islink(out):
        raise SystemExit(f"{out} is a link: not removed, nothing built")
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(os.path.join(out, "docs"))
    landing = sorted(os.listdir(landing_dir))
    if "index.html" not in landing:
        raise SystemExit("site/landing/index.html is missing")
    for name in landing:
        if name in {"docs", "install", "404.html", "_redirects", "_headers"} or not os.path.isfile(os.path.join(landing_dir, name)):
            raise SystemExit(f"site/landing/{name}: only files, and not one the build writes")
        if name != "index.html":
            shutil.copyfile(os.path.join(landing_dir, name), os.path.join(out, name))
    for lang, d in docs.items():
        os.makedirs(os.path.join(out, lang, "docs"))
        home = CODE.sub(d.snippet, read(os.path.join(landing_dir, "index.html")))
        write(os.path.join(out, f"{lang}.html"), home.replace("{{LANGUAGE}}", lang).replace("{{DOCS}}", address(SECTIONS[0], lang)))
        contents = f'<section id="contents"><h1>Kissly docs</h1>{d.nav(None, ids=True)}</section>'
        write(os.path.join(out, lang, "docs.html"), page(d, "Kissly docs", d.nav(None), contents, "", False))
        seen = set()
        for f in SECTIONS:
            if f not in SHARED or lang == first:
                text = page(d, f"{d.titles[f]} · Kissly docs", d.nav(f), d.section(f, seen), d.pager(f), f in SHARED)
                write(os.path.join(out, address(f, lang)[1:] + ".html"), text)
        write(os.path.join(out, lang, "docs", "kissly-docs.md"), d.markdown_whole())
        write(os.path.join(out, lang, "docs", "llms.txt"), "# Kissly docs\n\n- [Kissly docs](kissly-docs.md): " + ", ".join(d.titles.values()) + "\n")
    d = docs[first]
    write(os.path.join(out, "404.html"), page(d, "Not found · Kissly docs", d.nav(None), f"<section>{markdown.markdown(NOT_FOUND)}</section>", "", True))
    write(os.path.join(out, "_redirects"), redirects(first, opening))
    install = os.path.join(site, "install.sh")
    if os.path.exists(install):
        script = read(install)
        # The file of a release, not the one a release is made from.
        if not script.startswith("#!/bin/sh\n") or re.search(r"^\w+=@", script, re.M):
            raise SystemExit("site/install.sh is not a release's: gh release download <tag> -p install.sh")
        write(os.path.join(out, "install"), script)
        # A browser shows it, for whoever reads it first: a name without an
        # ending is downloaded otherwise.
        write(os.path.join(out, "_headers"),
            "/install\n  Content-Type: text/plain; charset=utf-8\n")
    print("built", os.path.relpath(out), "in", ", ".join(languages) + ":", len(SECTIONS), "pages of docs,", len(SHARED), "of them shared")

if __name__ == "__main__":
    build(SITE, GUIDE, os.path.join(SITE, "out"), LANGUAGES, LANGUAGE_OPENING)
