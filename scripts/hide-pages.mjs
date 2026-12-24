#!/usr/bin/env node
// Takes every link to the hidden pages out of the built geog215.org site.
//
// Hidden pages (about-dr-parr.qmd, about-rastie.qmd) are for Ask Rastie, the
// course tutor, not for browsing: their front matter has `ask-rastie: true`.
// A Quarto book renders only the pages listed in _quarto-site.yml, so they are
// listed (last, under appendices), and this script then removes them from the
// sidebar, the previous/next buttons and <link rel="next|prev"> tags of every
// page, and from search.json. The pages themselves stay at their addresses,
// behind the sign-in.
//
// Run by scripts/cloudflare-build.sh right after `quarto render`:
//     node scripts/hide-pages.mjs _book

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const BOOK = path.resolve(process.argv[2] || path.join(ROOT, "_book"));

const hidden = fs.readdirSync(ROOT)
  .filter((f) => f.endsWith(".qmd") && !f.startsWith("_"))
  .filter((f) => {
    const m = fs.readFileSync(path.join(ROOT, f), "utf8").match(/^---\n([\s\S]*?)\n---\n/);
    return m && /^ask-rastie:\s*true\s*$/m.test(m[1]);
  })
  .map((f) => f.replace(/\.qmd$/, ".html"));

if (!hidden.length) {
  console.log("hide-pages: no hidden pages");
  process.exit(0);
}

const names = hidden.map((h) => h.replace(/[.]/g, "\\.")).join("|");
const href = `href="(?:\\./|\\.\\./)*(?:${names})(?:#[^"]*)?"`;
const patterns = [
  // Sidebar entries.
  new RegExp(`\\s*<li class="sidebar-item">\\s*<div class="sidebar-item-container">\\s*<a ${href}[\\s\\S]*?</li>`, "g"),
  // <link href="./about-rastie.html" rel="next">
  new RegExp(`\\s*<link ${href} rel="(?:next|prev)">`, "g"),
];
// Previous/next buttons at the bottom of the page: keep the empty div.
const navButton = new RegExp(`(<div class="nav-page nav-page-(?:next|previous)">)\\s*<a ${href}[\\s\\S]*?</a>`, "g");

function htmlFiles(dir) {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) return e.name === "site_libs" ? [] : htmlFiles(p);
    return e.name.endsWith(".html") ? [p] : [];
  });
}

let changed = 0;
const leftover = [];
const anyLink = new RegExp(href);
for (const file of htmlFiles(BOOK)) {
  const before = fs.readFileSync(file, "utf8");
  let html = before;
  for (const re of patterns) html = html.replace(re, "");
  html = html.replace(navButton, "$1");
  if (html !== before) {
    fs.writeFileSync(file, html);
    changed++;
  }
  if (!hidden.includes(path.relative(BOOK, file)) && anyLink.test(html)) leftover.push(path.relative(BOOK, file));
}

// search.json (the pages also have `search: false`, so this is a backstop).
const search = path.join(BOOK, "search.json");
if (fs.existsSync(search)) {
  const items = JSON.parse(fs.readFileSync(search, "utf8"));
  const kept = items.filter((i) => !hidden.some((h) => (i.href || "").replace(/^\.?\//, "").startsWith(h)));
  if (kept.length !== items.length) fs.writeFileSync(search, JSON.stringify(kept));
}

console.log(`hide-pages: hid ${hidden.join(", ")} (${changed} files changed)`);
if (leftover.length) {
  console.log(`hide-pages: links still left in ${leftover.join(", ")}`);
  process.exit(1);
}
