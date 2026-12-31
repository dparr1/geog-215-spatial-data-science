/* GEOG 215 Daily Map Puzzle (puzzle.qmd).
 *
 * One puzzle a day, the same for everyone, in three rounds:
 *   1. place       name the country or U.S. state from its outline (6 guesses;
 *                  each wrong guess shows how far off it is and which way to go)
 *   2. projection  name the projection of a world map (4 guesses; each guess
 *                  shows whether its family and what it preserves match)
 *   3. map         spot the biggest problem with a thematic map (2 guesses)
 * Days are Eastern time; puzzle #1 is December 31, 2026. The order of the
 * answers is a fixed shuffle (SEED), so every student gets the same puzzle.
 *
 * Results: saved in this browser (localStorage "sds-puzzle"), and, for a
 * signed-in student on geog215.org, in Supabase (setup.sql section 20) through
 * window.sdsAuth from assets/auth-gate.html. The database keeps the first
 * result for each round, gives the streak and stats on any device, and says
 * how the class did today. Instructors and guests can play; nothing is saved
 * for them in the database.
 *
 * Data in assets/puzzle/: places.json (scripts/make-puzzle-data.cjs),
 * land-110m.json and states-10m.json (Natural Earth via world-atlas and
 * us-atlas), and d3-geo, d3-geo-projection and topojson-client in lib/.
 */
