#!/usr/bin/env python3
"""Build reading-times.yml: the estimated reading time of each numbered chapter.

filters/reading-time.lua shows the time at the top of each chapter page
("About 35 minutes to read"). Quiz pages, exercise pages, unit pages and the
course pages get no line, because they are not in this file.

The estimate is for an intro undergrad reading the chapter page once and
running each live code box once. It does not include the chapter quiz, the
exercise, or the Further reading list. It adds up:

  * prose (headings, callouts, lists, table cells, captions): 200 words/min
  * every line of code, live or static: 5 seconds
  * every live code box ({webr-r}), on top of its lines: 45 seconds to run it
  * every figure, map or diagram: 30 seconds
  * every table, on top of its words: 30 seconds
  * every display equation ($$ ... $$): 30 seconds
  * every Check-your-understanding question (mcq/fitb/torf): 30 seconds

and rounds to the nearest 5 minutes. Anything inside a collapsed callout
(collapse="true", such as the example dashboards in Chapter 23) is treated as
optional and left out.

The chapters come from the unit parts of _quarto-site.yml, so after you add,
rename or substantially edit a chapter, run this from the repository root:

    python3 scripts/make-reading-times.py

and commit the new reading-times.yml.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent

WPM = 200
SEC_PER_CODE_LINE = 5
SEC_PER_LIVE_BOX = 45
SEC_PER_FIGURE = 30
SEC_PER_TABLE = 30
SEC_PER_EQUATION = 30
SEC_PER_QUESTION = 30

WORD = re.compile(r"[A-Za-z0-9][\w'’.-]*")


def chapter_files():
    """Numbered chapters in book order: chapters/*.qmd, minus quizzes and exercises."""
    files = []
    for line in (ROOT / "_quarto-site.yml").read_text().splitlines():
        m = re.match(r"\s*-\s*(chapters/[\w-]+\.qmd)\s*$", line)
        if m and not re.search(r"-(quiz|exercise)\.qmd$", m.group(1)):
            files.append(m.group(1))
    return files


def count(path):
    text = path.read_text()
    body = text.split("---", 2)[2] if text.startswith("---") else text
    c = dict(words=0, live=0, code_lines=0, figures=0, tables=0,
             equations=0, questions=0)
    fence = None          # (kind, chunk lines, fence length) while in a code block
    in_math = False
    divs = []             # one entry per open ::: div: is it a collapsed callout?
    section = ""
    for line in body.split("\n"):
        s = line.strip()
        optional = any(divs)
        if fence is not None:
            kind, buf, n = fence
            if re.match(r"^`{%d,}\s*$" % n, s):
                opts = " ".join(l for l in buf if l.strip().startswith("#|"))
                lines = sum(1 for l in buf if l.strip() and not l.strip().startswith("#|"))
                if optional or "include: false" in opts or "setup-webex" in opts:
                    pass
                elif kind == "mermaid":
                    c["figures"] += 1
                else:
                    c["code_lines"] += lines
                    if kind == "webr-r":
                        c["live"] += 1
                    elif "label: fig-" in opts or "fig-cap" in opts:
                        c["figures"] += 1
                fence = None
            else:
                buf.append(line)
            continue
        m = re.match(r"^(`{3,})\s*\{*\s*([A-Za-z-]*)", s)
        if m:
            fence = (m.group(2).lower(), [], len(m.group(1)))
            continue
        if s.startswith(":::"):
            if "{" in s:
                divs.append('collapse="true"' in s)
            elif divs:
                divs.pop()
            continue
        if in_math:
            if "$$" in s:
                in_math = False
            continue
        if s.startswith("$$"):
            if not optional:
                c["equations"] += 1
            in_math = "$$" not in s[2:]
            continue
        if s.startswith("## "):
            section = s
        if optional or section.startswith("## Further reading"):
            continue
        if re.match(r"^\|[\s:|-]+\|?$", s):
            c["tables"] += 1
        c["questions"] += len(re.findall(r"`r\s+(?:mcq|fitb|torf|longmcq)\(", s))
        s = re.sub(r"`r [^`]*`", " ", s)
        c["figures"] += s.count("![")
        s = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", s)
        s = re.sub(r"\]\([^)]*\)", "]", s)
        s = re.sub(r"\{[#.][^}]*\}", " ", s)
        s = re.sub(r"\{\{<[^>]*>\}\}", " ", s)
        s = re.sub(r"<!--.*?-->|<[^>]+>", " ", s)
        s = re.sub(r"\$[^$]+\$", " x ", s)
        c["words"] += len(WORD.findall(s))
    return c


def minutes(c):
    seconds = (c["words"] / WPM * 60
               + c["code_lines"] * SEC_PER_CODE_LINE
               + c["live"] * SEC_PER_LIVE_BOX
               + c["figures"] * SEC_PER_FIGURE
               + c["tables"] * SEC_PER_TABLE
               + c["equations"] * SEC_PER_EQUATION
               + c["questions"] * SEC_PER_QUESTION)
    return max(5, 5 * round(seconds / 60 / 5))


def main():
    out = [
        "# Estimated reading time of each numbered chapter, in minutes.",
        "# Made by scripts/make-reading-times.py; rerun it instead of editing",
        "# by hand. filters/reading-time.lua shows these at the top of each",
        "# chapter page.",
    ]
    for i, f in enumerate(chapter_files(), 1):
        c = count(ROOT / f)
        stem = pathlib.Path(f).stem
        out.append(f"{stem}: {minutes(c)}  # Ch {i}: {c['words']} words, "
                   f"{c['code_lines']} code lines ({c['live']} live boxes), "
                   f"{c['figures']} figures, {c['tables']} tables")
    (ROOT / "reading-times.yml").write_text("\n".join(out) + "\n")
    print("\n".join(out[4:]))


if __name__ == "__main__":
    main()
