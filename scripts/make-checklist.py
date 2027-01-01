#!/usr/bin/env python3
"""Build the student Semester Checklist page and its Word/PDF downloads.

    python3 scripts/make-checklist.py

Reads  data/schedule-spring-2027.json   (readings, exercises, exams,
                                          project milestones, presentations)
       data/checklist-spring-2027.json  (setup, quad, learning-experiment
                                          and other course tasks)
       reading-times.yml                (minutes per chapter)
Writes checklist.qmd                              (Course > Checklist page)
       downloads/geog215-spring-2027-checklist.docx (needs python-docx)
       downloads/geog215-spring-2027-checklist.pdf  (needs LibreOffice)

Everything is generated: when a date changes, edit the JSON (and rerun
scripts/make-schedule.py too), then run this script and commit the outputs.
The Cloudflare build does not run it. Run it from the repository root.

The page's checkboxes are saved in the student's own browser
(localStorage, key sds-checklist-<term>), so nothing is sent to the
server. Each task has a stable id made from its date and text, so a ticked
task stays ticked after the page is regenerated unless its text changes.
"""
import datetime as dt
import hashlib
import html
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCHED = json.loads((ROOT / "data" / "schedule-spring-2027.json").read_text())
EXTRA = json.loads((ROOT / "data" / "checklist-spring-2027.json").read_text())
PAGE = ROOT / "checklist.qmd"
OUT = ROOT / "downloads"
BASENAME = "geog215-spring-2027-checklist"
SITE = "https://geog215.org"
YEAR = SCHED["year"]
TERM = SCHED["term"]
STORE_KEY = "sds-checklist-" + re.sub(r"\W+", "-", TERM.lower())

