#!/usr/bin/env python3
"""Build all-exercises.qmd, the "All exercises" appendix.

It lists every chapter exercise page (chapters/*-exercise.qmd) in book order,
grouped by unit, with the exercise's title, its chapter, a one-line
description, and the student .Rmd download. It only links to the exercise
pages; the exercises themselves stay next to their chapters. Answer keys are
never linked (they are not in this repository).

Everything comes from the exercise pages and _quarto-site.yml, so after you
add, rename, or reorder an exercise, run this from the repository root:

    python3 scripts/make-exercises-index.py

and commit the new all-exercises.qmd.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
PUBLIC = "https://daveparr.com/intro-spatial-data-science"

# The quiz note is hidden in the quiz-free textbook (daveparr.com and the PDF).
HEADER = """\
# All exercises {.unnumbered}

<!-- Made by scripts/make-exercises-index.py. Edit that script (or the
exercise pages) and rerun it instead of editing this file by hand. -->

Every chapter exercise in the book, in the order you meet them. Each one sits right after its chapter[, before the chapter quiz]{.content-hidden when-profile="textbook"}, and each takes about an hour. Open the exercise page for the instructions (Purpose, Task, and Criteria for success), then download the `.Rmd` file and work through it in RStudio.

Chapters MISSING have no exercise.
"""


def unit_title(path):
    text = (ROOT / path).read_text(encoding="utf-8")
    return re.search(r'^title:\s*"(.+)"', text, re.M).group(1)


def exercise_info(path):
    text = (ROOT / path).read_text(encoding="utf-8")
    subtitle = re.search(r"^\*\*(.+)\*\*\s*$", text, re.M).group(1)
    # Drops the sentence's period but keeps a question mark
    # ("What Is Geographic Data?").
    m = re.search(r"goes with \*\*Chapter (\d+), (.+?)\.?\*\*", text)
    rmd = re.search(r"\(\.\./exercises/([\w-]+\.Rmd)\)", text).group(1)
    know = re.search(r"\*\*Knowledge you'll gain\.\*\* (.+)", text).group(1).strip()
    return dict(path=path, subtitle=subtitle, number=int(m.group(1)),
                chapter=m.group(2), rmd=rmd, know=know)


def book_order():
    """[(unit file, [chapter files])] from the full site's chapter list."""
    units = []
    for line in (ROOT / "_quarto-site.yml").read_text(encoding="utf-8").splitlines():
        m = re.match(r"\s*- part: (units/unit-\d+\.qmd)", line)
        if m:
            units.append((m.group(1), []))
            continue
        m = re.match(r"\s*- (chapters/\S+\.qmd)", line)
        if m and units:
            units[-1][1].append(m.group(1))
    return units


def main():
    units = book_order()
    chapters = [f for _, files in units for f in files
                if not f.endswith(("-exercise.qmd", "-quiz.qmd"))]
    has_exercise = {f.replace("-exercise.qmd", ".qmd")
                    for _, files in units for f in files if f.endswith("-exercise.qmd")}
    missing = [str(i + 1) for i, f in enumerate(chapters) if f not in has_exercise]
    missing_text = ", ".join(missing[:-1]) + ", and " + missing[-1]

    out = [HEADER.replace("MISSING", missing_text)]
    count = 0
    for unit, files in units:
        exercises = [exercise_info(f) for f in files if f.endswith("-exercise.qmd")]
        if not exercises:
            continue
        out.append(f"\n## {unit_title(unit)} {{.unnumbered}}\n")
        for e in exercises:
            count += 1
            out.append(
                f"\n**[{e['subtitle']}]({e['path']})**  \n"
                f"*Chapter {e['number']}, {e['chapter']}*  \n"
                f"{e['know']}  \n"
                f"[[Download {e['rmd']}](exercises/{e['rmd']}){{download=\"{e['rmd']}\"}}]"
                f"{{.content-visible when-format=\"html\"}}"
                f"[Download: <{PUBLIC}/exercises/{e['rmd']}>]"
                f"{{.content-visible when-format=\"pdf\"}}\n")

    (ROOT / "all-exercises.qmd").write_text("".join(out), encoding="utf-8")
    print(f"Wrote all-exercises.qmd: {count} exercises; "
          f"chapters {missing_text} have none")


if __name__ == "__main__":
    main()