(function () {
  "use strict";

  const root = document.getElementById("sds-puzzle");
  if (!root) return;
  const BASE = new URL(".", (document.currentScript && document.currentScript.src) || location.href).href;
  const STORE = "sds-puzzle";
  const SEED = 21527;
  const FIRST_DAY = "2026-12-31";
  const SVGNS = "http://www.w3.org/2000/svg";
  const MI_PER_KM = 0.621371;
  const reduceMotion = window.matchMedia && matchMedia("(prefers-reduced-motion: reduce)").matches;

  // ---- Small helpers ---------------------------------------------------------
  const el = (tag, attrs, ...kids) => {
    const n = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v == null || v === false) continue;
      if (k === "class") n.className = v;
      else if (k === "text") n.textContent = v;
      else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
      else n.setAttribute(k, v === true ? "" : v);
    }
    kids.flat().forEach((c) => c != null && n.append(c.nodeType ? c : document.createTextNode(c)));
    return n;
  };
  const svgEl = (tag, attrs) => {
    const n = document.createElementNS(SVGNS, tag);
    for (const [k, v] of Object.entries(attrs || {})) if (v != null) n.setAttribute(k, v);
    return n;
  };
  const fmt = (n) => Math.round(n).toLocaleString("en-US");

  // Today's date in Eastern time, as YYYY-MM-DD.
  function easternDay(date) {
    return new Intl.DateTimeFormat("en-CA", { timeZone: "America/New_York",
      year: "numeric", month: "2-digit", day: "2-digit" }).format(date || new Date());
  }
  const dayNumber = (day) => Math.round((Date.parse(day + "T12:00:00Z") - Date.parse(FIRST_DAY + "T12:00:00Z")) / 864e5) + 1;
  const prettyDay = (day) => new Date(day + "T12:00:00").toLocaleDateString("en-US",
    { weekday: "long", month: "long", day: "numeric", year: "numeric" });

  // Seeded shuffle (mulberry32), so the order of answers is the same for all.
  function rng(seed) {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6D2B79F5) >>> 0;
      let t = a;
      t = Math.imul(t ^ (t >>> 15), t | 1);
      t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }
  function shuffled(list, seed) {
    const r = rng(seed), out = list.slice();
    for (let i = out.length - 1; i > 0; i--) {
      const j = Math.floor(r() * (i + 1));
      [out[i], out[j]] = [out[j], out[i]];
    }
    return out;
  }
  const pick = (list, n, seed) => shuffled(list, seed)[((n % list.length) + list.length) % list.length];

  function loadScript(src) {
    return new Promise((resolve, reject) => {
      const s = document.createElement("script");
      s.src = src; s.onload = resolve; s.onerror = () => reject(new Error("Couldn't load " + src));
      document.head.appendChild(s);
    });
  }
  const getJSON = (name) => fetch(BASE + name).then((r) => {
    if (!r.ok) throw new Error("Couldn't load " + name);
    return r.json();
  });

  // ---- Saved games ------------------------------------------------------------
  // { days: { "2027-01-04": { place: {...}, projection: {...}, map: {...} } } }
  function readStore() {
    try { return JSON.parse(localStorage.getItem(STORE) || "{}") || {}; } catch (_) { return {}; }
  }
  function writeStore(s) {
    const days = Object.keys(s.days || {}).sort();
    days.slice(0, Math.max(0, days.length - 400)).forEach((d) => delete s.days[d]);
    try { localStorage.setItem(STORE, JSON.stringify(s)); } catch (_) { /* not saved */ }
  }

  // ---- The three rounds' content -----------------------------------------------
  // Projections: family and what each preserves, for the guess tiles. The
  // d3 function draws it; fit/center/clip make each look as it usually does.
  const CHAPEL_HILL = [-79.05, 35.91];
  const PROJECTIONS = [
    { id: "mercator", name: "Mercator", family: "Cylindrical", keeps: "Shape (conformal)",
      make: () => d3.geoMercator(), fit: "lat85",
      about: "Keeps local shapes and angles, so it's used for navigation and web maps, but sizes grow fast toward the poles: Greenland looks as big as Africa." },
    { id: "equirectangular", name: "Equirectangular (Plate Carrée)", family: "Cylindrical", keeps: "Distance (equidistant)",
      make: () => d3.geoEquirectangular(),
      about: "Longitude and latitude drawn as a plain grid: distances along every meridian are true. Simple, and common for raw global data." },
    { id: "gall-peters", name: "Gall–Peters", family: "Cylindrical", keeps: "Area (equal-area)",
      make: () => d3.geoCylindricalEqualArea().parallel(45),
      about: "Shows every country at its true relative size, but stretches shapes: tropical countries look tall and thin." },
    { id: "miller", name: "Miller", family: "Cylindrical", keeps: "Nothing exactly (compromise)",
      make: () => d3.geoMiller(),
      about: "A softened Mercator that can show the poles. It keeps neither shapes nor areas exactly." },
    { id: "robinson", name: "Robinson", family: "Pseudocylindrical", keeps: "Nothing exactly (compromise)",
      make: () => d3.geoRobinson(),
      about: "Made to simply look right for world maps, balancing every kind of distortion. National Geographic used it for years." },
    { id: "mollweide", name: "Mollweide", family: "Pseudocylindrical", keeps: "Area (equal-area)",
      make: () => d3.geoMollweide(),
      about: "An equal-area ellipse, popular for global data such as maps of the sky and climate." },
    { id: "sinusoidal", name: "Sinusoidal", family: "Pseudocylindrical", keeps: "Area (equal-area)",
      make: () => d3.geoSinusoidal(),
      about: "Equal-area with straight parallels and curved meridians. NASA's MODIS satellite tiles use it." },
    { id: "equal-earth", name: "Equal Earth", family: "Pseudocylindrical", keeps: "Area (equal-area)",
      make: () => d3.geoEqualEarth(),
      about: "A modern (2018) equal-area world map made to look like the Robinson." },
    { id: "natural-earth", name: "Natural Earth", family: "Pseudocylindrical", keeps: "Nothing exactly (compromise)",
      make: () => d3.geoNaturalEarth1(),
      about: "A compromise world map with rounded corners, close to the Robinson." },
    { id: "goode", name: "Goode homolosine (interrupted)", family: "Pseudocylindrical", keeps: "Area (equal-area)",
      make: () => d3.geoInterruptedHomolosine(),
      about: "Cut in the oceans so the continents keep their shapes better, while keeping true areas." },
    { id: "winkel", name: "Winkel tripel", family: "Other (modified azimuthal)", keeps: "Nothing exactly (compromise)",
      make: () => d3.geoWinkel3(),
      about: "National Geographic's world map since 1998: low distortion of area, distance and direction together." },
    { id: "orthographic", name: "Orthographic", family: "Azimuthal", keeps: "Nothing (a view of the globe)",
      make: () => d3.geoOrthographic().rotate([-CHAPEL_HILL[0], -CHAPEL_HILL[1]]),
      about: "The globe as seen from far out in space: only one hemisphere shows. Here it's centered on Chapel Hill." },
    { id: "azimuthal-equidistant", name: "Azimuthal equidistant", family: "Azimuthal", keeps: "Distance (equidistant)",
      make: () => d3.geoAzimuthalEquidistant().rotate([-CHAPEL_HILL[0], -CHAPEL_HILL[1]]),
      about: "Distances and directions from the center (Chapel Hill here) are true. The UN logo uses it centered on the North Pole." },
    { id: "azimuthal-equal-area", name: "Lambert azimuthal equal-area", family: "Azimuthal", keeps: "Area (equal-area)",
      make: () => d3.geoAzimuthalEqualArea().rotate([-CHAPEL_HILL[0], -CHAPEL_HILL[1]]),
      about: "Equal-area and centered on one point (Chapel Hill here); the whole world fits in a circle." },
    { id: "stereographic", name: "Stereographic", family: "Azimuthal", keeps: "Shape (conformal)",
      make: () => d3.geoStereographic().rotate([-CHAPEL_HILL[0], -CHAPEL_HILL[1]]).clipAngle(120), fit: "clip",
      about: "Conformal and centered on a point (Chapel Hill here); often used for polar maps." },
    { id: "gnomonic", name: "Gnomonic", family: "Azimuthal", keeps: "Nothing (great circles are straight)",
      make: () => d3.geoGnomonic().rotate([-CHAPEL_HILL[0], -CHAPEL_HILL[1]]).clipAngle(60), fit: "clip",
      about: "Every straight line is a great circle, the shortest route, so navigators plan routes on it. Less than half the world fits." },
    { id: "albers", name: "Albers equal-area conic", family: "Conic", keeps: "Area (equal-area)",
      make: () => d3.geoConicEqualArea().parallels([29.5, 45.5]).rotate([96, 0]), fit: "conic",
      about: "The usual projection for maps of the lower 48 states (standard parallels 29.5° and 45.5° N), because it keeps areas true." },
    { id: "lambert-conic", name: "Lambert conformal conic", family: "Conic", keeps: "Shape (conformal)",
      make: () => d3.geoConicConformal().parallels([33, 45]).rotate([96, 0]), fit: "conic",
      about: "Conformal and conic: used for aviation charts and many State Plane zones, including North Carolina's." },
    { id: "equidistant-conic", name: "Equidistant conic", family: "Conic", keeps: "Distance (equidistant)",
      make: () => d3.geoConicEquidistant().parallels([20, 60]).rotate([96, 0]), fit: "conic",
      about: "Distances along every meridian are true. Common in atlases for mid-latitude countries." },
  ];

  // State data for the map round, checked against the Census Bureau on
  // Dec 31 2026: 2020 Census resident population (apportionment Table 2) and
  // land area in square miles (2010 Census State Area Measurements), for the
  // 50 states (D.C. is left out: at about 11,000
  // people per square mile it would swamp every legend).
  const STATE_DATA = {
    "Alabama": [5024279, 50645], "Alaska": [733391, 570641], "Arizona": [7151502, 113594],
    "Arkansas": [3011524, 52035], "California": [39538223, 155779], "Colorado": [5773714, 103642],
    "Connecticut": [3605944, 4842], "Delaware": [989948, 1949],
    "Florida": [21538187, 53625], "Georgia": [10711908, 57513], "Hawaii": [1455271, 6423],
    "Idaho": [1839106, 82643], "Illinois": [12812508, 55519], "Indiana": [6785528, 35826],
    "Iowa": [3190369, 55857], "Kansas": [2937880, 81759], "Kentucky": [4505836, 39486],
    "Louisiana": [4657757, 43204], "Maine": [1362359, 30843], "Maryland": [6177224, 9707],
    "Massachusetts": [7029917, 7800], "Michigan": [10077331, 56539], "Minnesota": [5706494, 79627],
    "Mississippi": [2961279, 46923], "Missouri": [6154913, 68742], "Montana": [1084225, 145546],
    "Nebraska": [1961504, 76824], "Nevada": [3104614, 109781], "New Hampshire": [1377529, 8953],
    "New Jersey": [9288994, 7354], "New Mexico": [2117522, 121298], "New York": [20201249, 47126],
    "North Carolina": [10439388, 48618], "North Dakota": [779094, 69001], "Ohio": [11799448, 40861],
    "Oklahoma": [3959353, 68595], "Oregon": [4237256, 95988], "Pennsylvania": [13002700, 44743],
    "Rhode Island": [1097379, 1034], "South Carolina": [5118425, 30061], "South Dakota": [886667, 75811],
    "Tennessee": [6910840, 41235], "Texas": [29145505, 261232], "Utah": [3271616, 82170],
    "Vermont": [643077, 9217], "Virginia": [8631393, 39490], "Washington": [7705281, 66456],
    "West Virginia": [1793716, 24038], "Wisconsin": [5893718, 54158], "Wyoming": [576851, 97093],
  };
  const CENSUS_REGION = {
    Northeast: "Connecticut Maine Massachusetts New_Hampshire Rhode_Island Vermont New_Jersey New_York Pennsylvania",
    Midwest: "Illinois Indiana Michigan Ohio Wisconsin Iowa Kansas Minnesota Missouri Nebraska North_Dakota South_Dakota",
    South: "Delaware Florida Georgia Maryland North_Carolina South_Carolina Virginia District_of_Columbia West_Virginia Alabama Kentucky Mississippi Tennessee Arkansas Louisiana Oklahoma Texas",
    West: "Arizona Colorado Idaho Montana Nevada New_Mexico Utah Wyoming Alaska California Hawaii Oregon Washington",
  };
  const regionOf = {};
  Object.entries(CENSUS_REGION).forEach(([r, s]) => s.split(" ").forEach((n) => (regionOf[n.replace(/_/g, " ")] = r)));

  const BLUES5 = ["#eff3ff", "#bdd7e7", "#6baed6", "#3182bd", "#08519c"];
  const pop = (n) => STATE_DATA[n] && STATE_DATA[n][0];
  const density = (n) => STATE_DATA[n] && STATE_DATA[n][0] / STATE_DATA[n][1];
  const blueShades = (k) => Array.from({ length: k }, (_, i) => `hsl(210, ${55 + 30 * i / (k - 1)}%, ${95 - 70 * i / (k - 1)}%)`);

  // Map round: each map has exactly one big problem. `flaw` is the right
  // answer; the other choices are other maps' problems, which aren't true here.
  // `label` is the short name saved with results (admin page, Map puzzle tab).
  // Chapter links point to where the idea is taught.
  const THEMATIC = "chapters/thematic-maps-tmap.html";
  const CRS = "chapters/location-coordinate-systems.html";
  const MAPS = [
    { id: "raw-counts", label: "Raw counts instead of density", title: "How crowded is each state?", value: pop, unit: "People",
      flaw: "It maps total people, not people per square mile, so big states look crowded.",
      hint: "Look at what the legend counts, and compare it with the question in the title.",
      explain: "A choropleth colors whole areas, so it should show a rate or density (people per square mile), not a raw count. Raw counts make big, populous states look \u201ccrowded\u201d. Divide by area first, or show counts with proportional symbols.",
      link: THEMATIC },
    { id: "mercator", label: "Mercator projection", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.", projection: "mercator",
      flaw: "Its Mercator projection makes Alaska look far bigger than it is, so the lightest color dominates.",
      hint: "Compare Alaska's size with Texas. Which projection is this?",
      explain: "Mercator inflates areas toward the poles, and on a choropleth big areas grab the eye. Choropleths need an equal-area projection, such as Albers equal-area conic for the United States.",
      link: CRS },
    { id: "rainbow", label: "Rainbow palette", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.",
      palette: ["#e41a1c", "#ff7f00", "#ffff33", "#4daf4a", "#377eb8"],
      flaw: "Its rainbow colors have no natural light-to-dark order, so you can't tell high from low.",
      hint: "Without the legend, could you say whether yellow is more or less than green?",
      explain: "Ordered data (low to high) needs a sequential palette that goes from light to dark. A rainbow has no order readers can see, and its bright yellow band pops out for no reason.",
      link: THEMATIC },
    { id: "diverging", label: "Diverging palette, no midpoint", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.",
      palette: ["#ca0020", "#f4a582", "#f7f7f7", "#92c5de", "#0571b0"],
      flaw: "It uses a diverging (red\u2013white\u2013blue) palette, but the data has no meaningful middle value.",
      hint: "What does the white middle class stand for?",
      explain: "Diverging palettes are for data with a meaningful midpoint, such as change above and below zero or above and below the national average. Plain density goes one way, from low to high, so it needs a sequential palette.",
      link: THEMATIC },
    { id: "equal-interval", label: "Equal-interval classes on skewed data", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.", method: "equal",
      flaw: "Its equal-interval classes put almost every state in the lightest class, because a few states are far denser.",
      hint: "Count how many states are in each class.",
      explain: "When data is very skewed (New Jersey has about 1,260 people per square mile and Alaska about 1), equal-interval classes leave most areas in one class. Quantile or natural breaks (Jenks) classes show the differences.",
      link: THEMATIC },
    { id: "no-legend", label: "No legend", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.", legend: "none",
      flaw: "There's no legend, so you can't tell what the colors mean.",
      hint: "How many people per square mile does the darkest blue mean?",
      explain: "Every thematic map needs a legend that says what each color stands for, with units, and a source.",
      link: THEMATIC },
    { id: "reversed", label: "Dark means less", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.",
      palette: BLUES5.slice().reverse(),
      flaw: "Darker colors mean fewer people per square mile, but readers expect darker to mean more.",
      hint: "Read the legend from top to bottom. Is New Jersey dark or light?",
      explain: "Readers assume darker means more. Flipping that makes empty Alaska and Wyoming look like the busiest states. Use light for low values and dark for high ones.",
      link: THEMATIC },
    { id: "too-many", label: "Too many classes (12)", title: "People per square mile, 2020", value: density, unit: "People per sq. mi.", classes: 12,
      flaw: "Twelve shades of one color are too many to tell apart.",
      hint: "Try to find which class a state is in by matching its color to the legend.",
      explain: "People can match about 5 to 7 shades of one color to a legend. With more, readers can't tell which class a state is in. Use fewer classes.",
      link: THEMATIC },
    { id: "red-green", label: "Red next to green", title: "Census regions", categorical: true,
      flaw: "Two neighboring regions are red and green, which many color-blind readers can't tell apart.",
      hint: "About 1 in 12 men has red\u2013green color blindness.",
      explain: "Red\u2013green color blindness affects about 8% of men. Avoid putting red and green side by side; use palettes made to be color-blind safe (ColorBrewer marks them), and check your map with a simulator.",
      link: THEMATIC },
    { id: "lower48", label: "Alaska and Hawaii left out", title: "People per square mile in the United States, 2020", value: density, unit: "People per sq. mi.", lower48: true,
      flaw: "It leaves out Alaska and Hawaii but calls itself a map of the United States.",
      hint: "Count the states.",
      explain: "A map titled \u201cthe United States\u201d should show all 50 states (Alaska and Hawaii are usually shown as insets), or say \u201ccontiguous United States\u201d or \u201clower 48\u201d in the title.",
      link: THEMATIC },
  ];

  // ---- Today's puzzle ------------------------------------------------------------
  let places = null, land = null, statesTopo = null;
  const state = { day: easternDay(), practice: false, n: 0, rounds: {}, saved: {}, current: 0, remote: null };

  function puzzleFor(n) {
    const stateDay = n % 3 === 0;   // every third day is a U.S. state
    const answers = stateDay ? places.states : places.countries.filter((c) => places.answerSet.has(c[0]));
    // Count country days and state days separately, so neither list repeats
    // until every place in it has come up once.
    const index = stateDay ? Math.floor(n / 3) : n - Math.floor(n / 3);
    const place = pick(answers, index, SEED + (stateDay ? 2 : 1));
    const projection = pick(PROJECTIONS, n, SEED + 3);
    const map = pick(MAPS, n, SEED + 4);
    // Three wrong choices for the map round, the same for everyone today.
    const others = shuffled(MAPS.filter((m) => m.id !== map.id), SEED + 5 + n).slice(0, 3);
    const choices = shuffled([map, ...others], SEED + 6 + n).map((m) => ({ id: m.id, text: m.flaw }));
    return { n, stateDay, place, projection, map, choices };
  }

  // ---- Start ---------------------------------------------------------------------
  async function start() {
    root.innerHTML = "";
    root.append(el("p", { class: "pz-loading", text: "Loading today's puzzle\u2026" }));
    try {
      await loadScript(BASE + "lib/d3-array.min.js");
      await loadScript(BASE + "lib/d3-geo.min.js");
      await Promise.all([loadScript(BASE + "lib/d3-geo-projection.min.js"), loadScript(BASE + "lib/topojson-client.min.js")]);
      const [p, l, s] = await Promise.all([getJSON("places.json"), getJSON("land-110m.json"), getJSON("states-10m.json")]);
      places = p;
      // Each outline is its own small TopoJSON (scripts/make-puzzle-data.cjs).
      const toMap = (o) => new Map(Object.entries(o).map(([n, t]) => [n, topojson.feature(t, t.objects.f)]));
      places.countryShapes = toMap(p.shapes.countries);
      places.stateShapes = toMap(p.shapes.states);
      places.answerSet = new Set(places.countryShapes.keys());
      land = topojson.feature(l, l.objects.land);
      statesTopo = s;
    } catch (e) {
      root.innerHTML = "";
      root.append(el("p", { class: "pz-error", text: "Sorry, the puzzle didn't load (" + e.message + "). Check your connection and reload the page." }));
      return;
    }
    // puzzle.html#puzzle=12 plays puzzle #12 as practice (to preview a day).
    const m = location.hash.match(/puzzle=(-?\d+)/);
    newGame(!!m, m ? Number(m[1]) : null);
    whenSignedIn();
  }

  function newGame(practice, n) {
    state.practice = practice;
    state.day = easternDay();
    state.n = practice ? (n != null ? n : 1000 + Math.floor(Math.random() * 100000)) : dayNumber(state.day);
    state.puzzle = puzzleFor(state.n);
    const saved = practice ? {} : ((readStore().days || {})[state.day] || {});
    state.rounds = {
      place: saved.place || { guesses: [], done: false, solved: false },
      projection: saved.projection || { guesses: [], done: false, solved: false },
      map: saved.map || { guesses: [], done: false, solved: false },
    };
    const firstOpen = ["place", "projection", "map"].findIndex((k) => !state.rounds[k].done);
    state.current = firstOpen < 0 ? 3 : firstOpen;
    if (!practice && state.remote) mergeRemote(); else render();
  }

  function saveLocal() {
    if (state.practice) return;
    const s = readStore();
    s.days = s.days || {};
    s.days[state.day] = state.rounds;
    writeStore(s);
  }

  // ---- Database (signed-in students on geog215.org) ------------------------------
  function auth() { return window.sdsAuth && window.sdsAuth.client ? window.sdsAuth : null; }

  function whenSignedIn() {
    const go = () => refreshRemote().then(() => { if (!state.practice) mergeRemote(); });
    if (auth()) go();
    else document.addEventListener("sds:unlocked", go, { once: true });
  }

  async function refreshRemote() {
    const a = auth();
    if (!a) return null;
    const { data, error } = await a.client.rpc("my_puzzle_stats", { p_course: a.course });
    if (error) { console.warn("Puzzle stats not loaded:", error.message); return null; }
    state.remote = (data && data[0]) || null;
    return state.remote;
  }

  // Rounds already played today on another device count here too.
  function mergeRemote() {
    const r = state.remote;
    if (!r || !r.today_rounds || r.today !== state.day) { render(); return; }
    let changed = false;
    for (const [round, res] of Object.entries(r.today_rounds)) {
      const mine = state.rounds[round];
      if (mine && !mine.done) {
        state.rounds[round] = { guesses: Array.isArray(res.detail) ? res.detail : [], done: true,
          solved: !!res.solved, count: res.guesses, fromServer: true };
        changed = true;
      }
      state.saved[round] = true;
    }
    if (changed) {
      saveLocal();
      const firstOpen = ["place", "projection", "map"].findIndex((k) => !state.rounds[k].done);
      state.current = firstOpen < 0 ? 3 : firstOpen;
    }
    render();
  }

  function recordRound(round, answer) {
    if (state.practice) return;
    const a = auth();
    const r = state.rounds[round];
    if (!a || state.saved[round]) return;
    state.saved[round] = true;
    a.client.rpc("record_puzzle_result", {
      p_day: state.day, p_round: round, p_answer: answer, p_guesses: r.guesses.length,
      p_solved: r.solved, p_detail: r.guesses.map(String).slice(0, 6), p_course: a.course,
    }).then(({ error }) => { if (error) console.warn("Puzzle result not saved:", error.message); });
  }

  // ---- Page ----------------------------------------------------------------------
  const ROUNDS = [
    { key: "place", label: "Place", icon: "\ud83d\udccd", max: 6 },
    { key: "projection", label: "Projection", icon: "\ud83c\udf10", max: 4 },
    { key: "map", label: "Map mistake", icon: "\ud83d\udd0d", max: 2 },
  ];

  function render() {
    // Keep a half-typed guess (and focus) when the page redraws, for example
    // when the saved results arrive from the database.
    const typing = document.getElementById("pz-place-input");
    const typed = typing ? typing.value : "";
    const hadFocus = typing && document.activeElement === typing;
    renderPage();
    const input = document.getElementById("pz-place-input");
    if (input && typed && !input.value) input.value = typed;
    if (input && hadFocus) input.focus();
  }

  function renderPage() {
    root.innerHTML = "";
    const p = state.puzzle;
    const head = el("div", { class: "pz-head" },
      el("div", null,
        el("div", { class: "pz-title" }, state.practice ? (p.n < 1000 ? `Practice: puzzle #${p.n}` : "Practice puzzle") : `Puzzle #${p.n}`),
        el("div", { class: "pz-date" }, state.practice ? "Just for practice: not saved, no streak." : prettyDay(state.day))),
      streakChip());
    const steps = el("ol", { class: "pz-steps", "aria-label": "Rounds" },
      ROUNDS.map((r, i) => {
        const res = state.rounds[r.key];
        const status = res.done ? (res.solved ? "solved" : "missed") : i === state.current ? "current" : "todo";
        return el("li", { class: "pz-step " + status },
          el("button", { type: "button", disabled: !res.done && i !== state.current,
            "aria-current": i === state.current ? "step" : null,
            onclick: () => { state.current = i; render(); } },
            el("span", { class: "pz-step-icon", "aria-hidden": "true" }, res.done ? (res.solved ? "\u2713" : "\u2715") : String(i + 1)),
            el("span", null, r.label,
              el("span", { class: "visually-hidden" }, res.done ? (res.solved ? " (solved)" : " (missed)") : ""))));
      }),
      el("li", { class: "pz-step " + (state.current === 3 ? "current" : allDone() ? "solved" : "todo") },
        el("button", { type: "button", disabled: !allDone(), onclick: () => { state.current = 3; render(); } },
          el("span", { class: "pz-step-icon", "aria-hidden": "true" }, "\u2605"), el("span", null, "Results"))));
    const body = el("div", { class: "pz-card", tabindex: "-1" });
    root.append(head, steps, body);
    if (state.current === 0) renderPlace(body);
    else if (state.current === 1) renderProjection(body);
    else if (state.current === 2) renderMap(body);
    else renderResults(body);
  }

  const allDone = () => ROUNDS.every((r) => state.rounds[r.key].done);

  function streakChip() {
    const r = state.remote;
    const n = r ? r.day_streak : localStreak();
    if (state.practice || !n) return null;
    return el("div", { class: "pz-streak", title: "Days in a row with all three rounds played" },
      el("span", { "aria-hidden": "true" }, "\ud83d\udd25"), ` ${n}-day streak`);
  }

  // Streak from this browser's saved days (used when not signed in).
  function localStreak() {
    const days = readStore().days || {};
    const full = (d) => days[d] && ["place", "projection", "map"].every((k) => days[d][k] && days[d][k].done);
    let d = new Date(state.day + "T12:00:00Z");
    if (!full(state.day)) d = new Date(d.getTime() - 864e5);
    let n = 0;
    while (full(d.toISOString().slice(0, 10))) { n++; d = new Date(d.getTime() - 864e5); }
    return n;
  }

  function nextButton(i) {
    const res = state.rounds[ROUNDS[i].key];
    if (!res.done) return null;
    const last = i === 2;
    return el("button", { type: "button", class: "pz-btn pz-next",
      onclick: () => {
        const nextOpen = ROUNDS.findIndex((r) => !state.rounds[r.key].done);
        state.current = nextOpen < 0 ? 3 : nextOpen;
        render();
        focusCard();
      } }, last || allDone() ? "See your results \u2192" : "Next round \u2192");
  }
  function focusCard() { const c = root.querySelector(".pz-card"); if (c) c.focus({ preventScroll: false }); }

  function announce(text) {
    let live = root.querySelector(".pz-live");
    if (!live) { live = el("div", { class: "visually-hidden pz-live", "aria-live": "polite" }); root.append(live); }
    live.textContent = "";
    setTimeout(() => (live.textContent = text), 50);
  }

  // ---- Round 1: name the place -------------------------------------------------------
  function placeInfo(name) {
    const list = state.puzzle.stateDay ? places.states : places.countries;
    return list.find((c) => c[0] === name);
  }

  // Bearing from a to b, degrees clockwise from north.
  function bearing(a, b) {
    const r = Math.PI / 180;
    const y = Math.sin((b[0] - a[0]) * r) * Math.cos(b[1] * r);
    const x = Math.cos(a[1] * r) * Math.sin(b[1] * r) - Math.sin(a[1] * r) * Math.cos(b[1] * r) * Math.cos((b[0] - a[0]) * r);
    return (Math.atan2(y, x) / r + 360) % 360;
  }
  const COMPASS = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"];
  const ARROWS = ["\u2b06\ufe0f", "\u2197\ufe0f", "\u27a1\ufe0f", "\u2198\ufe0f", "\u2b07\ufe0f", "\u2199\ufe0f", "\u2b05\ufe0f", "\u2196\ufe0f"];

  function placeFeedback(guess) {
    const p = state.puzzle.place;
    const g = placeInfo(guess);
    const km = d3.geoDistance([g[1], g[2]], [p[1], p[2]]) * 6371;
    const deg = bearing([g[1], g[2]], [p[1], p[2]]);
    const maxKm = state.puzzle.stateDay ? 5000 : 20015;
    return { km, deg, dir: Math.round(deg / 45) % 8, close: Math.max(0, Math.round(100 * (1 - km / maxKm))) };
  }

  function silhouette(feature, size) {
    const svg = svgEl("svg", { viewBox: `0 0 ${size} ${size}`, class: "pz-shape", role: "img",
      "aria-label": "Outline of the mystery " + (state.puzzle.stateDay ? "state" : "country") });
    const c = d3.geoCentroid(feature);
    const proj = d3.geoOrthographic().rotate([-c[0], -c[1]]).fitExtent([[12, 12], [size - 12, size - 12]], feature);
    svg.append(svgEl("path", { d: d3.geoPath(proj)(feature), class: "pz-shape-fill" }));
    return svg;
  }

  // Where the answer is, after the round: a world (or U.S.) map with a marker.
  function locator(p) {
    const W = 480, H = state.puzzle.stateDay ? 300 : 250;
    const svg = svgEl("svg", { viewBox: `0 0 ${W} ${H}`, class: "pz-locator", role: "img",
      "aria-label": "Map showing where " + p[0] + " is" });
    if (state.puzzle.stateDay) {
      const all = topojson.feature(statesTopo, statesTopo.objects.states);
      const proj = d3.geoAlbersUsa().fitExtent([[6, 6], [W - 6, H - 6]], all);
      const path = d3.geoPath(proj);
      all.features.forEach((f) => svg.append(svgEl("path", { d: path(f) || "",
        class: f.properties.name === p[0] ? "pz-loc-hit" : "pz-loc-land" })));
    } else {
      const proj = d3.geoEqualEarth().fitExtent([[6, 6], [W - 6, H - 6]], { type: "Sphere" });
      const path = d3.geoPath(proj);
      svg.append(svgEl("path", { d: path({ type: "Sphere" }), class: "pz-loc-sea" }));
      svg.append(svgEl("path", { d: path(land), class: "pz-loc-land" }));
      const f = places.countryShapes.get(p[0]);
      if (f) svg.append(svgEl("path", { d: path(f), class: "pz-loc-hit" }));
      const xy = proj([p[1], p[2]]);
      if (xy) svg.append(svgEl("circle", { cx: xy[0], cy: xy[1], r: 9, class: "pz-loc-ring" }));
    }
    return svg;
  }

  function renderPlace(card) {
    const p = state.puzzle.place;
    const res = state.rounds.place;
    const kind = state.puzzle.stateDay ? "U.S. state" : "country";
    const shapes = state.puzzle.stateDay ? places.stateShapes : places.countryShapes;
    card.append(el("h2", null, `Round 1: Which ${kind} is this?`),
      el("p", { class: "pz-help" }, `You have 6 guesses. After each wrong one you'll see how far the mystery ${kind} is from your guess (center to center), which way to go, and how close you are.`),
      el("div", { class: "pz-shape-wrap" }, silhouette(shapes.get(p[0]), 300)));
    const table = el("div", { class: "pz-guesses", role: "list" });
    for (let i = 0; i < 6; i++) {
      const g = res.guesses[i];
      if (!g) { table.append(el("div", { class: "pz-row empty", role: "listitem", "aria-label": "Guess " + (i + 1) + ": not used" })); continue; }
      if (g === p[0]) {
        table.append(el("div", { class: "pz-row right", role: "listitem" },
          el("span", { class: "pz-g-name" }, g), el("span", { class: "pz-g-dist" }, "You got it!"),
          el("span", { class: "pz-g-dir", "aria-hidden": "true" }, "\ud83c\udf89"), el("span", { class: "pz-g-pct" }, "100%")));
        continue;
      }
      const f = placeFeedback(g);
      table.append(el("div", { class: "pz-row", role: "listitem",
        "aria-label": `${g}: ${fmt(f.km * MI_PER_KM)} miles away; go ${COMPASS[f.dir]}; ${f.close}% close` },
        el("span", { class: "pz-g-name" }, g),
        el("span", { class: "pz-g-dist" }, `${fmt(f.km * MI_PER_KM)} mi`),
        el("span", { class: "pz-g-dir", title: "Go " + COMPASS[f.dir] },
          el("span", { class: "pz-arrow", style: `transform: rotate(${Math.round(f.deg)}deg)` }, "\u2191")),
        el("span", { class: "pz-g-pct" }, f.close + "%")));
    }
    card.append(table);

    if (!res.done) {
      const misses = res.guesses.length;
      if (misses >= 3) {
        const region = p[3];
        card.append(el("p", { class: "pz-hint" }, el("strong", null, "Hint: "),
          state.puzzle.stateDay ? `it's in the ${region} (a Census region).` : `it's in ${region}.`));
      }
      const listId = "pz-place-list";
      const names = (state.puzzle.stateDay ? places.states : places.countries).map((c) => c[0]);
      const input = el("input", { id: "pz-place-input", type: "text", list: listId, autocomplete: "off",
        placeholder: `Type a ${kind}\u2026`, "aria-describedby": "pz-place-msg" });
      const msg = el("p", { id: "pz-place-msg", class: "pz-msg", "aria-live": "polite" });
      const form = el("form", { class: "pz-form", onsubmit: (ev) => {
        ev.preventDefault();
        const name = matchName(input.value, names);
        if (!name) { msg.textContent = `Pick a ${kind} from the list.`; return; }
        if (res.guesses.includes(name)) { msg.textContent = `You already guessed ${name}.`; return; }
        res.guesses.push(name);
        input.value = "";
        if (name === p[0]) { res.solved = true; res.done = true; }
        else if (res.guesses.length >= 6) res.done = true;
        saveLocal();
        if (res.done) recordRound("place", p[0]);
        render();
        const f = name === p[0] ? null : placeFeedback(name);
        announce(name === p[0] ? `Right! It's ${p[0]}.` : res.done ? `Out of guesses. It was ${p[0]}.`
          : `${name} is ${fmt(f.km * MI_PER_KM)} miles away. Go ${COMPASS[f.dir]}. ${6 - res.guesses.length} guesses left.`);
        const again = document.getElementById("pz-place-input");
        if (again) again.focus();
      } },
        el("label", { for: "pz-place-input", class: "visually-hidden" }, `Your guess (${kind})`),
        input,
        el("datalist", { id: listId }, names.map((n) => el("option", { value: n }))),
        el("button", { type: "submit", class: "pz-btn" }, `Guess (${6 - misses} left)`));
      card.append(form, msg);
    } else {
      card.append(el("div", { class: "pz-reveal " + (res.solved ? "right" : "wrong") },
        el("p", null, res.solved ? `\ud83c\udf89 Yes! It's ${p[0]}, in ${res.guesses.length} ${res.guesses.length === 1 ? "guess" : "guesses"}.`
          : `It was ${p[0]}.`), locator(p)), nextButton(0));
    }
  }

  // Accepts "turkey", "Burma", "czech republic", "ivory coast" and so on.
  function matchName(text, names) {
    const t = text.trim().toLowerCase().replace(/\s+/g, " ");
    if (!t) return null;
    for (const n of names) {
      const full = n.toLowerCase();
      if (full === t) return n;
      const m = full.match(/^(.*?) \((.*)\)$/);
      if (m && (m[1] === t || m[2] === t)) return n;
    }
    const alias = { "usa": "United States", "us": "United States", "united states of america": "United States",
      "uk": "United Kingdom", "great britain": "United Kingdom", "britain": "United Kingdom", "england": "United Kingdom",
      "drc": "Democratic Republic of the Congo", "congo": "Republic of the Congo", "swaziland": "Eswatini",
      "uae": "United Arab Emirates", "holland": "Netherlands", "macedonia": "North Macedonia" };
    return alias[t] && names.includes(alias[t]) ? alias[t] : null;
  }

  // ---- Round 2: name the projection --------------------------------------------------
  function drawProjection(def, opts) {
    const W = 560, H = 340;
    const svg = svgEl("svg", { viewBox: `0 0 ${W} ${H}`, class: "pz-proj", role: "img",
      "aria-label": "World map in the mystery projection" + (opts.tissot ? ", with Tissot's circles" : "") });
    const proj = def.make();
    const ext = [[8, 8], [W - 8, H - 8]];
    let outline = { type: "Sphere" };
    if (def.fit === "lat85") outline = d3.geoGraticule().extent([[-180, -85], [180, 85]]).outline();
    if (def.fit === "conic") outline = d3.geoGraticule().extent([[-180, -50], [180, 84]]).outline();
    if (def.fit === "clip") {
      // Fit the visible circle around the center.
      const angle = proj.clipAngle();
      const center = proj.rotate().slice(0, 2).map((x) => -x);
      outline = d3.geoCircle().center(center).radius(angle - 0.5)();
    }
    proj.fitExtent(ext, outline);
    // The edge of the map: the whole globe, or for Mercator and the conics
    // (which can't show it all) the part of the graticule they were fit to.
    const frame = def.fit === "conic" || def.fit === "lat85" ? outline : { type: "Sphere" };
    const path = d3.geoPath(proj);
    const clipId = "pz-clip-" + def.id;
    const defs = svgEl("defs");
    const cp = svgEl("clipPath", { id: clipId });
    cp.append(svgEl("path", { d: path(frame) || `M0,0H${W}V${H}H0Z` }));
    defs.append(cp);
    svg.append(defs);
    const g = svgEl("g", { "clip-path": `url(#${clipId})` });
    g.append(svgEl("path", { d: path(frame) || "", class: "pz-sea" }));
    g.append(svgEl("path", { d: path(d3.geoGraticule10()), class: "pz-grat" }));
    g.append(svgEl("path", { d: path(land), class: "pz-land" }));
    if (opts.tissot) {
      const circles = [];
      for (let lat = -60; lat <= 60; lat += 30) for (let lon = -150; lon <= 180; lon += 30)
        circles.push(d3.geoCircle().center([lon, lat]).radius(5).precision(5)());
      g.append(svgEl("path", { d: path({ type: "GeometryCollection", geometries: circles }), class: "pz-tissot" }));
    }
    svg.append(g);
    // (No outline on the conics: their frame's edge at 180° runs across the
    // middle once the map is centered on the United States.)
    if (def.fit !== "conic") svg.append(svgEl("path", { d: path(frame) || "", class: "pz-outline" }));
    return svg;
  }

  function renderProjection(card) {
    const def = state.puzzle.projection;
    const res = state.rounds.projection;
    const misses = res.guesses.filter((g) => g !== def.id).length;
    const tissot = res.done || misses >= 2;
    card.append(el("h2", null, "Round 2: Which projection is this?"),
      el("p", { class: "pz-help" }, "You have 4 guesses. Each guess shows whether its family and what it keeps true match the mystery projection. After 2 misses you'll get Tissot's circles: same-size circles on the globe, drawn by the projection."),
      el("div", { class: "pz-proj-wrap" }, drawProjection(def, { tissot })));
    if (tissot && !res.done) card.append(el("p", { class: "pz-hint" }, el("strong", null, "Hint: "),
      "the red circles are all the same size on the globe. Do they stay round? Do they stay the same size?"));

    const rows = el("div", { class: "pz-guesses pz-proj-guesses", role: "list" });
    rows.append(el("div", { class: "pz-row pz-row-head", "aria-hidden": "true" },
      el("span", null, "Your guess"), el("span", null, "Family"), el("span", null, "Keeps true")));
    for (let i = 0; i < 4; i++) {
      const id = res.guesses[i];
      if (!id) { rows.append(el("div", { class: "pz-row empty", role: "listitem", "aria-label": "Guess " + (i + 1) + ": not used" })); continue; }
      const g = PROJECTIONS.find((x) => x.id === id);
      const fam = g.family === def.family, keeps = g.keeps === def.keeps, right = g.id === def.id;
      rows.append(el("div", { class: "pz-row" + (right ? " right" : ""), role: "listitem",
        "aria-label": `${g.name}: ${right ? "right" : "wrong"}; family ${g.family} ${fam ? "matches" : "doesn't match"}; keeps ${g.keeps} ${keeps ? "matches" : "doesn't match"}` },
        el("span", { class: "pz-g-name" }, g.name),
        el("span", { class: "pz-tile " + (fam ? "yes" : "no") }, (fam ? "\u2713 " : "\u2715 ") + g.family),
        el("span", { class: "pz-tile " + (keeps ? "yes" : "no") }, (keeps ? "\u2713 " : "\u2715 ") + g.keeps)));
    }
    card.append(rows);

    if (!res.done) {
      const grid = el("div", { class: "pz-choices", role: "group", "aria-label": "Pick a projection" });
      const fams = ["Cylindrical", "Pseudocylindrical", "Other (modified azimuthal)", "Azimuthal", "Conic"];
      fams.forEach((fam) => {
        grid.append(el("div", { class: "pz-choice-group" }, el("div", { class: "pz-choice-head" }, fam),
          PROJECTIONS.filter((x) => x.family === fam).map((x) => el("button", {
            type: "button", class: "pz-choice", disabled: res.guesses.includes(x.id),
            onclick: () => {
              res.guesses.push(x.id);
              if (x.id === def.id) { res.solved = true; res.done = true; }
              else if (res.guesses.length >= 4) res.done = true;
              saveLocal();
              if (res.done) recordRound("projection", def.name);
              render();
              announce(x.id === def.id ? `Right! It's the ${def.name} projection.` : res.done ? `Out of guesses. It was ${def.name}.`
                : `Not ${x.name}. Family ${x.family === def.family ? "matches" : "doesn't match"}; what it keeps ${x.keeps === def.keeps ? "matches" : "doesn't match"}. ${4 - res.guesses.length} guesses left.`);
            } }, x.name))));
      });
      card.append(el("p", { class: "pz-guess-left" }, `${4 - res.guesses.length} ${4 - res.guesses.length === 1 ? "guess" : "guesses"} left`), grid);
    } else {
      card.append(el("div", { class: "pz-reveal " + (res.solved ? "right" : "wrong") },
        el("p", null, (res.solved ? "\ud83c\udf89 Yes! " : "It was ") + `${def.name}: ${def.family.toLowerCase()}, keeps ${def.keeps.toLowerCase()}.`),
        el("p", null, def.about),
        el("p", null, el("a", { href: rel(CRS) }, "Review projections in the textbook"))), nextButton(1));
    }
  }

  // Links work from puzzle.html at the site root.
  const rel = (path) => new URL(path, location.href.replace(/[^/]*$/, "")).href;

  // ---- Round 3: what's wrong with this map? ------------------------------------------
  // The map is SVG; its title, legend and source are HTML, so they stay
  // readable on a phone (the map shrinks, the text doesn't).
  function drawThematic(m) {
    const W = 600, H = 380;
    const svg = svgEl("svg", { viewBox: `0 0 ${W} ${H}`, class: "pz-thematic", role: "img",
      "aria-label": "Map of the United States titled " + m.title });
    let feats = topojson.feature(statesTopo, statesTopo.objects.states).features
      .filter((f) => STATE_DATA[f.properties.name]);
    if (m.lower48) feats = feats.filter((f) => !["Alaska", "Hawaii"].includes(f.properties.name));
    const coll = { type: "FeatureCollection", features: feats };
    const mapBox = [[8, 8], [W - 8, H - 8]];
    let proj;
    if (m.projection === "mercator") {
      // Mercator on all 50 states (Hawaii and Alaska where they really are).
      proj = d3.geoMercator().rotate([160, 0]).fitExtent(mapBox, coll);
    } else if (m.lower48) {
      proj = d3.geoConicEqualArea().parallels([29.5, 45.5]).rotate([96, 0]).fitExtent(mapBox, coll);
    } else {
      proj = d3.geoAlbersUsa().fitExtent(mapBox, coll);
    }
    const path = d3.geoPath(proj);

    let legend = [];
    if (m.categorical) {
      const colors = { Northeast: "#7b3294", Midwest: "#1a9641", South: "#d7191c", West: "#c2a5cf" };
      feats.forEach((f) => svg.append(svgEl("path", { d: path(f) || "", fill: colors[regionOf[f.properties.name]], class: "pz-th-state" })));
      legend = Object.entries(colors).map(([k, c]) => [c, k]);
    } else {
      const vals = feats.map((f) => m.value(f.properties.name));
      const k = m.classes || 5;
      const palette = m.palette || (k === 5 ? BLUES5 : blueShades(k));
      let breaks;
      if (m.method === "equal") {
        const lo = Math.min(...vals), hi = Math.max(...vals);
        breaks = Array.from({ length: k - 1 }, (_, i) => lo + (hi - lo) * (i + 1) / k);
      } else {
        const sorted = vals.slice().sort((a, b) => a - b);
        breaks = Array.from({ length: k - 1 }, (_, i) => d3.quantileSorted(sorted, (i + 1) / k));
      }
      const cls = (v) => { let i = 0; while (i < breaks.length && v > breaks[i]) i++; return i; };
      feats.forEach((f) => svg.append(svgEl("path", { d: path(f) || "", fill: palette[cls(m.value(f.properties.name))], class: "pz-th-state" })));
      const lo = Math.min(...vals), hi = Math.max(...vals);
      const edges = [lo, ...breaks, hi];
      const show = (v) => (m.value === pop ? (v >= 1e6 ? (v / 1e6).toFixed(1) + "M" : fmt(v / 1e3) + "K") : fmt(v));
      legend = palette.map((c, i) => [c, `${show(edges[i])} \u2013 ${show(edges[i + 1])}`]);
    }
    return el("figure", { class: "pz-th" },
      el("div", { class: "pz-th-title" }, m.title),
      el("div", { class: "pz-th-body" },
        el("div", { class: "pz-th-map" }, svg),
        m.legend === "none" ? null : el("div", { class: "pz-th-legend" },
          el("div", { class: "pz-th-legend-title" }, m.categorical ? "Region" : m.unit),
          el("ul", null, legend.map(([c, label]) => el("li", null,
            el("span", { class: "pz-th-key", style: `background:${c}` }), label))))),
      el("figcaption", { class: "pz-th-source" },
        m.categorical ? "Source: U.S. Census Bureau regions"
          : m.value === pop ? "Source: U.S. Census Bureau, 2020 Census"
          : "Source: U.S. Census Bureau, 2020 Census population and 2010 land area"));
  }

  function renderMap(card) {
    const p = state.puzzle;
    const m = p.map;
    const res = state.rounds.map;
    card.append(el("h2", null, "Round 3: What's the biggest problem with this map?"),
      el("p", { class: "pz-help" }, "You have 2 guesses. Every map here has one big design problem."),
      el("div", { class: "pz-th-wrap" }, drawThematic(m)));
    if (res.guesses.length && !res.done) card.append(el("p", { class: "pz-hint" }, el("strong", null, "Not quite. Hint: "), m.hint));
    const list = el("div", { class: "pz-mc", role: "group", "aria-label": "Pick the biggest problem" });
    p.choices.forEach((c, i) => {
      const picked = res.guesses.includes(c.id);
      const isRight = c.id === m.id;
      const cls = "pz-mc-opt" + (picked ? (isRight ? " right" : " wrong") : "") + (res.done && isRight ? " right" : "");
      list.append(el("button", { type: "button", class: cls, disabled: res.done || picked,
        onclick: () => {
          res.guesses.push(c.id);
          if (isRight) { res.solved = true; res.done = true; }
          else if (res.guesses.length >= 2) res.done = true;
          saveLocal();
          if (res.done) recordRound("map", m.label);
          render();
          announce(isRight ? "Right!" : res.done ? "Not that one either. The answer is shown." : "Not quite. Here's a hint: " + m.hint);
        } }, el("span", { class: "pz-mc-letter", "aria-hidden": "true" }, "ABCD"[i]), el("span", null, c.text)));
    });
    card.append(list);
    if (res.done) {
      card.append(el("div", { class: "pz-reveal " + (res.solved ? "right" : "wrong") },
        el("p", null, res.solved ? "\ud83c\udf89 Yes!" : "The biggest problem: " + m.flaw),
        el("p", null, m.explain),
        el("p", null, el("a", { href: rel(m.link) }, "Review this in the textbook"))), nextButton(2));
    }
  }

  // ---- Results -------------------------------------------------------------------------
  function emojiLine(r) {
    const res = state.rounds[r.key];
    const squares = (res.guesses.length ? res.guesses : Array(res.count || 1).fill("?")).map((g, i, a) =>
      res.solved && i === a.length - 1 ? "\ud83d\udfe9" : "\ud83d\udfe5").join("");
    return `${r.icon} ${squares} ${res.solved ? (res.count || res.guesses.length) : "X"}/${r.max}`;
  }
  function shareText() {
    const streak = state.remote ? state.remote.day_streak : localStreak();
    return [`GEOG 215 Map Puzzle #${state.puzzle.n}`, ...ROUNDS.map(emojiLine),
      streak > 1 ? `\ud83d\udd25 ${streak}-day streak` : null].filter(Boolean).join("\n");
  }

  function renderResults(card) {
    const solved = ROUNDS.filter((r) => state.rounds[r.key].solved).length;
    card.append(el("h2", null, solved === 3 ? "\ud83c\udfc6 All three!" : solved ? `You solved ${solved} of 3` : "Tough one today!"));
    if (state.practice) {
      card.append(el("p", null, "That was a practice puzzle, so nothing was saved."));
    }
    const img = el("img", { class: "pz-dragon" + (reduceMotion ? "" : " bounce"), alt: "",
      src: new URL("../quiz/img/" + (solved >= 2 ? "dragon-happy.webp" : "dragon-sad.webp"), BASE).href });
    card.append(img);
    card.append(el("pre", { class: "pz-share", "aria-label": "Your results" }, shareText()));
    const copyMsg = el("span", { class: "pz-msg", "aria-live": "polite" });
    card.append(el("div", { class: "pz-actions" },
      el("button", { type: "button", class: "pz-btn", onclick: async () => {
        try { await navigator.clipboard.writeText(shareText()); copyMsg.textContent = "Copied! Paste it to your quad."; }
        catch (_) { copyMsg.textContent = "Couldn't copy. Select the text above and copy it."; }
      } }, "Copy results"), copyMsg));

    const stats = el("div", { class: "pz-stats" });
    card.append(el("h3", null, state.practice ? "Your stats (daily puzzles)" : "Your stats"), stats);
    fillStats(stats);

    const cls = el("div", { class: "pz-class" });
    if (auth() && !state.practice) {
      card.append(el("h3", null, "Your class today"), cls);
      fillClass(cls);
    }

    card.append(el("p", { class: "pz-next-puzzle" }, "A new puzzle comes out at midnight Eastern time ", el("span", { class: "pz-countdown" }), "."));
    tick();
    card.append(el("div", { class: "pz-actions" },
      el("button", { type: "button", class: "pz-btn secondary", onclick: () => { newGame(true); focusCard(); } },
        state.practice ? "Another practice puzzle" : "Play a practice puzzle"),
      state.practice ? el("button", { type: "button", class: "pz-btn secondary", onclick: () => { newGame(false); focusCard(); } }, "Back to today's puzzle") : null));
  }

  function tick() {
    const span = root.querySelector(".pz-countdown");
    if (!span) return;
    const now = new Date();
    const parts = new Intl.DateTimeFormat("en-US", { timeZone: "America/New_York", hour12: false,
      hour: "2-digit", minute: "2-digit", second: "2-digit" }).formatToParts(now);
    const get = (t) => Number(parts.find((p) => p.type === t).value);
    const left = 86400 - ((get("hour") % 24) * 3600 + get("minute") * 60 + get("second"));
    const h = Math.floor(left / 3600), m = Math.floor((left % 3600) / 60);
    span.textContent = `(in ${h} h ${m} min)`;
    if (easternDay() !== state.day && !state.practice) { newGame(false); return; }
    clearTimeout(tick.t);
    tick.t = setTimeout(tick, 30000);
  }

  async function fillStats(box) {
    let r = auth() ? await refreshRemote() : null;
    if (!r) {
      // This browser's saved days.
      const days = readStore().days || {};
      const counts = [0, 0, 0, 0, 0, 0];
      let played = 0, solvedN = 0, full = 0;
      Object.values(days).forEach((d) => {
        let all = true;
        ["place", "projection", "map"].forEach((k) => {
          const x = d[k];
          if (!x || !x.done) { all = false; return; }
          played++;
          if (x.solved) { solvedN++; counts[Math.min(6, x.count || x.guesses.length) - 1]++; }
        });
        if (all) full++;
      });
      r = { day_streak: localStreak(), days_played: full, rounds_played: played, rounds_solved: solvedN, guess_counts: counts, local: true };
    }
    box.innerHTML = "";
    const stat = (n, label) => el("div", { class: "pz-stat" }, el("div", { class: "pz-stat-n" }, String(n)), el("div", { class: "pz-stat-l" }, label));
    box.append(el("div", { class: "pz-stat-row" },
      stat(r.days_played, "puzzles finished"),
      stat(r.rounds_played ? Math.round(100 * r.rounds_solved / r.rounds_played) + "%" : "\u2013", "rounds solved"),
      stat(r.day_streak, "day streak"),
      r.best_day_streak != null ? stat(r.best_day_streak, "best streak") : null));
    const counts = r.guess_counts || [];
    const max = Math.max(1, ...counts);
    box.append(el("div", { class: "pz-dist", "aria-label": "Rounds solved by number of guesses" },
      el("div", { class: "pz-dist-head" }, "Solved in \u2026 guesses"),
      counts.map((c, i) => el("div", { class: "pz-dist-row" }, el("span", { class: "pz-dist-k" }, String(i + 1)),
        el("span", { class: "pz-dist-bar", style: `width: ${Math.max(6, 100 * c / max)}%` }, String(c))))));
    if (r.local) box.append(el("p", { class: "pz-small" }, auth() ? "" : "These stats are from this browser only. Sign in to geog215.org to keep them on every device."));
  }

  async function fillClass(box) {
    const a = auth();
    box.textContent = "Loading\u2026";
    const { data, error } = await a.client.rpc("puzzle_class_day", { p_course: a.course, p_day: state.day });
    if (error || !data || !data.length) { box.textContent = error ? "Couldn't load the class results." : "No one else has finished yet."; return; }
    box.innerHTML = "";
    const players = Math.max(...data.map((d) => d.players));
    box.append(el("p", null, `${players} ${players === 1 ? "student has" : "students have"} played today.`));
    const ul = el("ul", { class: "pz-class-list" });
    data.forEach((d) => {
      const r = ROUNDS.find((x) => x.key === d.round);
      ul.append(el("li", null, el("span", { "aria-hidden": "true" }, r.icon + " "),
        `${r.label}: ${d.players ? Math.round(100 * d.solved / d.players) : 0}% solved`,
        d.solved ? ` (most in ${1 + d.guess_counts.indexOf(Math.max(...d.guess_counts))} ${d.guess_counts.indexOf(Math.max(...d.guess_counts)) ? "guesses" : "guess"})` : ""));
    });
    box.append(ul);
  }

  start();
})();