MONTHS = {m: i for i, m in enumerate(
    "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(), 1)}


def parse_day(s):
    m = re.match(r"\w{3} (\w{3}) (\d{1,2})", s.strip())
    if not m:
        raise ValueError(f"can't read date {s!r}")
    return dt.date(YEAR, MONTHS[m.group(1)], int(m.group(2)))


def short(d):
    return f"{d:%a} {d:%b} {d.day}"


# ------------------------------------------------ chapters and read times
chapter_files = []
for line in (ROOT / "_quarto-site.yml").read_text().splitlines():
    m = re.match(r"\s*- (chapters/[\w-]+\.qmd)\s*$", line)
    if m and not re.search(r"-(quiz|exercise)\.qmd$", m.group(1)):
        chapter_files.append(m.group(1))
CHAPTER = {i: f for i, f in enumerate(chapter_files, 1)}
MINUTES = {}
for line in (ROOT / "reading-times.yml").read_text().splitlines():
    m = re.match(r"([\w-]+):\s*(\d+)", line)
    if m:
        MINUTES[m.group(1)] = int(m.group(2))


def chapter_minutes(n):
    return MINUTES.get(Path(CHAPTER[n]).stem) if n in CHAPTER else None


def html_link(qmd):
    return qmd.replace(".qmd", ".html")


# Category: (label on the page, filter group)
CATS = {
    "setup": "Setup",
    "course": "Course",
    "read": "Reading",
    "exercise": "Exercise",
    "project": "Project",
    "present": "Presentation",
    "exam": "Exam",
    "quad": "Quad",
    "experiment": "Experiment",
}
# Order of tasks on the same day: setup first, then things due before
# class, then things due after class.
CAT_ORDER = ["setup", "course", "read", "exam", "present", "project",
             "exercise", "quad", "experiment"]

tasks = []


def add(day, cat, text, detail="", link="", time="", order=None):
    tasks.append(dict(day=day, cat=cat, text=text, detail=detail,
                      link=link, time=time,
                      order=CAT_ORDER.index(cat) if order is None else order))


# ------------------------------------------------ tasks from the schedule
exams = {parse_day(e["day"]): e for e in SCHED["exams"]}
ex_ext = {e["name"]: e["extension"] for e in SCHED["exercises"]}
# Schedule days list "Graphs", the exercise table "Graphs (ggplot2)": match both.
ex_ext.update({re.sub(r"\s*\(.*\)$", "", k): v for k, v in list(ex_ext.items())})
final = SCHED["final_slot"]
final_day = parse_day(final["day"])
unit_quiz = {i: f"units/unit-{i}-quiz.html" for i in range(1, 7)
             if (ROOT / f"units/unit-{i}-quiz.qmd").exists()}

# Project kickoffs (from the milestone strings)
for i, p in enumerate(SCHED["projects"], 1):
    m = re.search(r"Kickoff (\w{3} \w{3} \d{1,2})", p["milestones"])
    if m:
        title = re.sub(r"^P\d ", "", p["project"])
        add(parse_day(m.group(1)), "project",
            f"Project {i} kickoff: {title}",
            f"In class. Read the Project {i} sheet and note every milestone date. "
            f"Draws on {p['draws_on']}.")

week_of = {}       # date -> index of the week it belongs to
weeks = []         # (title, anchor) in order
for wi, w in enumerate(SCHED["weeks"]):
    title = w["title"]
    anchor = "week-" + str(wi + 1)
    mm = re.match(r"Week (\d+)", title)
    if mm:
        anchor = f"week-{mm.group(1)}"
    elif "Spring Break" in title:
        anchor = "spring-break"
    elif "Final exam slot" in title:
        anchor = "final-slot"
    elif "Final exam period" in title:
        anchor = "final-period"
    weeks.append((title, anchor, w))

for wi, (title, anchor, w) in enumerate(weeks):
    for c in w.get("classes", []):
        day = parse_day(c["day"])
        week_of[day] = wi
        # Reading
        read = c.get("read", "")
        for r in [x.strip() for x in read.split(";") if x.strip()]:
            m = re.match(r"Ch (\d+) (.+?)(?:\s*\((.+)\))?$", r)
            if not m:
                add(day, "read", f"Read: {r}")
                continue
            n, name, note = int(m.group(1)), m.group(2), m.group(3)
            mins = chapter_minutes(n)
            detail = (f"About {mins} minutes. " if mins else "")
            detail += (note[0].upper() + note[1:] + ". ") if note else "Read it before class. "
            detail += "Then try the chapter quiz to check yourself."
            add(day, "read", f"Read Chapter {n}: {name}", detail,
                html_link(CHAPTER.get(n, "")), time="before class",
                )
            tasks[-1]["minutes"] = mins
        # Exam
        if day in exams:
            e = exams[day]
            unit = re.match(r"Unit (\d+)", e["covers"])
            q = unit_quiz.get(int(unit.group(1))) if unit else None
            add(day, "exam", f"{e['exam']} in class ({e['covers']})",
                "30 minutes, at the start of class. "
                + (f"Practice with the Unit {unit.group(1)} quiz and the chapter quizzes."
                   if unit else ""), q or "", time="in class")
        # Presentation sessions
        ic = c.get("in_class", "")
        m = re.match(r"PRESENTATION SESSION (\d)(?:, DAY (\d))?", ic)
        if m:
            n = int(m.group(1))
            if n == 2:
                add(day, "present", "Presentation Session 2: Project 2 map gallery walk",
                    "Every student presents: bring your printed map and pitch it to "
                    "classmates as they walk the gallery, then vote for the best map.",
                    time="in class")
            elif n < 4:
                part = f", day {m.group(2)} of 2" if m.group(2) else ""
                add(day, "present", f"Presentation Session {n}{part}: Project {n} talks",
                    f"Everyone comes. Half the quads present Project {n} over these two days. "
                    "If it is your quad's day, have your talk ready: one member is drawn "
                    "at random to present their own project.",
                    time="in class")
        # Due items
        for due in c.get("due", []):
            if "peer evaluation" in due.lower():
                continue  # listed with its details in the checklist JSON (tasks)
            m = re.match(r"Ex: (.+) \(Ch (\d+)\)$", due)
            if m:
                name, n = m.group(1), int(m.group(2))
                page = CHAPTER.get(n, "").replace(".qmd", "-exercise.qmd")
                ext = ex_ext.get(name, "")
                add(day, "exercise", f"Exercise due: {name} (Chapter {n})",
                    "About an hour. Turn it in on Canvas."
                    + (f" Free extension until {ext}, 5 pm." if ext else ""),
                    html_link(page) if (ROOT / page).exists() else "", time="5 pm")
                continue
            m = re.match(r"P(\d) Milestone (\d): (.+)$", due)
            if m:
                add(day, "project", f"Project {m.group(1)}, Milestone {m.group(2)}: {m.group(3)}",
                    "See the project sheet for what to turn in.", time="5 pm")
                continue
            m = re.match(r"PROJECT (\d) FINAL", due)
            if m and m.group(1) == "4":
                continue  # due 8 am; added with the final exam slot below
            if m:
                add(day, "project", f"Project {m.group(1)} final due",
                    "Turn in your .Rmd, knitted .html, and anything else the project sheet lists.",
                    time="5 pm")
                continue
            if due.lower().startswith("consent"):
                add(day, "course", "Consent form and course survey",
                    "On geog215.org after you sign in. The consent form explains what the site stores and why.",
                    "privacy.html", time="5 pm")
                continue
            add(day, "course", due, time="5 pm")

# Final exam slot (not a numbered class)
fw = next(i for i, (_, a, _) in enumerate(weeks) if a == "final-slot")
week_of[final_day] = fw
add(final_day, "project", "Project 4 final due (report, dashboard, and slides)",
    "Due at 8 am, at the start of the final exam slot.", time="8 am")
add(final_day, "present", "Presentation Session 4: every quad presents Project 4",
    "Wed Apr 28, 8 to 11 am (our final exam slot). No written final exam.",
    time="8–11 am")

# Extra tasks
for t in EXTRA["tasks"]:
    add(parse_day(t["day"]), t["cat"], t["text"], t.get("detail", ""),
        t.get("link", ""), t.get("time", ""), t.get("order"))

# Put every task in a week: the week of the nearest class day on or before it.
class_days = sorted(week_of)


def week_index(day):
    if day in week_of:
        return week_of[day]
    before = [d for d in class_days if d <= day]
    return week_of[before[-1]] if before else 0


for t in tasks:
    t["week"] = week_index(t["day"])
    key = f"{t['day']:%m%d}|{t['cat']}|{t['text']}"
    t["id"] = hashlib.sha1(key.encode()).hexdigest()[:10]
tasks.sort(key=lambda t: (t["day"], t["order"]))
ids = [t["id"] for t in tasks]
assert len(ids) == len(set(ids)), "two tasks share an id"

# ------------------------------------------------------------- the page
total_read = sum(t.get("minutes") or 0 for t in tasks)
n_ex = sum(t["cat"] == "exercise" for t in tasks)
esc = html.escape


def is_external(link):
    return link.startswith("http")


def li(t):
    d = t["day"]
    when = esc(short(d)) + (f' · {esc(t["time"])}' if t["time"] else "")
    text = esc(t["text"])
    if t["link"]:
        attrs = ' target="_blank" rel="noopener"' if is_external(t["link"]) else ""
        text = f'<a href="{esc(t["link"])}"{attrs}>{text}</a>'
    detail = f'<span class="ck-detail">{esc(t["detail"])}</span>' if t["detail"] else ""
    mins = f' data-min="{t["minutes"]}"' if t.get("minutes") else ""
    return (f'<li class="ck-item ck-{t["cat"]}" data-id="{t["id"]}" data-cat="{t["cat"]}" '
            f'data-date="{d.isoformat()}"{mins}>'
            f'<input type="checkbox" id="ck-{t["id"]}" aria-labelledby="ck-{t["id"]}-t">'
            f'<div class="ck-body"><span class="ck-when">{when}</span> '
            f'<span class="ck-tag">{CATS[t["cat"]]}</span>'
            f'<span class="ck-text" id="ck-{t["id"]}-t">{text}</span>{detail}</div></li>')


out = []
w = out.append
w(f"""# Semester Checklist {{.unnumbered}}

```{{=html}}
<!--
  GENERATED by scripts/make-checklist.py from data/schedule-spring-2027.json,
  data/checklist-spring-2027.json and reading-times.yml. Don't edit this
  page by hand: edit the JSON and rerun the script, which also rebuilds the
  Word and PDF downloads in downloads/. Public on geog215.org (PUBLIC_PAGES
  in assets/auth-gate.html). Styles: assets/checklist.css. Script:
  assets/checklist.js (ticks are saved in this browser only).
-->
```

Everything you need to do in GEOG 215 this semester, in order: what to read (and about how long it takes), what is due, exams, project milestones, presentations, quad tasks, and learning experiments. Tick each task off as you finish it. Your ticks are saved in this browser on this device only; nothing is sent to the course.

Most things are due at **5 pm Eastern**; the few that aren't say so. Exercises and projects are turned in on Canvas. Read each chapter **before** the class it is listed for. Dates can change: changes are announced in class and on Canvas, and this page and the [Schedule](schedule.qmd) are updated to match.

[Download the checklist (PDF)](downloads/{BASENAME}.pdf){{.btn .btn-primary .btn-sm download="{BASENAME}.pdf"}} [Download as Word (.docx)](downloads/{BASENAME}.docx){{.btn .btn-outline-primary .btn-sm download="{BASENAME}.docx"}}

```{{=html}}
<div id="ck-tools" class="ck-tools" data-store="{STORE_KEY}" hidden>
  <div class="ck-progress">
    <div class="ck-progress-text"><strong><span id="ck-done">0</span> of <span id="ck-total">{len(tasks)}</span></strong> tasks done</div>
    <div class="ck-bar" role="progressbar" aria-label="Tasks done" aria-valuemin="0" aria-valuemax="{len(tasks)}" aria-valuenow="0"><div id="ck-bar-fill"></div></div>
  </div>
  <div id="ck-next" class="ck-next" aria-live="polite"></div>
  <div class="ck-filters" role="group" aria-label="Show tasks">
    <button type="button" class="ck-filter" data-filter="all" aria-pressed="true">All</button>
    <button type="button" class="ck-filter" data-filter="read" aria-pressed="false">Readings</button>
    <button type="button" class="ck-filter" data-filter="exercise" aria-pressed="false">Exercises</button>
    <button type="button" class="ck-filter" data-filter="project present" aria-pressed="false">Projects &amp; presentations</button>
    <button type="button" class="ck-filter" data-filter="exam" aria-pressed="false">Exams</button>
    <button type="button" class="ck-filter" data-filter="quad experiment" aria-pressed="false">Quad &amp; experiments</button>
    <button type="button" class="ck-filter" data-filter="setup course" aria-pressed="false">Setup &amp; course</button>
  </div>
  <div class="ck-actions">
    <label class="ck-hide"><input type="checkbox" id="ck-hide-done"> Hide finished tasks</label>
    <button type="button" class="btn btn-outline-primary btn-sm" id="ck-jump">Go to this week</button>
    <button type="button" class="btn btn-outline-secondary btn-sm" id="ck-clear">Clear my ticks</button>
  </div>
</div>
```

## The semester at a glance {{#sec-glance}}

- **Readings:** 24 chapters, about {round(total_read / 60)} hours of reading in all (about 30 minutes each). Reading times are estimates for a typical reader; yours may be shorter or longer.
- **Exercises:** {n_ex} chapter exercises, about an hour each, usually due on Fridays. Each has a free 4-day extension (shown with the task).
- **Exams:** 5 short exams (30 minutes, in class), one per unit. No written final exam.
- **Projects:** 4 projects with milestones, plus 4 presentation sessions. Your quad presents Project 1 or Project 3 (half the quads each), every student presents their own map in the Project 2 gallery walk, and every quad presents Project 4 during the final exam slot.
- **Quad and learning experiments:** three times this semester you design your own 4-week learning experiment, share it with your quad, and report back four weeks later.

""")

for wi, (title, anchor, wk) in enumerate(weeks):
    items = [t for t in tasks if t["week"] == wi]
    if not items and "Spring Break" not in title:
        continue
    heading = title.replace(" · ", " · ", 1)
    w(f"## {heading} {{#sec-{anchor}}}\n")
    if not items:
        w("No class and nothing due. Rest, or get ahead on reading.\n")
        continue
    w("```{=html}")
    w(f'<ul class="ck-list" data-week="{anchor}" '
      f'data-start="{min(t["day"] for t in items).isoformat()}" '
      f'data-end="{max(t["day"] for t in items).isoformat()}">')
    for t in items:
        w(li(t))
    w("</ul>")
    w("```\n")

w("""## Any time {#sec-any-time}

- **Resubmissions:** you can resubmit work up to 4 weeks after it was first due, or until 5 pm on Monday, April 26, if that comes first (2 tokens each; see [Revising work](grading.qmd#revising-work)).
- **Late work:** every exercise, Projects 1 to 3, and Project 4 Milestones 1 and 2 get at least a 4-day grace period (longer extensions are noted on the exercise): the first 4 days late are free; after that, late work costs tokens. After 13 days late it can't be turned in for the first time. Nothing can be late after 5 pm on Monday, April 26. Project 4 Milestone 3, the Project 4 final, and peer evaluations can't be late.
- **Stuck?** Try for at least 15 minutes (ideally 30), then ask: come to [office hours or tutoring sessions](office-hours.qmd) or ask your quad.

```{=html}
<script src="assets/checklist.js"></script>
```
""")
PAGE.write_text("\n".join(out))
print(f"wrote {PAGE.relative_to(ROOT)} ({len(tasks)} tasks)")

# ------------------------------------------------------- Word and PDF
try:
    from docx import Document
    from docx.enum.section import WD_ORIENT
    from docx.enum.table import WD_TABLE_ALIGNMENT
    from docx.enum.text import WD_ALIGN_PARAGRAPH
    from docx.oxml import OxmlElement
    from docx.oxml.ns import qn
    from docx.shared import Pt, RGBColor, Inches
except ImportError:
    sys.exit("python-docx is not installed: page written, downloads skipped "
             "(pip install python-docx)")

NAVY = RGBColor(0x13, 0x29, 0x4B)
GRAY = RGBColor(0x4F, 0x5B, 0x66)
FONT = "Arial"
TAG_FILL = {   # light fills, matching assets/checklist.css
    "setup": "ECEDED", "course": "ECEDED", "read": "EDF5FB",
    "exercise": "E3EAF4", "project": "E0F0EF", "present": "E8F5E9",
    "exam": "FDECEC", "quad": "F6E9F2", "experiment": "FFF2DF",
}


def shade(cell, fill):
    tcPr = cell._tc.get_or_add_tcPr()
    sh = OxmlElement("w:shd")
    sh.set(qn("w:val"), "clear")
    sh.set(qn("w:color"), "auto")
    sh.set(qn("w:fill"), fill)
    tcPr.append(sh)


def repeat_header(row):
    trPr = row._tr.get_or_add_trPr()
    el = OxmlElement("w:tblHeader")
    el.set(qn("w:val"), "true")
    trPr.append(el)


def no_split(row):
    trPr = row._tr.get_or_add_trPr()
    el = OxmlElement("w:cantSplit")
    el.set(qn("w:val"), "true")
    trPr.append(el)


def run(p, text, bold=False, size=None, color=None, italic=False):
    r = p.add_run(text)
    r.bold = bold
    r.italic = italic
    r.font.name = FONT
    if size:
        r.font.size = Pt(size)
    if color is not None:
        r.font.color.rgb = color
    return r


doc = Document()
sec = doc.sections[0]
sec.page_width, sec.page_height = Inches(8.5), Inches(11)
for side in ("left_margin", "right_margin"):
    setattr(sec, side, Inches(0.7))
sec.top_margin = sec.bottom_margin = Inches(0.6)
st = doc.styles["Normal"]
st.font.name = FONT
st.font.size = Pt(10)
st.element.rPr.rFonts.set(qn("w:eastAsia"), FONT)
for name, size in (("Title", 22), ("Heading 1", 14), ("Heading 2", 12)):
    s = doc.styles[name]
    s.font.name = FONT
    s.font.size = Pt(size)
    s.font.color.rgb = NAVY
    s.font.bold = True

doc.core_properties.title = f"GEOG 215 {TERM} Semester Checklist"
doc.core_properties.author = "David Parr"

p = doc.add_paragraph(style="Title")
run(p, f"GEOG 215 Semester Checklist", bold=True, size=22, color=NAVY)
p = doc.add_paragraph()
run(p, f"Introduction to Spatial Data Science · {TERM} · ", size=11, color=GRAY)
run(p, f"Latest version: {SITE}/checklist.html", size=11, color=GRAY)
p = doc.add_paragraph()
run(p, "Tick each box as you finish. Most things are due at ")
run(p, "5 pm Eastern", bold=True)
run(p, "; the few that aren't say so. Exercises and projects go on Canvas. Read each "
       "chapter before the class it is listed for. Dates can change: changes are "
       "announced in class and on Canvas, and the website is always the latest version.")
p = doc.add_paragraph()
run(p, "At a glance: ", bold=True)
run(p, f"24 chapters (about {round(total_read / 60)} hours of reading), {n_ex} exercises "
       "(about an hour each, free 4-day extension), 5 in-class exams (30 minutes), "
       "4 projects and 4 presentation sessions, and three 4-week learning experiments you design and share with your "
       "quad.")

WIDTHS = [Inches(0.4), Inches(1.05), Inches(1.0), Inches(4.65)]
for wi, (title, anchor, wk) in enumerate(weeks):
    items = [t for t in tasks if t["week"] == wi]
    if not items:
        if "Spring Break" in title:
            h = doc.add_paragraph(style="Heading 2")
            run(h, title, bold=True, size=12, color=NAVY)
            doc.add_paragraph("No class and nothing due.")
        continue
    h = doc.add_paragraph(style="Heading 2")
    run(h, title, bold=True, size=12, color=NAVY)
    h.paragraph_format.keep_with_next = True
    tbl = doc.add_table(rows=1, cols=4)
    tbl.style = "Table Grid"
    tbl.alignment = WD_TABLE_ALIGNMENT.CENTER
    tbl.autofit = False
    for i, col in enumerate(tbl.columns):   # LibreOffice reads the grid
        col.width = WIDTHS[i]
    hdr = tbl.rows[0]
    repeat_header(hdr)
    for i, label in enumerate(["✓", "When", "Type", "Task"]):
        c = hdr.cells[i]
        c.width = WIDTHS[i]
        shade(c, "13294B")
        run(c.paragraphs[0], label, bold=True, size=9, color=RGBColor(255, 255, 255))
    for t in items:
        row = tbl.add_row()
        no_split(row)
        cells = row.cells
        for i in range(4):
            cells[i].width = WIDTHS[i]
        cp = cells[0].paragraphs[0]
        cp.alignment = WD_ALIGN_PARAGRAPH.CENTER
        run(cp, "☐", size=14)
        run(cells[1].paragraphs[0], short(t["day"]), bold=True, size=9)
        if t["time"]:
            run(cells[1].add_paragraph(), t["time"], size=8.5, color=GRAY)
        shade(cells[2], TAG_FILL[t["cat"]])
        run(cells[2].paragraphs[0], CATS[t["cat"]], size=9)
        tp = cells[3].paragraphs[0]
        run(tp, t["text"], bold=True, size=9.5)
        if t["detail"]:
            run(cells[3].add_paragraph(), t["detail"], size=8.5, color=GRAY)
    doc.add_paragraph()

h = doc.add_paragraph(style="Heading 2")
run(h, "Any time", bold=True, size=12, color=NAVY)
for line in [
    "Resubmissions: up to 4 weeks after the work was first due, or until the semester ends if sooner (2 tokens each).",
    "Late work: the first 4 days late are free; after that it costs tokens. After 13 days late it can't be turned in for the first time.",
    "Stuck? Try for at least 15 minutes (ideally 30), then ask: office hours, tutoring sessions, or your quad.",
]:
    doc.add_paragraph(line, style="List Bullet")

footer = sec.footer.paragraphs[0]
footer.alignment = WD_ALIGN_PARAGRAPH.CENTER
run(footer, f"GEOG 215 {TERM} Semester Checklist · {SITE}/checklist.html", size=8, color=GRAY)

OUT.mkdir(exist_ok=True)
docx_path = OUT / f"{BASENAME}.docx"
doc.save(docx_path)
print(f"wrote {docx_path.relative_to(ROOT)}")

soffice = shutil.which("soffice") or shutil.which("libreoffice")
if not soffice:
    sys.exit("LibreOffice not found: PDF not rebuilt")
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run([soffice, "--headless", "--convert-to", "pdf", "--outdir", tmp,
                    str(docx_path)], check=True, capture_output=True)
    shutil.move(str(Path(tmp) / f"{BASENAME}.pdf"), OUT / f"{BASENAME}.pdf")
print(f"wrote downloads/{BASENAME}.pdf")
