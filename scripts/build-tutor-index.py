#!/usr/bin/env python3
"""Build the course tutor's search index from the site's pages.

Splits every page of geog215.org (the chapters and appendices listed in
_quarto-site.yml, plus the glossary, plus any hidden page whose front matter
has `ask-rastie: true`, such as about-dr-parr.qmd) into passages of about 300 words, and
loads them into the Supabase table tutor_chunks with tutor_load_chunks()
(supabase/setup.sql section 16). The `tutor` Edge Function searches them to
answer students' questions.

Left out on purpose: quiz pages (*-quiz.qmd: their answers), the answers in
"Check your understanding" questions (inline `r mcq(...)` etc.), R chunks
marked include: false, PDF-only text, and the references list.

Run by .github/workflows/tutor-index.yml after every push to main. By hand:

    python3 scripts/build-tutor-index.py --dry-run            # print counts
    python3 scripts/build-tutor-index.py --out chunks.json    # write them
    SUPABASE_URL=https://liihdtyoqneslfbfgqml.supabase.co \\
    SUPABASE_SECRET_KEY=sb_secret_... python3 scripts/build-tutor-index.py

Needs Python 3.9+ and PyYAML.
"""

import argparse
import json
import os
import re
import sys
import unicodedata
import urllib.request
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
SITE = "https://geog215.org"
COURSE = "geog215"
TARGET_WORDS = 300
MAX_WORDS = 450

SKIP = re.compile(r"(-quiz\.qmd$|^references\.qmd$|^glossary\.qmd$)")


def site_pages():
    """Every .qmd the geog215.org book lists, in reading order."""
    cfg = yaml.safe_load((ROOT / "_quarto-site.yml").read_text(encoding="utf-8"))
    book = cfg.get("book", {})
    found = []

    def walk(items):
        for item in items or []:
            if isinstance(item, str):
                found.append(item)
            elif isinstance(item, dict):
                if isinstance(item.get("part"), str) and item["part"].endswith(".qmd"):
                    found.append(item["part"])
                walk(item.get("chapters"))

    walk(book.get("chapters"))
    walk(book.get("appendices"))
    found.extend(hidden_pages())
    seen, pages = set(), []
    for p in found:
        if p not in seen and not SKIP.search(p) and (ROOT / p).exists():
            seen.add(p)
            pages.append(p)
    return pages


def hidden_pages():
    """Pages left out of the menus but meant for the tutor: any .qmd in the
    site root with `ask-rastie: true` in its front matter."""
    pages = []
    for f in sorted(ROOT.glob("*.qmd")):
        if f.name.startswith("_"):
            continue
        m = re.match(r"^---\n(.*?)\n---\n", f.read_text(encoding="utf-8"), re.S)
        if m and (yaml.safe_load(m.group(1)) or {}).get("ask-rastie") is True:
            pages.append(f.name)
    return pages


# ---- Cleaning Quarto markdown into plain reading text --------------------------

def drop_divs(text):
    """Removes ::: blocks meant for PDF or for daveparr.com, and the ::: fence
    lines of every other block (keeping their contents)."""
    out, stack = [], []  # stack of (fence length, keep?)
    for line in text.split("\n"):
        m = re.match(r"^\s*(:{3,})\s*(\{.*\}|[\w-]+)?\s*$", line)
        if m:
            fence, attrs = len(m.group(1)), m.group(2) or ""
            if attrs:  # opening fence
                drop = bool(re.search(r'when-format="(pdf|latex|typst)"', attrs)) or (
                    "content-hidden" in attrs and 'when-profile="geog215"' in attrs) or (
                    "content-visible" in attrs and re.search(r'when-profile="(?!geog215)', attrs))
                parent_keep = all(k for _, k in stack)
                stack.append((fence, parent_keep and not drop))
                continue
            if stack:  # closing fence
                stack.pop()
                continue
        if all(k for _, k in stack):
            out.append(line)
    return "\n".join(out)


def clean_code_chunks(text):
    def repl(m):
        header, body = m.group(1), m.group(2)
        lang = re.match(r"\{?\s*(\w+)", header)
        lang = lang.group(1).lower() if lang else ""
        if lang in ("=html", "html", "=latex", "mermaid", "ojs") or header.startswith("{="):
            return ""
        opts = "\n".join(l for l in body.split("\n") if l.strip().startswith("#|"))
        if re.search(r"#\|\s*(include|echo)\s*:\s*false", opts, re.I):
            return ""
        code = "\n".join(l for l in body.split("\n") if not l.strip().startswith("#|")).strip()
        if not code:
            return ""
        if len(code) > 1500:
            code = code[:1500] + "\n# ..."
        return f"\n```{lang if lang in ('r', 'webr', 'python', 'bash') else ''}\n{code}\n```\n"

    return re.sub(r"^```+\s*(\{[^}\n]*\}|[\w=-]*)[^\n]*\n(.*?)^```+\s*$", repl, text, flags=re.S | re.M)


