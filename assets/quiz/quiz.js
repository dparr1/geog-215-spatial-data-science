/*
  GEOG 215 chapter quizzes: one question at a time, then the ones you missed
  again until every one is right.

  A quiz page holds  <div class="sds-quiz" data-bank="../quizzes/<chapter>.json">
  and loads this script and quiz.css. The bank (see quizzes/README.md) lists
  20-30 questions; each session asks `perSession` of them (default 10) at
  random, with at least `minR` R questions (default 3) when the bank has them.
  A unit quiz bank (quizzes/unit-N.json) lists chapter banks instead of
  questions and draws evenly from all of them (see getUnitBank and pickAcross).

  Results are saved through window.sdsProgress, which the geog215.org sign-in
  gate (assets/auth-gate.html) provides. On daveparr.com there is no gate, so
  the quiz works the same but nothing is saved.

  "Write R code" questions run real R in the browser with webR, loaded only
  when a session includes one.

  Scoring: each answer (re-asks included) is +100 if right and -100 if wrong,
  and a right answer adds a streak bonus of 10 for each right answer in a row
  just before it (100, 110, 120, ...). A wrong answer resets the streak, and each
  quiz starts from 0. The official score is worked out by Supabase in
  record_chapter_quiz_answer() (supabase/setup.sql); this only shows the same
  numbers to the student as they go, so keep QUIZ_POINTS in step with it.

  Right and wrong answers play a short sound (Web Audio, no files), which
  students can turn off with the speaker button by the progress bar.
*/
(function () {
  "use strict";

  // Same webR version as the book's code cells (_extensions/coatless/webr).
  const WEBR_URL = "https://webr.r-wasm.org/v0.6.0/webr.mjs";
  const R_TYPES = ["fill", "order", "code"];

  // Points per answer (must match record_chapter_quiz_answer in supabase/setup.sql).
  const QUIZ_POINTS = { right: 100, wrong: -100, streakBonus: 10 };
  const points = (right, streak) =>
    right ? QUIZ_POINTS.right + QUIZ_POINTS.streakBonus * streak : QUIZ_POINTS.wrong;
  const fmtScore = (n) => (n < 0 ? "\u2212" : "") + Math.abs(n).toLocaleString("en-US");

  // ---- Small helpers ---------------------------------------------------------
  const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

  // Question text: `code`, **bold** and *italic*, everything else escaped.
  // Bold and italic apply only outside code, so `7 * 24` stays as written.
  function md(text) {
    return String(text ?? "").split(/(`[^`]+`)/).map((part, i) => {
      if (i % 2) return "<code>" + esc(part.slice(1, -1)) + "</code>";
      return esc(part)
        .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
        .replace(/(^|[^*])\*([^*\s][^*]*)\*/g, "$1<em>$2</em>");
    }).join("");
  }

  function shuffle(list) {
    const a = list.slice();
    for (let i = a.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      [a[i], a[j]] = [a[j], a[i]];
    }
    return a;
  }

  function uuid() {
    if (window.crypto && crypto.randomUUID) return crypto.randomUUID();
    const b = crypto.getRandomValues(new Uint8Array(16));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const h = Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
    return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
  }

  // Returns a promise that settles when the answer is saved (or right away
  // when nothing is saved, as on daveparr.com). It never rejects.
  function record(fn, args) {
    try {
      if (window.sdsProgress && window.sdsProgress.record) {
        return Promise.resolve(window.sdsProgress.record(fn, args)).catch(() => {});
      }
    } catch (_) { /* saving never breaks the quiz */ }
    return Promise.resolve();
  }

  const el = (tag, attrs, html) => {
    const n = document.createElement(tag);
    if (attrs) for (const [k, v] of Object.entries(attrs)) {
      if (k === "class") n.className = v; else n.setAttribute(k, v);
    }
    if (html != null) n.innerHTML = html;
    return n;
  };

  let promptCounter = 0;   // unique ids for question prompts and feedback

  const reduceMotion = () =>
    window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // ---- The quiz dragon, who reacts to each answer -----------------------------
  // Transparent cutouts in assets/quiz/img/ (from David's drawings), animated by
  // quiz.css: the happy dragon hops and waves on right answers, the sad one
  // slumps and sheds a tear on wrong ones. The path comes from this script's
  // own URL, so it works on quiz pages at any depth.
  const IMG_BASE = new URL("img/", (document.currentScript && document.currentScript.src) || location.href).href;
  const DRAGONS = {
    happy: { src: IMG_BASE + "dragon-happy.webp", alt: "Cartoon green dragon smiling and waving" },
    sad: { src: IMG_BASE + "dragon-sad.webp", alt: "Cartoon green dragon looking sad" },
  };
  // Load both now so the first reaction appears without a delay.
  Object.values(DRAGONS).forEach((d) => { const i = new Image(); i.src = d.src; });
  const dragonHtml = (mood) => `<span class="sds-q-dragon">` +
    `<img class="sds-q-dragon-img" src="${DRAGONS[mood].src}" alt="${DRAGONS[mood].alt}" width="372" height="420" decoding="async">` +
    (mood === "sad"
      ? `<span class="sds-q-tear" aria-hidden="true"></span>`
      : `<span class="sds-q-sparkle" aria-hidden="true"></span><span class="sds-q-sparkle" aria-hidden="true"></span>`) +
    `</span>`;

  // End of the quiz: cartoon Dave (drawn from David's photo: cap, grey beard,
  // two-tone raglan shirt) jumping with both arms up, beside the happy dragon.
  // The arms are added around the same face used before, so the face stays as
  // David approved it; quiz.css pumps the arms and makes them both hop.
  const CHEER_ARMS = [
    ["sds-q-arm sds-q-arm-l", "M27 112 L11 85 L5 57", 4, 49],
    ["sds-q-arm sds-q-arm-r", "M93 112 L109 85 L115 57", 116, 49],
  ].map(([cls, d, hx, hy]) => `<g class="${cls}">
      <path d="${d}" fill="none" stroke="#4a5466" stroke-width="15" stroke-linecap="round" stroke-linejoin="round"/>
      <ellipse cx="${hx}" cy="${hy}" rx="7.5" ry="8.5" fill="#f3c4a8"/>
      <path d="M${hx - 5} ${hy - 4} q5 -3 10 0" fill="none" stroke="#d99a7e" stroke-width="1.1" stroke-linecap="round"/></g>`).join("");
  const daveCheerSvg = () => coachSvg("happy")
    .replace(/class="sds-q-coach-svg" viewBox="0 0 120 130" role="img" aria-label="[^"]*"/,
      'class="sds-q-coach-svg sds-q-dave-cheer" viewBox="-14 4 148 126" aria-hidden="true"')
    .replace(/(<svg[^>]*>)/, "$1" + CHEER_ARMS);
  const finishHtml = () =>
    `<span class="sds-q-celebrate" role="img" aria-label="Cartoon of Dr. Parr cheering with the green dragon">${daveCheerSvg()}${dragonHtml("happy").replace(/alt="[^"]*"/, 'alt=""')}</span>`;

  // ---- Cartoon Dave, who joins the dragon on the end-of-quiz screen ----------
  // Inline so quiz.css can animate it (pop in, bob, blink).
  // The face changes with the mood: raised brows and a big smile when right,
  // worried brows and a frown when wrong.
  const COACH_FACES = {
    happy: {
      label: "Cartoon of Dr. Parr smiling",
      brows: "M43 49.5 Q49 46 54 49 M66 49 Q71 46 77 49.5",
      mouth: `<path d="M47 75.5 Q60 92 73 75.5 Q60 79 47 75.5 Z" fill="#7a2e2e"/>
    <path d="M48.5 76.3 Q60 79.6 71.5 76.3 L70.6 78.6 Q60 81.6 49.4 78.6 Z" fill="#fff"/>`,
    },
    sad: {
      label: "Cartoon of Dr. Parr looking sad",
      brows: "M43 50.5 Q48.5 49.5 54 46 M66 46 Q71.5 49.5 77 50.5",
      mouth: `<path d="M50.5 82.5 Q60 75.5 69.5 82.5 Q60 79 50.5 82.5 Z" fill="#7a2e2e" stroke="#7a2e2e" stroke-width="1.6" stroke-linejoin="round"/>`,
    },
  };
  const coachSvg = (mood) => { const f = COACH_FACES[mood]; return `<svg class="sds-q-coach-svg" viewBox="0 0 120 130" role="img" aria-label="${f.label}" focusable="false">
    <path d="M8 130 C10 106 30 97 60 97 C90 97 110 106 112 130 Z" fill="#b19d86"/>
    <path d="M8 130 C10 108 22 100 36 97.5 L45 113 L38 130 Z" fill="#4a5466"/>
    <path d="M112 130 C110 108 98 100 84 97.5 L75 113 L82 130 Z" fill="#4a5466"/>
    <path d="M44 98 Q60 108 76 98" fill="none" stroke="#4a5466" stroke-width="3.5" stroke-linecap="round"/>
    <g transform="translate(64 104) rotate(14)"><path d="M0 0 L0 6" stroke="#1e2228" stroke-width="1.6"/>
      <rect x="-3.5" y="5" width="7" height="14" rx="3.5" fill="#1e2228"/></g>
    <ellipse cx="33.5" cy="61" rx="5" ry="8" fill="#eab296"/>
    <ellipse cx="86.5" cy="61" rx="5" ry="8" fill="#eab296"/>
    <ellipse cx="60" cy="60" rx="27" ry="32" fill="#f3c4a8"/>
    <path d="M33 44 C31 51 32 57 34.5 61 L38 60 C37 54 37.5 49 39 45 Z" fill="#9b958c"/>
    <path d="M87 44 C89 51 88 57 85.5 61 L82 60 C83 54 82.5 49 81 45 Z" fill="#9b958c"/>
    <path d="${f.brows}" fill="none" stroke="#8d857c" stroke-width="2.4" stroke-linecap="round"/>
    <g class="sds-q-coach-eye"><ellipse cx="49" cy="55.5" rx="3.2" ry="3.4" fill="#3b4a5a"/><circle cx="50" cy="54.4" r="1" fill="#fff"/></g>
    <g class="sds-q-coach-eye"><ellipse cx="71" cy="55.5" rx="3.2" ry="3.4" fill="#3b4a5a"/><circle cx="72" cy="54.4" r="1" fill="#fff"/></g>
    <path d="M42 57 Q43.5 59.5 45.5 59 M78 57 Q76.5 59.5 74.5 59" fill="none" stroke="#d99a7e" stroke-width="1" stroke-linecap="round"/>
    <ellipse cx="43" cy="66" rx="6" ry="3.6" fill="#ee9c8b" opacity="0.55"/>
    <ellipse cx="77" cy="66" rx="6" ry="3.6" fill="#ee9c8b" opacity="0.55"/>
    <path d="M57.5 57 C56 63 54.5 66 57 67.5 C58.5 68.5 61.5 68.5 63 67.5 C65.5 66 64 63 62.5 57" fill="#eaa98c"/>
    <path d="M33 60 C32 84 43 100 60 100.5 C77 100 88 84 87 60 C85 70 80 75 74 75.5 C68 72 52 72 46 75.5 C40 75 35 70 33 60 Z" fill="#d8d3ca"/>
    <path d="M40 84 q2 4 5 6 M50 92 q3 2 5 2.5 M80 84 q-2 4 -5 6 M70 92 q-3 2 -5 2.5" fill="none" stroke="#bbb4aa" stroke-width="1.1" stroke-linecap="round"/>
    ${f.mouth}
    <path d="M43.5 75 C49 69 55.5 69 60 71.5 C64.5 69 71 69 76.5 75 C70.5 72.5 65 73 60 75 C55 73 49.5 72.5 43.5 75 Z" fill="#9c9287"/>
    <g transform="translate(0 -3.5)">
      <path d="M32 46 C31 23 45 13 61 13 C78 13 91 24 89.5 44 C78 39.5 44 39.5 32 46 Z" fill="#2b303b"/>
      <path d="M61 13 C58 22 58 32 59.5 40.5" fill="none" stroke="#1f232c" stroke-width="1.2"/>
      <circle cx="61" cy="13.5" r="2.2" fill="#1f232c"/>
      <path d="M41 30 c2 -4 4 -4 5 -1 s3 3 5 -1 s3 -4 5 0 s3 3 5 -1 s3 -4 5 0 s3 2 5 -1 s2 -2 3 0" fill="none" stroke="#fff" stroke-width="1.6" stroke-linecap="round"/>
      <path d="M29.5 46 C40 37.5 80 35 97 45 C99.5 48.5 94 51 88 49 C74 44 47 44.5 35 50 C30.5 51.5 27.5 48.5 29.5 46 Z" fill="#22262f"/>
    </g></svg>`; };

  const CHEERS = ["Good job!", "Way to go!", "Nice work!", "You got it!", "Nailed it!",
    "Great job!", "Well done!", "Spot on!", "Keep it up!", "Excellent!"];
  const CONSOLES = ["Oops! So close.", "Not this time.", "Aw, not quite.",
    "That's OK, you'll get it!", "Shake it off!", "Almost!"];
  const lastLine = { happy: -1, sad: -1 };

  // mood is "happy" or "sad" (the dragon) or "finish" (Dave and the dragon);
  // text defaults to a random line for that mood, never the same one twice in a row.
  function coach(mood, text) {
    if (text == null) {
      const lines = mood === "sad" ? CONSOLES : CHEERS;
      let i;
      do { i = Math.floor(Math.random() * lines.length); } while (i === lastLine[mood]);
      lastLine[mood] = i;
      text = lines[i];
    }
    return el("div", { class: "sds-q-coach is-" + mood },
      (mood === "finish" ? finishHtml() : dragonHtml(mood)) + `<div class="sds-q-bubble">${esc(text)}</div>`);
  }

  // What Dave and the dragon say on the end-of-quiz screen.
  const FINISH_CHEERS = {
    perfect: ["Perfect score! Way to go!", "Flawless! I'm impressed!", "Every one right the first time!"],
    great: ["Great work! Keep it up!", "Way to go! You've got this!", "Nice job sticking with it!"],
    done: ["You stuck with it. Good job!", "Practice pays off. Way to go!", "Try another set to keep improving!"],
  };

  // ---- Sounds -------------------------------------------------------------------
  // A happy chime on a right answer and a buzzer on a wrong one, made with the
  // Web Audio API (no sound files to load). Students can turn sound off with
  // the speaker button next to the progress bar; the choice is remembered in
  // this browser.
  const SOUND_KEY = "sds-quiz-sound";
  let soundOn = true;
  try { soundOn = localStorage.getItem(SOUND_KEY) !== "off"; } catch (_) { /* default on */ }
  function setSound(on) {
    soundOn = on;
    try { localStorage.setItem(SOUND_KEY, on ? "on" : "off"); } catch (_) { /* not saved */ }
  }

  let audioCtx = null;
  function audio() {
    const AC = window.AudioContext || window.webkitAudioContext;
    if (!AC) return null;
    if (!audioCtx) audioCtx = new AC();
    if (audioCtx.state === "suspended") audioCtx.resume();
    return audioCtx;
  }

  // One note: a pitch (Hz) that starts `at` seconds from now and fades out.
  function tone(ctx, { freq, at = 0, dur = 0.15, type = "sine", vol = 0.2, slideTo = null }) {
    const t0 = ctx.currentTime + at;
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    osc.type = type;
    osc.frequency.setValueAtTime(freq, t0);
    if (slideTo) osc.frequency.exponentialRampToValueAtTime(slideTo, t0 + dur);
    gain.gain.setValueAtTime(0.0001, t0);
    gain.gain.exponentialRampToValueAtTime(vol, t0 + 0.01);
    gain.gain.exponentialRampToValueAtTime(0.0001, t0 + dur);
    osc.connect(gain).connect(ctx.destination);
    osc.start(t0);
    osc.stop(t0 + dur + 0.02);
  }

  const SOUNDS = {
    // A quick rising arpeggio (C, E, G, high C): bright and cheerful.
    right(ctx) {
      [523.25, 659.25, 783.99, 1046.5].forEach((freq, i) =>
        tone(ctx, { freq, at: i * 0.08, dur: i === 3 ? 0.35 : 0.14, type: "triangle", vol: 0.22 }));
      tone(ctx, { freq: 2093, at: 0.24, dur: 0.3, type: "sine", vol: 0.05 });   // sparkle
    },
    // A low, buzzy "eh-ehh" that drops in pitch, like a game-show buzzer.
    wrong(ctx) {
      tone(ctx, { freq: 155, at: 0, dur: 0.16, type: "sawtooth", vol: 0.16 });
      tone(ctx, { freq: 150, at: 0.19, dur: 0.38, type: "sawtooth", vol: 0.16, slideTo: 110 });
      tone(ctx, { freq: 78, at: 0.19, dur: 0.38, type: "square", vol: 0.06, slideTo: 55 });
    },
    // A whoosh and a bright chime when the daily streak goes up.
    streak(ctx) {
      tone(ctx, { freq: 220, at: 0, dur: 0.35, type: "sawtooth", vol: 0.05, slideTo: 880 });
      [[1046.5, 0.32], [1318.5, 0.42], [1568, 0.52]]
        .forEach(([freq, at], i) => tone(ctx, { freq, at, dur: i === 2 ? 0.5 : 0.16, type: "triangle", vol: 0.18 }));
    },
    // A short fanfare for finishing the quiz.
    finish(ctx) {
      [[523.25, 0], [659.25, 0.12], [783.99, 0.24], [1046.5, 0.36], [783.99, 0.52], [1046.5, 0.64]]
        .forEach(([freq, at], i) => tone(ctx, { freq, at, dur: i === 5 ? 0.6 : 0.14, type: "triangle", vol: 0.2 }));
    },
  };

  function playSound(name) {
    if (!soundOn) return;
    try {
      const ctx = audio();
      if (ctx) SOUNDS[name](ctx);
    } catch (_) { /* sound never breaks the quiz */ }
  }

  // ---- webR (only for "code" questions) -------------------------------------
  let webRPromise = null;
  function getWebR() {
    if (!webRPromise) {
      webRPromise = import(WEBR_URL).then(async ({ WebR }) => {
        const webR = new WebR();
        await webR.init();
        return webR;
      });
      webRPromise.catch(() => { webRPromise = null; });   // allow a retry
    }
    return webRPromise;
  }

  // Runs the student's code in a fresh environment and, if `check` is given,
  // evaluates that R expression in the same environment. `.sds_code` holds the
  // student's code as text, so a check can look at how they wrote it.
  async function runR(code, check) {
    const webR = await getWebR();
    const shelter = await new webR.Shelter();
    try {
      const env = await new shelter.REnvironment();
      await env.bind(".sds_code", code);
      let output = "", error = null;
      try {
        const res = await shelter.captureR(code, {
          env, withAutoprint: true, captureStreams: true,
          captureConditions: false, captureGraphics: false,
        });
        const lines = [];
        for (const o of res.output) {
          if (o.type !== "stdout" && o.type !== "stderr") continue;
          // webR can report an R error on stderr instead of throwing it.
          if (o.type === "stderr" && error === null && /^Error\b/.test(o.data)) {
            error = o.data.replace(/^Error[^:]*:\s*/, "");
          } else {
            lines.push(o.data);
          }
        }
        output = lines.join("\n");
      } catch (e) {
        error = String(e && e.message || e).replace(/^Error[^:]*:\s*/, "");
      }
      let passed = false;
      if (check && error === null) {
        try {
          passed = await webR.evalRBoolean(
            `isTRUE(tryCatch({\n${check}\n}, error = function(e) FALSE))`, { env });
        } catch (_) { passed = false; }
      }
      return { output, error, passed };
    } finally {
      shelter.purge();
    }
  }

  // ---- Answer checking ----------------------------------------------------------
  // Fill-in answers: ignore spaces, and treat ' and " alike, so "c(1,2)" and
  // "c(1, 2)" both count. Case matters (R cares) unless the question says not.
  function normalizeFill(s, q) {
    let v = String(s || "").trim().replace(/\s+/g, "").replace(/'/g, '"');
    if (q.ignoreCase) v = v.toLowerCase();
    return v;
  }

  function fillIsRight(value, q) {
    if (q.numeric) {
      const n = Number(String(value).replace(/,/g, ""));
      const tol = q.tolerance ?? 1e-9;
      return Number.isFinite(n) && q.answers.some((a) => Math.abs(Number(a) - n) <= tol);
    }
    const v = normalizeFill(value, q);
    return v !== "" && q.answers.some((a) => normalizeFill(a, q) === v);
  }

  function correctAnswerText(q, view) {
    switch (q.type) {
      case "choice": return q.choices[q.answer];
      case "truefalse": return q.answer ? "True" : "False";
      case "fill": return q.answers[0];
      case "order": return q.answer.join(" ");
      case "code": return q.solution || "";
      default: return "";
    }
  }

  // ---- The quiz -------------------------------------------------------------------
  class Quiz {
    constructor(root, bank) {
      this.root = root;
      this.bank = bank;
      this.perSession = Math.min(bank.perSession || 10, bank.questions.length);
      this.minR = bank.minR ?? 3;
      this.root.classList.add("sds-quiz-ready");
      // One live region outside the card (the card is redrawn for every
      // question), so screen readers hear feedback that is added later.
      this.live = el("div", { class: "sds-sr-only", role: "status", "aria-live": "polite" });
      this.root.after(this.live);
      this.showStart();
    }

    // Say something to screen-reader users through the live region.
    announce(text) {
      this.live.textContent = "";
      setTimeout(() => { this.live.textContent = text; }, 60);
    }

    // Pick the session's questions: at least minR R questions if the bank has
    // them, the rest at random, in random order.
    pick() {
      // A question is an R question if it says so ("r": true), or if it's a
      // fill, order or code question that doesn't say otherwise ("r": false).
      const isR = (q) => q.r ?? R_TYPES.includes(q.type);
      if (this.bank.groups) return this.pickAcross(isR);
      const rQs = shuffle(this.bank.questions.filter(isR));
      const take = rQs.slice(0, Math.min(this.minR, rQs.length, this.perSession));
      const rest = shuffle(this.bank.questions.filter((q) => !take.includes(q)));
      return shuffle(take.concat(rest.slice(0, this.perSession - take.length)));
    }

    // A unit quiz: spread the session evenly over the unit's chapters. The R
    // questions come first (minR of them, a chapter at a time), then the rest,
    // always from the chapter with the fewest questions so far (ties at random).
    pickAcross(isR) {
      const pools = this.bank.groups.map((g) => shuffle(g.questions));
      const counts = pools.map(() => 0);
      const chosen = [];
      const fill = (want, limit) => {
        while (chosen.length < limit) {
          const order = shuffle(pools.map((_, i) => i)).sort((a, b) => counts[a] - counts[b]);
          const i = order.find((j) => pools[j].some(want));
          if (i === undefined) break;
          chosen.push(pools[i].splice(pools[i].findIndex(want), 1)[0]);
          counts[i]++;
        }
      };
      fill(isR, Math.min(this.minR, this.perSession));
      fill(() => true, this.perSession);
      return shuffle(chosen);
    }

    // ---- Screens ------------------------------------------------------------------
    showStart() {
      const n = this.perSession;
      this.root.innerHTML = "";
      const card = el("div", { class: "sds-q-card sds-q-intro" }, `
        <div class="sds-q-badge" aria-hidden="true">?</div>
        <h2>${esc(this.bank.title)}</h2>
        ${this.bank.groups ? `<p>Questions from all ${this.bank.groups.length} chapter quizzes in this unit.</p>` : ""}
        <p>${n} questions, one at a time. Anything you miss comes back at the end until you've
          got every one right. Each quiz is a new random set, so take it as often as you like.</p>
        <button type="button" class="sds-q-btn sds-q-primary">Start quiz</button>`);
      card.querySelector("button").addEventListener("click", () => this.start());
      this.root.appendChild(card);
    }

    start() {
      this.session = uuid();
      this.items = this.pick().map((q) => ({ q, missed: false, done: false }));
      this.queue = this.items.slice();
      this.fixing = false;
      this.stats = { correct: 0, incorrect: 0, firstTry: 0, score: 0, streak: 0, bestStreak: 0 };
      if (this.items.some((i) => i.q.type === "code")) getWebR().catch(() => {});   // warm up R
      this.next();
    }

    next() {
      if (!this.queue.length) {
        const missed = this.items.filter((i) => !i.done);
        if (!missed.length) return this.finish();
        if (!this.fixing) {
          this.fixing = true;
          this.queue = shuffle(missed);
          return this.showFixIntro(missed.length);
        }
        this.queue = shuffle(missed);
      }
      this.current = this.queue.shift();
      this.showQuestion(this.current);
    }

    showFixIntro(n) {
      this.root.innerHTML = "";
      this.root.appendChild(this.progressBar());
      const card = el("div", { class: "sds-q-card sds-q-intro" }, `
        <div class="sds-q-badge sds-q-badge-fix" aria-hidden="true">↻</div>
        <h2>Let's fix ${n === 1 ? "the one" : "the " + n} you missed</h2>
        <p>${n === 1 ? "It comes" : "They come"} back now. Keep going until every question is right.</p>
        <button type="button" class="sds-q-btn sds-q-primary">Keep going</button>`);
      const btn = card.querySelector("button");
      btn.addEventListener("click", () => this.next());
      this.root.appendChild(card);
      btn.focus();
    }

    progressBar() {
      const done = this.items.filter((i) => i.done).length;
      const pct = Math.round((done / this.items.length) * 100);
      const wrap = el("div", { class: "sds-q-top" });
      wrap.innerHTML = `
        <div class="sds-q-progress" role="progressbar" aria-valuemin="0" aria-valuemax="${this.items.length}"
             aria-valuenow="${done}" aria-label="Questions answered correctly">
          <span style="width:${pct}%"></span></div>
        <div class="sds-q-count">${done} / ${this.items.length}</div>
        <div class="sds-q-score" title="Your score for this quiz">
          <span class="sds-sr-only">Score ${fmtScore(this.stats.score)}${this.stats.streak > 1 ? ", " + this.stats.streak + " in a row" : ""}</span>
          ${this.stats.streak > 1 ? `<span class="sds-q-streak" aria-hidden="true">\u{1F525}${this.stats.streak}</span>` : ""}
          <span aria-hidden="true">${fmtScore(this.stats.score)}</span></div>`;
      const btn = el("button", { type: "button", class: "sds-q-sound" });
      const label = () => {
        btn.textContent = soundOn ? "\u{1F50A}" : "\u{1F507}";
        btn.setAttribute("aria-pressed", String(soundOn));
        btn.setAttribute("aria-label", soundOn ? "Sound on. Turn sound off" : "Sound off. Turn sound on");
        btn.title = soundOn ? "Turn sound off" : "Turn sound on";
      };
      label();
      btn.addEventListener("click", () => { setSound(!soundOn); label(); if (soundOn) playSound("right"); });
      wrap.appendChild(btn);
      return wrap;
    }

    showQuestion(item) {
      const q = item.q;
      this.root.innerHTML = "";
      this.root.appendChild(this.progressBar());

      const card = el("div", { class: "sds-q-card" });
      if (this.fixing) card.appendChild(el("div", { class: "sds-q-tag" }, "Fix a mistake"));
      if (q.from) card.appendChild(el("div", { class: "sds-q-from" }, "From " + esc(q.from)));
      const promptId = "sds-q-prompt-" + (++promptCounter);
      card.appendChild(el("h2", { class: "sds-q-prompt", id: promptId }, md(q.prompt)));
      const body = el("div", { class: "sds-q-body" });
      card.appendChild(body);

      const footer = el("div", { class: "sds-q-footer" });
      const check = el("button", { type: "button", class: "sds-q-btn sds-q-primary", disabled: "" }, "Check");
      footer.appendChild(check);
      card.appendChild(footer);
      this.root.appendChild(card);

      const ready = (on) => { check.disabled = !on; };
      const answer = this.renderAnswer(q, body, ready, () => { if (!check.disabled) check.click(); }, promptId);

      check.addEventListener("click", async () => {
        check.disabled = true;
        let result;
        try {
          result = await answer.check();
        } catch (e) {
          result = { correct: false, note: "Couldn't check that: " + (e.message || e) };
        }
        if (result.skip) return this.skip(item, footer);
        answer.lock();
        this.grade(item, result, footer);
      });
      answer.focus();
    }

    // Each answer type returns { check(): Promise<{correct, note?}>, lock(), focus() }.
    renderAnswer(q, body, ready, submit, promptId) {
      if (q.code && q.type !== "fill" && q.type !== "code") {
        body.appendChild(el("pre", { class: "sds-q-code" }, `<code>${esc(q.code)}</code>`));
      }
      switch (q.type) {
        case "choice": return this.renderChoice(q, body, ready, submit, shuffle(q.choices.map((c, i) => i)), promptId);
        case "truefalse": return this.renderChoice(q, body, ready, submit, null, promptId);
        case "fill": return this.renderFill(q, body, ready, submit, promptId);
        case "order": return this.renderOrder(q, body, ready, promptId);
        case "code": return this.renderCode(q, body, ready, promptId);
        default: throw new Error("Unknown question type: " + q.type);
      }
    }

    renderChoice(q, body, ready, submit, order, promptId) {
      const options = order
        ? order.map((i) => ({ label: q.choices[i], right: i === q.answer }))
        : [{ label: "True", right: q.answer === true }, { label: "False", right: q.answer === false }];
      // Plain toggle buttons (aria-pressed) in a group named by the question:
      // each is a Tab stop, and the arrow keys move between them too.
      const list = el("div", { class: "sds-q-choices", role: "group", "aria-labelledby": promptId });
      let picked = null;
      const buttons = options.map((opt, n) => {
        const b = el("button", { type: "button", class: "sds-q-choice", "aria-pressed": "false" },
          `<span class="sds-q-key" aria-hidden="true">${n + 1}</span><span>${md(opt.label)}</span><span class="sds-q-mark"></span>`);
        b.addEventListener("click", () => {
          picked = opt;
          buttons.forEach((x) => x.setAttribute("aria-pressed", String(x === b)));
          ready(true);
        });
        b.addEventListener("keydown", (e) => {
          const step = { ArrowDown: 1, ArrowRight: 1, ArrowUp: -1, ArrowLeft: -1 }[e.key];
          if (!step) return;
          e.preventDefault();
          buttons[(n + step + buttons.length) % buttons.length].focus();
        });
        list.appendChild(b);
        return b;
      });
      body.appendChild(list);
      // Number keys pick an answer; Enter checks it. Only while focus is in
      // this quiz, so the keys don't do anything elsewhere on the page.
      const root = this.root;
      const onKey = (e) => {
        if (e.target.closest && e.target.closest("input, textarea")) return;
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        const n = Number(e.key);
        if (n >= 1 && n <= buttons.length && !buttons[0].disabled) { buttons[n - 1].click(); buttons[n - 1].focus(); }
        else if (e.key === "Enter" && picked && !buttons[0].disabled &&
                 !(e.target.closest && e.target.closest('.sds-q-choice[aria-pressed="false"]'))) { e.preventDefault(); submit(); }
      };
      root.addEventListener("keydown", onKey);
      return {
        check: async () => ({ correct: picked.right, answer: picked.label }),
        lock: () => {
          root.removeEventListener("keydown", onKey);
          buttons.forEach((b, i) => {
            b.disabled = true;
            const mark = b.querySelector(".sds-q-mark");
            if (options[i].right) {
              b.classList.add("is-right");
              mark.textContent = options[i] === picked ? "✓ Your answer, correct" : "✓ Correct answer";
            } else if (options[i] === picked) {
              b.classList.add("is-wrong");
              mark.textContent = "✗ Your answer";
            }
          });
        },
        focus: () => buttons[0].focus(),
      };
    }

    renderFill(q, body, ready, submit, promptId) {
      const input = el("input", {
        type: "text", class: "sds-q-input", autocomplete: "off", autocapitalize: "off",
        autocorrect: "off", spellcheck: "false", "aria-label": "Your answer", "aria-describedby": promptId,
      });
      if (q.code && q.code.includes("___")) {
        const [before, after] = q.code.split("___");
        const pre = el("pre", { class: "sds-q-code sds-q-code-fill" });
        const codeEl = el("code");
        codeEl.append(before);
        input.size = Math.max(4, Math.min(24, (q.answers[0] || "").length + 2));
        codeEl.appendChild(input);
        codeEl.append(after);
        pre.appendChild(codeEl);
        body.appendChild(pre);
      } else {
        input.classList.add("sds-q-input-wide");
        body.appendChild(input);
      }
      input.addEventListener("input", () => ready(input.value.trim() !== ""));
      input.addEventListener("keydown", (e) => {
        if (e.key === "Enter") { e.preventDefault(); submit(); }
      });
      return {
        check: async () => ({ correct: fillIsRight(input.value, q), answer: input.value }),
        lock: () => { input.disabled = true; },
        focus: () => input.focus(),
      };
    }

    // Tiles: tap one in the bank to add it to your answer, tap it again to take it back.
    renderOrder(q, body, ready, promptId) {
      const answerLine = el("div", { class: "sds-q-line", role: "group", "aria-label": "Your answer" });
      const bank = el("div", { class: "sds-q-bank", role: "group", "aria-label": "Tiles to choose from" });
      const placeholder = el("span", { class: "sds-q-line-hint" }, "Select the tiles in order");
      answerLine.appendChild(placeholder);
      const quiz = this;
      const tiles = shuffle(q.answer.concat(q.extra || [])).map((text) => {
        const t = el("button", { type: "button", class: "sds-q-tile" }, esc(text));
        t.dataset.text = text;
        t.addEventListener("click", () => {
          const fromBank = t.parentElement === bank;
          // Moving a focused button drops focus to the page, so put it back:
          // on the next tile in the bank, or on the moved tile.
          const siblings = Array.from(t.parentElement.querySelectorAll(".sds-q-tile"));
          const next = siblings[siblings.indexOf(t) + 1] || siblings[siblings.indexOf(t) - 1];
          (fromBank ? answerLine : bank).appendChild(t);
          const any = answerLine.querySelector(".sds-q-tile") !== null;
          placeholder.hidden = any;
          ready(any);
          (next && next !== t ? next : t).focus();
          const sofar = chosen();
          quiz.announce((fromBank ? "Added " : "Removed ") + text + ". Your answer: " +
            (sofar.length ? sofar.join(" ") : "empty") + ".");
        });
        bank.appendChild(t);
        return t;
      });
      body.appendChild(answerLine);
      body.appendChild(bank);
      const chosen = () => Array.from(answerLine.querySelectorAll(".sds-q-tile"), (t) => t.dataset.text);
      return {
        check: async () => ({ correct: chosen().join("\u0000") === q.answer.join("\u0000"), answer: chosen().join(" ") }),
        lock: () => tiles.forEach((t) => { t.disabled = true; }),
        focus: () => { const first = bank.querySelector(".sds-q-tile"); if (first) first.focus(); },
      };
    }

    renderCode(q, body, ready, promptId) {
      const hintId = promptId + "-keys";
      const editor = el("textarea", {
        class: "sds-q-editor", spellcheck: "false", autocapitalize: "off", autocomplete: "off",
        "aria-label": "Your R code", "aria-describedby": promptId + " " + hintId,
        rows: String(Math.max(4, (q.starter || "").split("\n").length + 2)),
      });
      const hint = el("p", { class: "sds-q-keys", id: hintId },
        "Tab adds two spaces. To leave the editor, press Esc and then Tab. Ctrl+Enter runs the code.");
      editor.value = q.starter || "";
      const tools = el("div", { class: "sds-q-tools" });
      const run = el("button", { type: "button", class: "sds-q-btn sds-q-secondary" }, "▶ Run code");
      const status = el("span", { class: "sds-q-status", role: "status" });
      tools.append(run, status);
      const out = el("pre", { class: "sds-q-output", hidden: "" });
      body.append(editor, hint, tools, out);

      // Tab inserts two spaces, except straight after Esc, so keyboard users
      // can always leave the editor. Ctrl/Cmd+Enter runs.
      let escaped = false;
      editor.addEventListener("keydown", (e) => {
        if (e.key === "Escape") { escaped = true; return; }
        const wasEscaped = escaped;
        escaped = false;
        if (e.key === "Tab" && wasEscaped) return;
        if (e.key === "Tab" && !e.shiftKey) {
          e.preventDefault();
          editor.setRangeText("  ", editor.selectionStart, editor.selectionEnd, "end");
        } else if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) {
          e.preventDefault();
          run.click();
        }
      });
      const typed = () => editor.value.trim() !== "" && editor.value.trim() !== (q.starter || "").trim();
      editor.addEventListener("input", () => ready(typed()));

      let rFailed = false;
      const show = (res) => {
        const text = res.error ? (res.output ? res.output + "\n" : "") + "Error: " + res.error : res.output;
        out.hidden = !text;
        out.textContent = text || "";
        out.classList.toggle("has-error", !!res.error);
      };
      const withR = async (fn) => {
        status.textContent = webRPromise ? "Running…" : "Starting R (the first time takes a few seconds)…";
        run.disabled = true;
        try {
          return await fn();
        } catch (e) {
          rFailed = true;
          status.textContent = "";
          out.hidden = false;
          out.classList.add("has-error");
          out.textContent = "R couldn't start in this browser (" + (e.message || e) + "). " +
            "Click Check to skip this question; it won't count against you.";
          ready(true);
          return null;
        } finally {
          run.disabled = false;
          if (!rFailed) status.textContent = "";
        }
      };
      run.addEventListener("click", () => withR(async () => show(await runR(editor.value))));

      return {
        check: async () => {
          if (rFailed) return { skip: true };
          const res = await withR(() => runR(editor.value, q.check));
          if (!res) return { skip: true };
          show(res);
          return {
            correct: res.passed,
            note: res.error ? "Your code stopped with an error, shown above." : null,
          };
        },
        lock: () => { editor.readOnly = true; run.disabled = true; },
        focus: () => {
          editor.focus();
          editor.setSelectionRange(editor.value.length, editor.value.length);
        },
      };
    }

    // ---- After Check -------------------------------------------------------------
    grade(item, result, footer) {
      const q = item.q;
      const firstTry = !item.missed && !this.fixing;
      const earned = points(!!result.correct, this.stats.streak);
      this.stats.score += earned;
      this.stats.streak = result.correct ? this.stats.streak + 1 : 0;
      this.stats.bestStreak = Math.max(this.stats.bestStreak, this.stats.streak);
      if (result.correct) {
        this.stats.correct++;
        if (firstTry) this.stats.firstTry++;
        item.done = true;
      } else {
        this.stats.incorrect++;
        item.missed = true;
      }
      this.lastSave = record("record_chapter_quiz_answer", {
        p_session: this.session, p_chapter: this.bank.id, p_chapter_title: this.bank.title,
        // The label includes the code, so "What does this code print?"
        // questions can be told apart on the admin page.
        p_size: this.items.length, p_question: q.id,
        p_label: q.code ? q.prompt + " " + q.code.replace(/\s*\n\s*/g, "; ") : q.prompt,
        p_correct: !!result.correct, p_first_try: firstTry,
      });
      // Which wrong answer they gave (not for R code questions), for the admin
      // page's Stuck points tab: the most popular wrong answer is usually the
      // misconception to reteach. Saved after the answer itself.
      if (!result.correct && result.answer != null && String(result.answer).trim() !== "") {
        const answerSave = this.lastSave;
        this.lastSave = answerSave.then(() => record("record_quiz_wrong_answer", {
          p_chapter: this.bank.id, p_question: q.id, p_answer: String(result.answer).slice(0, 200),
        }));
      }

      // Update the bar straight away, as Duolingo does.
      const top = this.root.querySelector(".sds-q-top");
      if (top) top.replaceWith(this.progressBar());

      const right = !!result.correct;
      playSound(right ? "right" : "wrong");
      const sheet = el("div", { class: "sds-q-sheet " + (right ? "is-right" : "is-wrong"), role: "status" });
      const bonus = earned - QUIZ_POINTS.right;
      const pts = right
        ? `+${earned} points` + (bonus > 0 ? ` (${this.stats.streak} in a row: +${bonus} bonus)` : "")
        : `${fmtScore(earned)} points`;
      let html = `<div class="sds-q-sheet-title">${right ? "Correct!" : "Not quite"}` +
        ` <span class="sds-q-points">${pts}</span></div>`;
      if (result.note) html += `<p>${esc(result.note)}</p>`;
      if (!right) {
        const ans = correctAnswerText(q);
        // Code answers (fill-ins and R tile questions) are shown as code.
        const asCode = q.type === "fill" || (q.type === "order" && (q.r ?? true));
        if (ans) {
          html += q.type === "code"
            ? `<p>One answer that works:</p><pre class="sds-q-code"><code>${esc(ans)}</code></pre>`
            : asCode
              ? `<p>Correct answer: <code>${esc(ans)}</code></p>`
              : `<p>Correct answer: <strong>${md(ans)}</strong></p>`;
        }
      }
      if (q.explain) html += `<p class="sds-q-explain">${md(q.explain)}</p>`;
      if (!right) html += `<p class="sds-q-later">This one will come back at the end.</p>`;
      sheet.innerHTML = html;

      const cont = el("button", { type: "button", class: "sds-q-btn " + (right ? "sds-q-go" : "sds-q-danger") }, "Continue");
      cont.addEventListener("click", () => this.next());
      footer.replaceChildren(sheet, cont);
      footer.prepend(coach(right ? "happy" : "sad"));
      // The sheet is new, so a live region inside it may not be read; read it
      // through the quiz's own live region, and tie it to Continue as well.
      sheet.removeAttribute("role");
      sheet.id = "sds-q-sheet-" + (++promptCounter);
      cont.setAttribute("aria-describedby", sheet.id);
      this.announce(Array.from(sheet.children, (c) => c.textContent.replace(/\s+/g, " ").trim())
        .filter(Boolean).join(". ").replace(/([.!?])\./g, "$1"));
      if (right && !reduceMotion()) footer.closest(".sds-q-card").classList.add("sds-q-pop");
      cont.focus();
    }

    // R wouldn't load: drop the question from this session without counting it.
    skip(item, footer) {
      this.items = this.items.filter((i) => i !== item);
      this.queue = this.queue.filter((i) => i !== item);
      const sheet = el("div", { class: "sds-q-sheet" },
        `<div class="sds-q-sheet-title">Skipped</div><p>This question needs R, which couldn't start here. It won't count.</p>`);
      const cont = el("button", { type: "button", class: "sds-q-btn sds-q-primary" }, "Continue");
      cont.addEventListener("click", () => this.next());
      footer.replaceChildren(sheet, cont);
      this.announce("Skipped. This question needs R, which couldn't start here. It won't count.");
      cont.focus();
    }

    finish() {
      // Answers are sent one by one as they're given; wait for the last
      // answer and the finish to be saved before loading the leaderboard.
      const saved = Promise.all([this.lastSave, record("record_chapter_quiz_finish", { p_session: this.session })]);
      const s = this.stats;
      const total = s.correct + s.incorrect;
      const success = total ? Math.round((s.correct / total) * 100) : 100;
      const n = this.items.length;
      const level = s.firstTry === n ? "perfect" : success >= 80 ? "great" : "done";
      const headline = { perfect: "Perfect!", great: "Great work!", done: "You did it!" }[level];
      const lines = FINISH_CHEERS[level];
      this.root.innerHTML = "";
      const card = el("div", { class: "sds-q-card sds-q-done" }, `
        <h2>${headline}</h2>
        <p>You answered all ${n} questions correctly.</p>
        <div class="sds-q-streak" hidden></div>
        <div class="sds-q-stats">
          <div class="sds-q-stat-score"><span class="n">${fmtScore(s.score)}</span><span class="l">points</span></div>
          <div><span class="n">${s.bestStreak}</span><span class="l">best streak</span></div>
          <div><span class="n">${s.firstTry}/${n}</span><span class="l">right first try</span></div>
          <div><span class="n">${s.correct}</span><span class="l">correct answers</span></div>
          <div><span class="n">${s.incorrect}</span><span class="l">incorrect answers</span></div>
          <div><span class="n">${success}%</span><span class="l">success</span></div>
        </div>
        <div class="sds-q-board" hidden></div>
        <div class="sds-q-actions">
          <button type="button" class="sds-q-btn sds-q-primary">New quiz</button>
        </div>`);
      card.prepend(coach("finish", lines[Math.floor(Math.random() * lines.length)]));
      const again = card.querySelector("button");
      again.addEventListener("click", () => this.start());
      this.root.appendChild(card);
      again.focus();
      playSound("finish");
      if (!reduceMotion()) confetti(this.root);
      showLeaderboard(card.querySelector(".sds-q-board"), saved);
      showStreak(card.querySelector(".sds-q-streak"), saved, (t) => this.announce(t));
    }
  }

  // ---- Weekly leaderboard ----------------------------------------------------------
  // After a quiz, the top 10 quiz scores in the class this week (weeks end on
  // Friday, Eastern time), from quiz_week_leaderboard() in supabase/setup.sql.
  // Classmates appear as "Classmate" unless they chose to show their name.
  // Only on geog215.org: daveparr.com has no sign-in, so nothing shows there.
  const fmtDay = (d) => new Date(d + "T12:00:00").toLocaleDateString("en-US",
    { weekday: "short", month: "short", day: "numeric" });

  async function showLeaderboard(box, saved) {
    const api = window.sdsProgress;
    if (!box || !api || !api.leaderboard) return;
    await saved;
    const rows = await api.leaderboard().catch(() => null);
    if (!rows || !rows.length || !box.isConnected) return;
    const render = () => {
      const first = rows[0];
      const me = rows.find((r) => r.is_me);
      // The top 10, then the student's own row when they're further down.
      const top = rows.slice(0, 10);
      const mine = me && !top.includes(me) ? me : null;
      const row = (r) => `<li class="${r.is_me ? "is-me" : ""}">
          <span class="sds-q-board-place">${r.place}</span>
          <span class="sds-q-board-name">${esc(r.display_name)}</span>
          <span class="sds-q-board-score">${fmtScore(Number(r.score) || 0)}</span></li>`;
      box.innerHTML = `
        <h3>This week\u2019s leaderboard</h3>
        <p class="sds-q-board-week">${fmtDay(first.week_start)} \u2013 ${fmtDay(first.week_end)} \u00b7 ends Friday night</p>
        <ol class="sds-q-board-list">${top.map(row).join("")}</ol>
        ${mine ? `<p class="sds-q-board-gap" aria-hidden="true">\u22ee</p><ol class="sds-q-board-list">${row(mine)}</ol>` : ""}
        <p class="sds-q-board-note">Points from every chapter and unit quiz you start this week, out of
          ${Number(first.players)} ${Number(first.players) === 1 ? "student" : "students"} who took one.</p>
        ${me && api.showName ? `<label class="sds-q-board-show"><input type="checkbox"${me.name_shown ? " checked" : ""}>
          Show my first name and last initial to classmates</label>` : ""}`;
      const toggle = box.querySelector(".sds-q-board-show input");
      if (toggle) toggle.addEventListener("change", async () => {
        toggle.disabled = true;
        try {
          await api.showName(toggle.checked);
          me.name_shown = toggle.checked;
        } catch (_) {
          toggle.checked = !toggle.checked;
        }
        toggle.disabled = false;
      });
    };
    render();
    box.hidden = false;
  }

  // ---- Daily streak ----------------------------------------------------------------
  // Like Duolingo: how many days in a row the student has finished a quiz
  // (Eastern time). After the first quiz of the day, the finish card shows the
  // flame and the number rolling up from yesterday's streak to today's, with
  // the last seven days as dots. Later quizzes the same day show a small,
  // still line instead. On geog215.org the streak comes from Supabase
  // (quiz_day_streak, section 15 of supabase/setup.sql); on daveparr.com,
  // which has no sign-in, this browser keeps the quiz days itself.
  const STREAK_KEY = "sds-quiz-days";
  const MILESTONES = [7, 14, 30, 50, 100];

  // Today's date in Chapel Hill (YYYY-MM-DD), whatever the student's time zone.
  const easternDay = (date) => new Intl.DateTimeFormat("en-CA",
    { timeZone: "America/New_York", year: "numeric", month: "2-digit", day: "2-digit" }).format(date || new Date());
  const addDays = (day, n) => {
    const d = new Date(day + "T12:00:00Z");
    d.setUTCDate(d.getUTCDate() + n);
    return d.toISOString().slice(0, 10);
  };

  // The same numbers as quiz_day_streak(), from days saved in this browser.
  function localStreak() {
    let days = [];
    try { days = JSON.parse(localStorage.getItem(STREAK_KEY) || "[]"); } catch (_) { days = []; }
    if (!Array.isArray(days)) days = [];
    const today = easternDay();
    let todayCount = 0;
    const counts = {};
    for (const d of days) counts[d.day] = d.n;
    counts[today] = (counts[today] || 0) + 1;
    todayCount = counts[today];
    const list = Object.keys(counts).sort();
    try {
      localStorage.setItem(STREAK_KEY, JSON.stringify(list.slice(-400).map((day) => ({ day, n: counts[day] }))));
    } catch (_) { /* private browsing: the streak just isn't kept */ }
    let best = 0, run = 0, prev = null;
    for (const day of list) {
      run = prev && addDays(prev, 1) === day ? run + 1 : 1;
      best = Math.max(best, run);
      prev = day;
    }
    return {
      day_streak: run, best_day_streak: best, today_quizzes: todayCount, today,
      recent_days: list.filter((d) => d > addDays(today, -7)),
    };
  }

  async function getStreak(saved) {
    const api = window.sdsProgress;
    if (!api) return localStreak();          // daveparr.com: no sign-in
    if (!api.streak) return null;            // an older sign-in gate
    await saved;                             // count the quiz just finished
    return api.streak().catch(() => null);
  }

  const FLAME_SVG = `<svg class="sds-q-flame" viewBox="0 0 64 80" aria-hidden="true">
      <defs>
        <linearGradient id="sds-q-flame-out" x1="0" y1="1" x2="0" y2="0">
          <stop offset="0" stop-color="#e8590c"/><stop offset="1" stop-color="#ff922b"/></linearGradient>
        <linearGradient id="sds-q-flame-in" x1="0" y1="1" x2="0" y2="0">
          <stop offset="0" stop-color="#ffd43b"/><stop offset="1" stop-color="#fff3bf"/></linearGradient>
      </defs>
      <path class="sds-q-flame-outer" fill="url(#sds-q-flame-out)"
        d="M32 2c4 14 22 22 22 44a22 22 0 0 1-44 0c0-10 5-17 10-22 0 8 3 12 7 13-2-13 2-25 5-35z"/>
      <path class="sds-q-flame-inner" fill="url(#sds-q-flame-in)"
        d="M32 38c2 7 12 11 12 22a12 12 0 0 1-24 0c0-6 3-9 6-12 0 4 2 6 4 6-1-6 0-11 2-16z"/>
    </svg>`;

  async function showStreak(box, saved, announce) {
    if (!box) return;
    const st = await getStreak(saved);
    const n = st ? Number(st.day_streak) || 0 : 0;
    if (!n || !box.isConnected) return;
    const today = st.today || easternDay();
    const best = Number(st.best_day_streak) || n;
    const unit = (k) => k === 1 ? "day" : "days";

    // Not the first quiz today: a small reminder only.
    if (Number(st.today_quizzes) !== 1) {
      box.className = "sds-q-streak sds-q-streak-small";
      box.innerHTML = `${FLAME_SVG}<span><strong>${n}-${unit(1)} streak</strong> \u00b7 you've already kept it going today</span>`;
      box.hidden = false;
      return;
    }

    const recent = new Set(st.recent_days || []);
    recent.add(today);
    const dots = Array.from({ length: 7 }, (_, i) => {
      const day = addDays(today, i - 6);
      const name = new Date(day + "T12:00:00Z").toLocaleDateString("en-US", { weekday: "short", timeZone: "UTC" });
      const on = recent.has(day);
      return `<li class="${on ? "is-on" : ""}${day === today ? " is-today" : ""}" style="--i:${i}">
          <span class="sds-q-streak-dot">${on ? "\u2713" : ""}</span><span class="sds-q-streak-wd">${name.slice(0, 2)}</span></li>`;
    }).join("");
    const milestone = MILESTONES.includes(n);
    const message = n === 1
      ? "You started a daily streak! Finish a quiz tomorrow to keep it going."
      : milestone ? `${n} days in a row. That\u2019s a milestone!`
      : n === best ? `${n} days in a row: your longest streak yet!`
      : `${n} days in a row. Come back tomorrow to make it ${n + 1}.`;
    const said = `Daily streak: ${n} ${unit(n)}. ${message}`;
    const short = `Daily streak: ${n} ${unit(n)}.`;

    box.className = "sds-q-streak" + (milestone ? " is-milestone" : "");
    box.innerHTML = `
      <div class="sds-q-streak-main" aria-hidden="true">
        ${FLAME_SVG}
        <span class="sds-q-streak-num"><span class="sds-q-streak-old">${n - 1}</span><span class="sds-q-streak-new">${n}</span></span>
      </div>
      <p class="sds-q-streak-label" aria-hidden="true">day streak!</p>
      <ol class="sds-q-streak-week" aria-hidden="true">${dots}</ol>
      <p class="sds-q-streak-msg">${esc(message)}</p>
      <p class="sds-sr-only">${esc(short)}</p>`;
    box.hidden = false;
    if (!reduceMotion()) {
      box.classList.add("is-animating");
      setTimeout(() => playSound("streak"), 450);
    }
    announce(said);
  }

  // ---- Celebration -----------------------------------------------------------------
  function confetti(host) {
    const canvas = el("canvas", { class: "sds-q-confetti", "aria-hidden": "true" });
    host.appendChild(canvas);
    const ctx = canvas.getContext("2d");
    const dpr = window.devicePixelRatio || 1;
    const w = host.clientWidth, h = Math.max(host.clientHeight, 360);
    canvas.width = w * dpr; canvas.height = h * dpr;
    canvas.style.width = w + "px"; canvas.style.height = h + "px";
    ctx.scale(dpr, dpr);
    const colors = ["#4B9CD3", "#13294B", "#FFD340", "#E95550", "#006D6A", "#2C5080"];
    const bits = Array.from({ length: 140 }, () => ({
      x: w / 2 + (Math.random() - 0.5) * 80, y: h * 0.32,
      vx: (Math.random() - 0.5) * 11, vy: -Math.random() * 11 - 4,
      size: 5 + Math.random() * 6, rot: Math.random() * Math.PI, vr: (Math.random() - 0.5) * 0.3,
      color: colors[Math.floor(Math.random() * colors.length)],
    }));
    const start = performance.now();
    (function frame(now) {
      const t = now - start;
      ctx.clearRect(0, 0, w, h);
      ctx.globalAlpha = Math.max(0, 1 - Math.max(0, t - 1800) / 900);
      for (const b of bits) {
        b.vy += 0.32; b.vx *= 0.99; b.x += b.vx; b.y += b.vy; b.rot += b.vr;
        ctx.save();
        ctx.translate(b.x, b.y); ctx.rotate(b.rot);
        ctx.fillStyle = b.color;
        ctx.fillRect(-b.size / 2, -b.size / 4, b.size, b.size / 2);
        ctx.restore();
      }
      if (t < 2700) requestAnimationFrame(frame); else canvas.remove();
    })(start);
  }

  // ---- Start -------------------------------------------------------------------
  async function getBank(url) {
    const res = await fetch(url, { cache: "no-cache" });
    if (!res.ok) throw new Error("HTTP " + res.status);
    return res.json();
  }

  // A unit bank lists chapter banks ("chapters": [ids]) instead of questions.
  // Their questions are read straight from the chapter banks, so editing a
  // chapter quiz changes the unit quiz too. Question ids get the chapter's id
  // in front (r-basics/interpreted), because two chapters can use the same id.
  async function getUnitBank(bank, url) {
    const base = new URL(url, document.baseURI);
    const banks = await Promise.all(bank.chapters.map((id) => getBank(new URL(id + ".json", base))));
    bank.groups = banks.map((b) => ({
      id: b.id, title: b.title,
      questions: (b.questions || []).map((q) => ({ ...q, id: b.id + "/" + q.id, from: b.title })),
    })).filter((g) => g.questions.length);
    bank.questions = bank.groups.flatMap((g) => g.questions);
    return bank;
  }

  async function init(root) {
    try {
      let bank = await getBank(root.dataset.bank);
      if (Array.isArray(bank.chapters)) bank = await getUnitBank(bank, root.dataset.bank);
      if (!bank.id || !Array.isArray(bank.questions) || !bank.questions.length) {
        throw new Error("the question bank is empty or missing its id");
      }
      new Quiz(root, bank);
    } catch (e) {
      root.innerHTML = `<p class="sds-q-error">Couldn't load this quiz (${esc(e.message || e)}). Try reloading the page.</p>`;
    }
  }

  function boot() { document.querySelectorAll(".sds-quiz[data-bank]").forEach(init); }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", boot);
  else boot();
})();
