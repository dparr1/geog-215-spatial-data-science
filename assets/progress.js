/*
  My Progress page (progress.qmd). One place for a signed-in student to see:
    - summary tiles: chapters read, chapter quizzes finished, quiz points,
      daily quiz streak, practice questions right;
    - What's next: the next tasks from the Semester Checklist that aren't
      ticked (readings tick themselves once the chapter is read);
    - every unit and chapter: read or not, practice questions, chapter quiz
      results, with links to the chapter, its exercise and its quiz.

  Data: my_progress(p_course, p_student) in supabase/setup.sql (section 19),
  through the sign-in gate's client (window.sdsAuth, assets/auth-gate.html).
  The chapter list comes from this page's sidebar and the tasks from
  checklist.html, so nothing here needs editing when chapters or dates change.

  Instructors: ?student=<roster code> shows that student's page (the admin
  page's Students tab links here). Without it they see a short note.

  Other features (badges, tokens, ...) can add a card: after the page is
  drawn it fires "sds:progress" on document with detail { data, extras },
  where extras is the #progress-extras element; window.sdsProgressPage holds
  the same object for scripts that load later.
*/
(function () {
  "use strict";

  const app = document.getElementById("progress-app");
  if (!app) return;

  const CHECKLIST_URL = "checklist.html";
  let COURSE = "geog215";
  const NEXT_COUNT = 5;          // upcoming tasks to show
  const CATCH_UP_DAYS = 7;       // unticked tasks from the last N days
  const params = new URLSearchParams(location.search);
  const studentCode = (params.get("student") || "").trim();

  const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const fmtNum = (n) => (n < 0 ? "\u2212" : "") + Math.abs(Number(n) || 0).toLocaleString("en-US");
  const plural = (n, one, many) => n + " " + (n === 1 ? one : (many || one + "s"));

  // Today in Eastern time, as YYYY-MM-DD (the course's time zone).
  function todayIso() {
    const p = new Intl.DateTimeFormat("en-CA", { timeZone: "America/New_York",
      year: "numeric", month: "2-digit", day: "2-digit" }).formatToParts(new Date());
    const get = (t) => p.find((x) => x.type === t).value;
    return `${get("year")}-${get("month")}-${get("day")}`;
  }
  function shortDate(ts) {
    if (!ts) return "";
    return new Date(ts).toLocaleDateString("en-US", { timeZone: "America/New_York", month: "short", day: "numeric" });
  }
  function isoDayLabel(iso) {
    const [y, m, d] = iso.split("-").map(Number);
    return new Date(Date.UTC(y, m - 1, d, 12)).toLocaleDateString("en-US",
      { timeZone: "UTC", weekday: "short", month: "short", day: "numeric" });
  }
  function addDays(iso, n) {
    const [y, m, d] = iso.split("-").map(Number);
    return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10);
  }
  const pathOf = (href) => {
    try { return new URL(href, location.href).pathname.replace(/\.html$/, "").replace(/\/index$/, "/"); }
    catch (_) { return ""; }
  };

  function say(html) { app.innerHTML = `<p class="pg-msg">${html}</p>`; }

  // ---- The course outline, from the sidebar ---------------------------------
  // Units (Unit N: Title), each with its chapters in order; each chapter with
  // its number, title, page, and quiz/exercise pages when it has them.
  function readOutline() {
    const units = [];
    let unit = null;
    const chapters = {};
    document.querySelectorAll("#quarto-sidebar a.sidebar-link").forEach((a) => {
      const path = pathOf(a.getAttribute("href") || "");
      const text = (a.textContent || "").replace(/\s+/g, " ").trim();
      let m;
      if ((m = /^\/units\/(unit-\d+)$/.exec(path))) {
        unit = { id: m[1], title: text, path, chapters: [], quiz: null };
        units.push(unit);
      } else if ((m = /^\/units\/(unit-\d+)-quiz$/.exec(path)) && unit) {
        unit.quiz = { bank: m[1], path };
      } else if ((m = /^\/chapters\/(.+)-quiz$/.exec(path)) && chapters[m[1]]) {
        chapters[m[1]].quiz = { bank: m[1], path };
      } else if ((m = /^\/chapters\/(.+)-exercise$/.exec(path)) && chapters[m[1]]) {
        chapters[m[1]].exercise = path;
      } else if ((m = /^\/chapters\/([^/]+)$/.exec(path)) && unit) {
        const num = a.querySelector(".chapter-number");
        const title = a.querySelector(".chapter-title");
        const ch = { slug: m[1], path, number: num ? num.textContent.trim() : "",
          title: title ? title.textContent.trim() : text, quiz: null, exercise: null };
        chapters[m[1]] = ch;
        unit.chapters.push(ch);
      }
    });
    return units;
  }

  // ---- What's next, from the Semester Checklist page --------------------------
  async function readChecklist() {
    try {
      const res = await fetch(CHECKLIST_URL, { credentials: "same-origin" });
      if (!res.ok) return null;
      const doc = new DOMParser().parseFromString(await res.text(), "text/html");
      const tools = doc.getElementById("ck-tools");
      const key = (tools && tools.dataset.store) || "sds-checklist";
      let done = {};
      try { done = (JSON.parse(localStorage.getItem(key)) || {}).done || {}; } catch (_) { /* private mode */ }
      const base = new URL(CHECKLIST_URL, location.href);
      return Array.from(doc.querySelectorAll("li.ck-item")).map((li) => {
        const a = li.querySelector(".ck-text a");
        const tag = li.querySelector(".ck-tag");
        const when = li.querySelector(".ck-when");
        const detail = li.querySelector(".ck-detail");
        return {
          id: li.dataset.id, cat: li.dataset.cat, date: li.dataset.date,
          when: when ? when.textContent.trim() : "",
          tag: tag ? tag.textContent.trim() : "",
          text: (li.querySelector(".ck-text") || li).textContent.trim(),
          detail: detail ? detail.textContent.trim() : "",
          href: a ? new URL(a.getAttribute("href"), base).href : "",
          external: !!(a && a.target === "_blank"),
          ticked: !!done[li.dataset.id],
        };
      });
    } catch (_) {
      return null;
    }
  }

  // ---- Drawing ----------------------------------------------------------------
  function tile(label, value, sub, cls) {
    return `<div class="pg-tile ${cls || ""}"><div class="pg-tile-label">${label}</div>
      <div class="pg-tile-value">${value}</div>${sub ? `<div class="pg-tile-sub">${sub}</div>` : ""}</div>`;
  }

  function streakTile(st) {
    const n = (st && st.day_streak) || 0;
    const best = (st && st.best_day_streak) || 0;
    const today = (st && st.today) || todayIso();
    const recent = new Set((st && st.recent_days) || []);
    const dots = Array.from({ length: 7 }, (_, i) => {
      const day = addDays(today, i - 6);
      const on = recent.has(day);
      const label = isoDayLabel(day).split(",")[0];
      return `<li class="${on ? "on" : ""}" title="${esc(isoDayLabel(day))}${on ? ": quiz finished" : ""}">${esc(label.slice(0, 2))}</li>`;
    }).join("");
    const doneToday = recent.has(today);
    const sub = (n
      ? (doneToday ? "Done for today." : "Finish a quiz today to keep it going.")
      : "Finish a chapter quiz to start one.") + (best ? ` Best: ${plural(best, "day")}.` : "");
    return `<div class="pg-tile pg-streak"><div class="pg-tile-label">Daily quiz streak</div>
      <div class="pg-tile-value"><span class="pg-flame" aria-hidden="true">${n ? "\uD83D\uDD25" : "\u2744\uFE0F"}</span> ${plural(n, "day")}</div>
      <div class="pg-tile-sub">${sub}</div>
      <ol class="pg-week" aria-label="Last 7 days: ${[...recent].length} with a finished quiz">${dots}</ol></div>`;
  }

  function nextSection(tasks, readPaths) {
    if (!tasks) {
      return `<p>The task list couldn't be loaded. See the <a href="${CHECKLIST_URL}">Semester Checklist</a>.</p>`;
    }
    const today = todayIso();
    const isDone = (t) => t.ticked || (t.cat === "read" && t.href && readPaths.has(pathOf(t.href)));
    const open = tasks.filter((t) => !isDone(t));
    const late = open.filter((t) => t.date < today && t.date >= addDays(today, -CATCH_UP_DAYS));
    const next = open.filter((t) => t.date >= today).slice(0, NEXT_COUNT);
    const item = (t, isLate) => {
      const link = t.href
        ? `<a href="${esc(t.href)}"${t.external ? ' target="_blank" rel="noopener"' : ""}>${esc(t.text)}</a>`
        : esc(t.text);
      return `<li class="pg-task ck-${esc(t.cat)}${isLate ? " pg-late" : ""}">
        <span class="pg-when">${isLate ? "Was due " : ""}${esc(t.when || isoDayLabel(t.date))}</span>
        <span class="pg-tag">${esc(t.tag)}</span> <span class="pg-task-text">${link}</span>
        ${t.detail ? `<span class="pg-task-detail">${esc(t.detail)}</span>` : ""}</li>`;
    };
    let html = "";
    if (late.length) {
      html += `<h3 class="pg-sub">Catch up</h3><ul class="pg-tasks">${late.map((t) => item(t, true)).join("")}</ul>`;
    }
    html += next.length
      ? `<h3 class="pg-sub">Coming up</h3><ul class="pg-tasks">${next.map((t) => item(t, false)).join("")}</ul>`
      : "<p>Nothing left on the checklist. Well done!</p>";
    html += `<p class="pg-more">Tick tasks off on the <a href="${CHECKLIST_URL}">Semester Checklist</a> (saved in this browser). Readings tick themselves here once you've read the chapter.</p>`;
    return html;
  }

  function readCell(page) {
    if (page && page.read_at) {
      return `<span class="pg-status pg-ok"><span aria-hidden="true">\u2713</span> Read</span><span class="pg-small">${esc(shortDate(page.read_at))}</span>`;
    }
    if (page) {
      return `<span class="pg-status pg-part">Opened</span><span class="pg-small">${plural(page.visits, "visit")}, last ${esc(shortDate(page.last_visit))}</span>`;
    }
    return `<span class="pg-status pg-none">Not opened</span>`;
  }

  function checksCell(c) {
    if (!c || !c.answered) return `<span class="pg-none-text">\u2013</span>`;
    return `${c.right} of ${c.answered} right`;
  }

  function quizCell(quiz, q) {
    if (!quiz) return `<span class="pg-none-text">No quiz</span>`;
    const link = `<a href="${esc(quiz.path)}.html">${q && q.finished ? "Take again" : q ? "Try again" : "Take the quiz"}</a>`;
    if (q && q.finished) {
      return `<span class="pg-status pg-ok"><span aria-hidden="true">\u2713</span> Finished</span>
        <span class="pg-small">Best ${fmtNum(q.best_score)} points` +
        (q.best_first_try != null ? `, ${q.best_first_try}% right first try` : "") +
        ` \u00b7 ${plural(q.sessions, "try", "tries")}</span> ${link}`;
    }
    if (q) {
      return `<span class="pg-status pg-part">Started</span><span class="pg-small">not finished yet</span> ${link}`;
    }
    return `<span class="pg-status pg-none">Not started</span> ${link}`;
  }

  function unitSection(unit, by) {
    const rows = unit.chapters.map((ch) => {
      const page = by.pages[ch.path];
      const title = `${ch.number ? `<span class="pg-num">${esc(ch.number)}</span> ` : ""}<a href="${esc(ch.path)}.html">${esc(ch.title)}</a>` +
        (ch.exercise ? `<br><a class="pg-small" href="${esc(ch.exercise)}.html">Exercise</a>` : "");
      return `<tr><th scope="row">${title}</th><td>${readCell(page)}</td>
        <td class="pg-c">${checksCell(by.checks[ch.path])}</td>
        <td>${quizCell(ch.quiz, ch.quiz && by.quizzes[ch.quiz.bank])}</td></tr>`;
    }).join("");
    const unitQuiz = unit.quiz
      ? `<tr class="pg-unit-quiz"><th scope="row">Unit quiz</th><td></td><td></td><td>${quizCell(unit.quiz, by.quizzes[unit.quiz.bank])}</td></tr>`
      : "";
    const readN = unit.chapters.filter((ch) => by.pages[ch.path] && by.pages[ch.path].read_at).length;
    return `<section class="pg-unit"><h3><a href="${esc(unit.path)}.html">${esc(unit.title)}</a>
      <span class="pg-unit-count">${readN} of ${plural(unit.chapters.length, "chapter")} read</span></h3>
      <div class="pg-table-wrap"><table class="pg-table">
      <thead><tr><th scope="col">Chapter</th><th scope="col">Reading</th><th scope="col">Practice questions</th><th scope="col">Chapter quiz</th></tr></thead>
      <tbody>${rows}${unitQuiz}</tbody></table></div></section>`;
  }

  function index(data) {
    const by = { pages: {}, checks: {}, quizzes: {} };
    (data.pages || []).forEach((p) => {
      const old = by.pages[p.page];
      // Older rows may name the same page twice (with and without .html).
      by.pages[p.page] = old ? {
        visits: old.visits + p.visits,
        last_visit: old.last_visit > p.last_visit ? old.last_visit : p.last_visit,
        read_at: old.read_at || p.read_at,
      } : p;
    });
    (data.checks || []).forEach((c) => {
      const o = by.checks[c.page] || { answered: 0, right: 0 };
      by.checks[c.page] = { answered: o.answered + c.answered, right: o.right + c.right };
    });
    (data.quizzes || []).forEach((q) => { by.quizzes[q.chapter] = q; });
    return by;
  }

  function draw(data, tasks, client) {
    const units = readOutline();
    const by = index(data);
    const chapters = units.flatMap((u) => u.chapters);
    const quizzes = chapters.map((c) => c.quiz).concat(units.map((u) => u.quiz)).filter(Boolean);
    const read = chapters.filter((c) => by.pages[c.path] && by.pages[c.path].read_at).length;
    const opened = chapters.filter((c) => by.pages[c.path]).length;
    const finished = quizzes.filter((q) => by.quizzes[q.bank] && by.quizzes[q.bank].finished).length;
    const checks = Object.values(by.checks).reduce((a, c) => ({ answered: a.answered + c.answered, right: a.right + c.right }), { answered: 0, right: 0 });
    const readPaths = new Set(chapters.filter((c) => by.pages[c.path] && by.pages[c.path].read_at).map((c) => c.path));

    const who = data.student
      ? `<div class="pg-who" role="note"><strong>Instructor view:</strong> ${esc(data.student)} (${esc(data.student_code || "")}, ${esc(data.term || "")}).
         What's next uses your own checklist ticks, not theirs.</div>`
      : "";
    const pct = chapters.length ? Math.round((100 * read) / chapters.length) : 0;

    app.innerHTML = `${who}
      <div class="pg-tiles">
        ${tile("Chapters read", `${read} <span class="pg-of">of ${chapters.length}</span>`,
          `<span class="pg-bar" role="progressbar" aria-label="Chapters read" aria-valuemin="0" aria-valuemax="${chapters.length}" aria-valuenow="${read}"><span style="width:${pct}%"></span></span>` +
          (opened > read ? `${opened - read} more opened` : ""))}
        ${tile("Quizzes finished", `${finished} <span class="pg-of">of ${quizzes.length}</span>`, "Chapter and unit quizzes")}
        ${tile("Quiz points", fmtNum(data.points || 0), "All your quiz tries this term")}
        ${streakTile(data.streak)}
        ${tile("Practice questions", checks.answered ? `${checks.right} <span class="pg-of">of ${checks.answered}</span>` : "0",
          checks.answered ? "right at least once" : "The questions inside each chapter")}
      </div>
      <div id="progress-extras" class="pg-extras"></div>
      <h2 id="pg-next">What's next</h2>
      ${nextSection(tasks, readPaths)}
      <h2 id="pg-chapters">Chapters and quizzes</h2>
      ${units.map((u) => unitSection(u, by)).join("")}`;

    if (!data.student) { addTokens(client); addBadges(); }

    const detail = { data, extras: document.getElementById("progress-extras") };
    window.sdsProgressPage = detail;
    document.dispatchEvent(new CustomEvent("sds:progress", { detail }));
  }

  // Token balance tile, from the token tracker (my_tokens(), its own section
  // of setup.sql). Shows only when that call exists and the instructor has
  // turned on "show students their balance"; otherwise nothing is added.
  async function addTokens(client) {
    try {
      const { data, error } = await client.rpc("my_tokens", { p_course: COURSE });
      if (error || !data || !data.visible || !data.enrolled) return;
      const tiles = app.querySelector(".pg-tiles");
      if (!tiles) return;
      const last = (data.entries || []).slice(-1)[0];
      const sub = last
        ? `Last change ${esc(isoDayLabel(String(last.date).slice(0, 10)))}: ${last.delta > 0 ? "+" : ""}${fmtNum(last.delta)}${last.reason ? " (" + esc(last.reason) + ")" : ""}`
        : "Spend them on late work and absences (see the syllabus).";
      tiles.insertAdjacentHTML("beforeend",
        tile("Tokens", fmtNum(data.balance), sub, "pg-tokens"));
    } catch (_) { /* no token tracker: leave the page as it is */ }
  }

  // Rastie badges (the badges feature's window.sdsBadges.render(el), which
  // loads the student's badges itself). Skipped when that feature isn't on
  // the site; waits for page load in case its script comes after this one.
  function addBadges() {
    const go = () => {
      if (!window.sdsBadges || typeof window.sdsBadges.render !== "function") return;
      const extras = document.getElementById("progress-extras");
      if (!extras || extras.querySelector(".pg-badges")) return;
      const box = document.createElement("section");
      box.className = "pg-badges";
      box.setAttribute("aria-labelledby", "pg-badges-h");
      box.innerHTML = '<h2 id="pg-badges-h">Badges</h2><div class="pg-badges-grid"></div>';
      extras.appendChild(box);
      try { window.sdsBadges.render(box.querySelector(".pg-badges-grid")); } catch (_) { box.remove(); }
    };
    if (document.readyState === "complete") go(); else window.addEventListener("load", go);
  }

  // ---- Loading ----------------------------------------------------------------
  let started = false;
  async function load(auth) {
    if (started) return;
    started = true;
    const tasksP = readChecklist();
    COURSE = auth.course || COURSE;
    const args = { p_course: COURSE };
    if (studentCode) args.p_student = studentCode;
    const { data, error } = await auth.client.rpc("my_progress", args);
    if (error) {
      say(/my_progress/.test(error.message || "")
        ? "This page isn't set up yet (the database needs section 19 of supabase/setup.sql)."
        : "Your progress couldn't be loaded: " + esc(error.message) + ". Try reloading the page.");
      return;
    }
    if (!data) {
      say("Your progress isn't available. If you were just added to the class, sign out and back in.");
      return;
    }
    if (data.instructor && !data.student) {
      say('This page shows each student their own progress. To see one student\u2019s, open the ' +
        '<a href="/admin/#students">admin page</a> and choose <strong>Progress</strong> next to their name.');
      return;
    }
    if (data.not_signed_in) {
      say(`${esc(data.student)} hasn\u2019t signed in to the site yet, so there is no progress to show.`);
      return;
    }
    draw(data, await tasksP, auth.client);
  }

  if (!window.sdsProgress) {
    // daveparr.com or a local preview without the sign-in gate.
    app.innerHTML = "";
    return;
  }
  document.addEventListener("sds:unlocked", (e) => load(e.detail));
  if (window.sdsAuth) load(window.sdsAuth);
  // Class demo and offline reading unlock the page without signing in.
  const html = document.documentElement;
  const watch = new MutationObserver(() => {
    if (html.classList.contains("sds-locked")) return;
    watch.disconnect();
    setTimeout(() => {
      if (started || window.sdsAuth) return;
      say(navigator.onLine
        ? "Sign in with your own account to see your progress. Nothing is saved in the class demo."
        : "You're offline. Your progress shows here when you're back online.");
    }, 800);
  });
  watch.observe(html, { attributes: true, attributeFilter: ["class"] });
})();