def clean(text):
    text = re.sub(r"^---\n.*?\n---\n", "", text, count=1, flags=re.S)          # YAML header
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)                          # comments
    text = clean_code_chunks(text)
    text = drop_divs(text)
    text = re.sub(r"`r [^`]*`", "(answer choices hidden)", text)                # inline R: quiz answers
    text = re.sub(r"\{\{<.*?>\}\}", "", text, flags=re.S)                       # shortcodes
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)(\{[^}]*\})?", r"(Figure: \1)", text) # images -> alt text
    text = re.sub(r"\]\(([^)]*)\)\{[^}]*\}", r"](\1)", text)                    # link attributes
    text = re.sub(r"\[([^\]]+)\]\{[^}]*\}", r"\1", text)                        # [text]{.class}
    text = re.sub(r"(?m)^(#{1,6} .*?)\s*\{[^}]*\}\s*$", r"\1", text)           # heading attributes
    text = re.sub(r"<br\s*/?>", "; ", text, flags=re.I)                          # table line breaks
    text = re.sub(r"<((?:https?://|mailto:)?[^<>\s@]+@[^<>\s]+|https?://[^<>\s]+)>", r"\1", text)  # autolinks
    text = re.sub(r"<[^>\n]+>", "", text)                                       # leftover HTML tags
    text = text.replace("\\@", "@")
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


def absolute_links(text, qmd):
    """Turns links between pages (syllabus.qmd, ../exercises/x.Rmd) into full
    geog215.org links, so the tutor can hand them to students."""
    base = Path(qmd).parent

    def repl(m):
        target = m.group(2)
        if re.match(r"^(https?:|mailto:|#)", target):
            return m.group(0)
        path, _, frag = target.partition("#")
        full = os.path.normpath(str(base / path)).replace(os.sep, "/")
        full = re.sub(r"\.qmd$", ".html", full)
        return f"[{m.group(1)}]({SITE}/{full}{'#' + frag if frag else ''})"

    return re.sub(r"\[([^\]]*)\]\(([^)\s]+)\)", repl, text)


def anchor(heading_line):
    """The id Quarto gives a heading: its {#id}, else pandoc's auto identifier."""
    m = re.search(r"\{[^}]*#([\w:.-]+)[^}]*\}", heading_line)
    if m:
        return m.group(1)
    t = re.sub(r"^#+\s*", "", heading_line)
    t = re.sub(r"\{[^}]*\}", "", t)
    t = re.sub(r"[`*_]|\[([^\]]*)\]\([^)]*\)", lambda x: x.group(1) or "", t)
    t = unicodedata.normalize("NFKD", t).lower()
    t = re.sub(r"[^\w\s.-]", "", t).strip()
    t = re.sub(r"\s+", "-", t)
    return re.sub(r"^[^a-z]+", "", t)


# ---- Splitting into passages ----------------------------------------------------

def page_key(qmd):
    p = "/" + re.sub(r"\.qmd$", "", qmd)
    return "/" if p == "/index" else p


def page_url(qmd, frag=""):
    path = "" if qmd == "index.qmd" else re.sub(r"\.qmd$", ".html", qmd)
    return f"{SITE}/{path}" + (f"#{frag}" if frag else "")


def words(s):
    return len(s.split())


def split_paragraphs(body):
    """Paragraphs, keeping each code block whole."""
    parts, buf, in_code = [], [], False
    for line in body.split("\n"):
        if line.startswith("```"):
            in_code = not in_code
        if not in_code and not line.strip():
            if buf:
                parts.append("\n".join(buf))
                buf = []
        else:
            buf.append(line)
    if buf:
        parts.append("\n".join(buf))
    return parts


