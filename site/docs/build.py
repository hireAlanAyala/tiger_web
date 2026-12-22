"""Builds the Kissly docs page from the approved sections, in order:
out/index.html, out/kissly-docs.md (the same sections as Markdown) and
out/llms.txt. Run: python3 build.py (needs the `markdown` package)."""
import html, os, re
import markdown

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "out")
GROUPS = [("Fast track", ['01-why-kissly.md', '02-operations.md', '03-constraints.md', '04-any-language.md', '05-a-bug-played-back.md', '06-fast-and-checked.md', '07-what-kissly-promises.md']),
          ("Deep dive", ['08-software-that-cant-fail.md', '09-testing.md', '10-workers.md', '11-crons.md', '12-limits.md', '13-dev-tools-and-the-cli.md', '14-credits.md']),
          ("Essays", ['essays/determinism.md'])]
SECTIONS = [f for _, fs in GROUPS for f in fs]

mds = [open(os.path.join(HERE, f)).read().strip() + "\n" for f in SECTIONS]
parts, links = [], []
for f, md in zip(SECTIONS, mds):
    sid = re.sub(r"^\d+-|\.md$", "", os.path.basename(f))
    title = md.splitlines()[0][2:]
    links.append(f'<li><a href="#{sid}">{html.escape(title)}</a></li>')
    parts.append(f'<section id="{sid}" data-title="{html.escape(title)}">{markdown.markdown(md, extensions=["tables", "fenced_code", "codehilite", "admonition"], extension_configs={"codehilite": {"guess_lang": False}})}</section>')

from pygments.formatters import HtmlFormatter
css = (HtmlFormatter(style="friendly").get_style_defs(".codehilite") + "\n@media (prefers-color-scheme: dark){" + HtmlFormatter(style="github-dark").get_style_defs(".codehilite") + "}")
PILLS = {"// match POST /todos": "Generates the URL for this route", "// match DELETE /todos/:id": "Generates the URL for this route"}
_seen = set()
def pills(h):
    # each label shows once, on its first line in the whole docs
    for code, label in PILLS.items():
        tag = f'<span class="c1">{code}</span>'
        if label not in _seen and tag in h:
            h = h.replace(tag, f'<span class="c1 pill" data-pill="{html.escape(label)}">{code}</span>', 1)
            _seen.add(label)
    return h
from pygments import highlight
from pygments.lexers import get_lexer_by_name
LANGS = [("rust", "Rust", "rs"), ("typescript", "TypeScript", "ts"), ("go", "Go", "go"), ("python", "Python", "py"), ("c", "C", "c")]
def langs(m):
    name = m.group(1)
    opts = "".join(f'<option value="{k}">{label}</option>' for k, label, _ in LANGS)
    blocks = "".join(
        f'<div class="lang-code" data-lang="{k}"{"" if i == 0 else " hidden"}>'
        + highlight(open(os.path.join(HERE, "snippets", name, f"{k}.{ext}")).read().expandtabs(4), get_lexer_by_name(k), HtmlFormatter(cssclass="codehilite"))
        + "</div>" for i, (k, _, ext) in enumerate(LANGS))
    return f'<div class="lang-pick"><label>Language <select class="lang-select">{opts}</select></label>{blocks}</div>'
parts = [re.sub(r"<!--LANGS (\w+)-->", langs, p) for p in parts]
parts = [pills(p) for p in parts]
nav = ""
for g, fs in GROUPS:
    nav += f'<p>{html.escape(g)}</p><ol>' + "".join(links[SECTIONS.index(f)] for f in fs) + '</ol>'
page = (open(os.path.join(HERE, "template.html")).read()
        .replace("{{LINKS}}", nav)
        .replace("{{SECTIONS}}", "\n".join(parts))
        .replace("{{CODECSS}}", css))
os.makedirs(OUT, exist_ok=True)
open(os.path.join(OUT, "index.html"), "w").write(page)
def demote(md):
    # one '# Title' per Markdown file (repo tidy rule): pages become '## ...'
    out, fenced = [], False
    for line in md.splitlines():
        if line.startswith("```"):
            fenced = not fenced
        out.append("#" + line if not fenced and line.startswith("#") else line)
    return "\n".join(out) + "\n"
def langs_md(m):
    name = m.group(1)
    return "\n\n".join(f"**{label}**\n\n```{k}\n" + open(os.path.join(HERE, "snippets", name, f"{k}.{ext}")).read().rstrip() + "\n```" for k, label, ext in LANGS)
open(os.path.join(OUT, "kissly-docs.md"), "w").write(re.sub(r"<!--LANGS (\w+)-->", langs_md,
    "# Kissly docs\n\n" + "\n".join(demote(md) for md in mds)))
open(os.path.join(OUT, "llms.txt"), "w").write(
    "# Kissly docs\n\n- [Kissly docs](kissly-docs.md): " +
    ", ".join(md.splitlines()[0][2:] for md in mds) + "\n")
print("built", len(mds), "sections")
