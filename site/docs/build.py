"""Builds the Kissly docs page from the approved sections, in order:
out/index.html, out/kissly-docs.md (the same sections as Markdown) and
out/llms.txt. Run: python3 build.py (needs the `markdown` package)."""
import html, os, re
import markdown

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "out")
SECTIONS = ['01-why-kissly.md', '02-operations.md', '03-constraints.md', '04-why-side-effects-spread.md', '05-a-bug-played-back.md', '06-software-that-cant-fail.md', '07-limits.md', '08-dev-tools.md', '09-what-kissly-promises.md']

mds = [open(os.path.join(HERE, f)).read().strip() + "\n" for f in SECTIONS]
parts, links = [], []
for f, md in zip(SECTIONS, mds):
    sid = re.sub(r"^\d+-|\.md$", "", f)
    title = md.splitlines()[0][2:]
    links.append(f'<li><a href="#{sid}">{html.escape(title)}</a></li>')
    parts.append(f'<section id="{sid}" data-title="{html.escape(title)}">{markdown.markdown(md, extensions=["fenced_code", "codehilite", "admonition"], extension_configs={"codehilite": {"guess_lang": False}})}</section>')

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
parts = [pills(p) for p in parts]
page = (open(os.path.join(HERE, "template.html")).read()
        .replace("{{LINKS}}", "".join(links))
        .replace("{{SECTIONS}}", "\n".join(parts))
        .replace("{{CODECSS}}", css))
os.makedirs(OUT, exist_ok=True)
open(os.path.join(OUT, "index.html"), "w").write(page)
open(os.path.join(OUT, "kissly-docs.md"), "w").write("\n".join(mds))
open(os.path.join(OUT, "llms.txt"), "w").write(
    "# Kissly docs\n\n- [Kissly docs](kissly-docs.md): " +
    ", ".join(md.splitlines()[0][2:] for md in mds) + "\n")
print("built", len(mds), "sections")