def chunk_page(qmd):
    raw = (ROOT / qmd).read_text(encoding="utf-8")
    front = re.match(r"^---\n(.*?)\n---\n", raw, re.S)
    m = (front and re.search(r'^title:\s*"?(.*?)"?\s*$', front.group(1), re.M)) or \
        re.search(r"^# (.+?)(\s*\{.*\})?$", raw[front.end() if front else 0:], re.M)
    title = re.sub(r"\s*\{.*\}$", "", m.group(1)).strip() if m else qmd

    # Find section headings in the raw text first, so anchors keep their {#id}.
    heads = {}
    for line in raw.split("\n"):
        hm = re.match(r"^(#{2,3}) (.+)$", line)
        if hm:
            heads[re.sub(r"\s*\{[^}]*\}\s*$", "", hm.group(2)).strip()] = anchor(line)

    text = absolute_links(clean(raw), qmd)
    sections, current, frag, buf = [], "", "", []
    for line in text.split("\n"):
        hm = re.match(r"^(#{1,3}) (.+)$", line)
        if hm and not line.startswith("####"):
            if buf:
                sections.append((current, frag, "\n".join(buf).strip()))
            name = hm.group(2).strip()
            if hm.group(1) == "#":
                current, frag = "", ""
            else:
                current, frag = name, heads.get(name, anchor(line))
            buf = []
        else:
            buf.append(line)
    if buf:
        sections.append((current, frag, "\n".join(buf).strip()))

    chunks = []
    for section, frag, body in sections:
        if words(body) < 8:
            continue
        piece = []
        for para in split_paragraphs(body):
            if piece and words("\n\n".join(piece + [para])) > TARGET_WORDS:
                chunks.append((section, frag, "\n\n".join(piece)))
                piece = []
            if words(para) > MAX_WORDS and not para.startswith("```"):
                ws = para.split()
                for i in range(0, len(ws), TARGET_WORDS):
                    chunks.append((section, frag, " ".join(ws[i:i + TARGET_WORDS])))
                continue
            piece.append(para)
        if piece:
            chunks.append((section, frag, "\n\n".join(piece)))

    return [
        {"page": page_key(qmd), "page_title": title, "section": section,
         "url": page_url(qmd, frag), "seq": i, "body": body[:20000]}
        for i, (section, frag, body) in enumerate(chunks)
    ]


def glossary_chunks():
    data = yaml.safe_load((ROOT / "glossary.yml").read_text(encoding="utf-8"))
    terms = [t for t in (data.get("terms") or data.get("glossary") or []) if isinstance(t, dict)] \
        if isinstance(data, dict) else [t for t in data if isinstance(t, dict)]
    lines = [f"**{t['term']}**: {str(t.get('definition', '')).strip()}" for t in terms if t.get("term")]
    out, piece = [], []
    for line in sorted(lines, key=str.lower):
        piece.append(line)
        if words("\n".join(piece)) > TARGET_WORDS:
            out.append("\n".join(piece))
            piece = []
    if piece:
        out.append("\n".join(piece))
    return [{"page": "/glossary", "page_title": "Glossary", "section": "", "url": page_url("glossary.qmd"),
             "seq": i, "body": body} for i, body in enumerate(out)]


def build():
    chunks, hidden = [], set(hidden_pages())
    for qmd in site_pages():
        page = chunk_page(qmd)
        if qmd in hidden:  # Rastie may say what a hidden page says, never link it.
            for c in page:
                c["url"] = ""
        chunks.extend(page)
    chunks.extend(glossary_chunks())
    return chunks


def upload(chunks):
    url = os.environ.get("SUPABASE_URL", "").rstrip("/")
    key = os.environ.get("SUPABASE_SECRET_KEY", "")
    if not url or not key:
        sys.exit("Set SUPABASE_URL and SUPABASE_SECRET_KEY (an sb_secret_... key).")
    headers = {"apikey": key, "Content-Type": "application/json"}
    if not key.startswith("sb_"):  # a legacy service_role key is a JWT
        headers["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(
        f"{url}/rest/v1/rpc/tutor_load_chunks",
        data=json.dumps({"p_course": COURSE, "p_chunks": chunks}).encode("utf-8"),
        headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=120) as res:
        return json.loads(res.read().decode("utf-8"))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dry-run", action="store_true", help="print counts, upload nothing")
    ap.add_argument("--out", help="also write the passages to this JSON file")
    args = ap.parse_args()

    chunks = build()
    pages = len({c["page"] for c in chunks})
    total = sum(words(c["body"]) for c in chunks)
    print(f"{len(chunks)} passages from {pages} pages, {total:,} words "
          f"(about {total * 4 // 3:,} tokens)")
    if args.out:
        Path(args.out).write_text(json.dumps(chunks, indent=1, ensure_ascii=False), encoding="utf-8")
        print(f"Wrote {args.out}")
    if not args.dry_run:
        print(f"Loaded {upload(chunks)} passages into tutor_chunks for {COURSE}.")


if __name__ == "__main__":
    main()
