/* Projection playground (chapters/projection-playground.qmd).

   Students pick a map projection, then drag countries around the map and
   watch them grow, shrink and bend. A moved country keeps its true size and
   shape on the globe: it is turned along the sphere (like sliding a paper
   cut-out over a real globe) and then projected again, so every change you
   see on screen is the projection's distortion.

   Needs, loaded before this file: d3-array, d3-geo, d3-geo-projection,
   topojson-client (all in vendor/), and the page's markup (#pp-root).
   Everything runs in the browser; nothing is saved or sent anywhere. */
(function () {
  "use strict";

  const root = document.getElementById("pp-root");
  if (!root || !window.d3 || !window.topojson) return;

  const d3 = window.d3;
  const W = 960;
  const BASE_H = 540;
  let H = BASE_H; // Mercator gets a taller map (see buildProjection)
  const PAD = 8;
  const EARTH_RADIUS_KM = 6371.0088;
  const MAX_MOVED = 6;
  // Okabe-Ito colors (safe for color-blind readers), darkened where needed
  // so every outline has at least 3:1 contrast on the light map.
  const COLORS = ["#0072B2", "#D55E00", "#009E73", "#CC79A7", "#8A6D00", "#56428F"];
  const reduceMotion = window.matchMedia &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const PROJECTIONS = {
    mercator: {
      name: "Mercator",
      family: "Conformal",
      make: () => d3.geoMercator(),
      note: "Keeps local shapes and angles true, so it was ideal for navigation, and web maps use it today. Area grows fast toward the poles: at 60° N everything is drawn 4 times too big, and at 75° N about 15 times.",
    },
    equirectangular: {
      name: "Plate Carrée (unprojected)",
      family: "Equidistant along meridians",
      make: () => d3.geoEquirectangular(),
      note: "Plots longitude as x and latitude as y. This is what you get when you map unprojected data. Distances along meridians are true; everything is stretched east–west away from the Equator.",
    },
    equalEarth: {
      name: "Equal Earth",
      family: "Equal-area",
      make: () => d3.geoEqualEarth(),
      note: "Every country is drawn at its true relative size, wherever you drag it. Watch shapes shear and squash near the edges instead.",
    },
    mollweide: {
      name: "Mollweide",
      family: "Equal-area",
      make: () => d3.geoMollweide(),
      note: "An equal-area oval. Sizes stay true; shapes bend more and more toward the left and right edges.",
    },
    gallPeters: {
      name: "Gall–Peters",
      family: "Equal-area",
      make: () => d3.geoCylindricalEqualArea().parallel(45),
      note: "A cylindrical equal-area map. Sizes are true, but countries near the Equator look tall and thin, and countries near the poles look flat and wide.",
    },
    robinson: {
      name: "Robinson",
      family: "Compromise",
      make: () => d3.geoRobinson(),
      note: "Keeps nothing exactly true but keeps every distortion moderate. Popular for wall maps of the world.",
    },
    winkel: {
      name: "Winkel tripel",
      family: "Compromise",
      make: () => d3.geoWinkel3(),
      note: "The National Geographic Society's world map since 1998. Low distortion of area, distance and shape all at once, but none of them exactly true.",
    },
    azimuthalEquidistant: {
      name: "Azimuthal equidistant",
      family: "Equidistant from the center",
      make: () => d3.geoAzimuthalEquidistant(),
      note: "Distances and directions from the center point are true. Drag the ocean to change the center. Far from the center, countries are stretched around the rim.",
    },
    orthographic: {
      name: "Orthographic (globe)",
      family: "Perspective view",
      make: () => d3.geoOrthographic(),
      note: "The globe as seen from far out in space. Only half the Earth shows. Drag the ocean to spin the globe. Countries look small and squashed near the edge because you see them from the side.",
    },
  };

  const PRESETS = {
    greenland: {
      label: "Greenland at the Equator",
      projection: "mercator",
      moves: [["Greenland", [-28, 2]]],
      message: "Greenland slid to the Equator, beside Africa. On Mercator it shrinks to its true size, about the same as the Democratic Republic of the Congo.",
    },
    russia: {
      label: "Russia at the Equator",
      projection: "mercator",
      moves: [["Russia", [-150, 0]]],
      message: "Russia slid to the Equator in the Pacific. It is still the largest country, but nowhere near as big as Mercator draws it at home.",
    },
    usaAfrica: {
      label: "The United States on Africa",
      projection: "mercator",
      moves: [["United States of America", [18, 4]]],
      message: "The United States (with Alaska and Hawaii) laid over Africa. Africa is about three times larger.",
    },
    canadaBrazil: {
      label: "Canada beside Brazil",
      projection: "mercator",
      moves: [["Canada", [-25, -12]]],
      message: "Canada slid south next to Brazil. Canada is only about 17 percent larger than Brazil, though Mercator draws it several times bigger at home.",
    },
  };

  const el = {
    map: root.querySelector("#pp-map"),
    svg: root.querySelector("#pp-svg"),
    projection: root.querySelector("#pp-projection"),
    family: root.querySelector("#pp-family"),
    note: root.querySelector("#pp-note"),
    country: root.querySelector("#pp-country"),
    add: root.querySelector("#pp-add"),
    tissot: root.querySelector("#pp-tissot"),
    graticule: root.querySelector("#pp-graticule"),
    resetView: root.querySelector("#pp-reset-view"),
    clear: root.querySelector("#pp-clear"),
    list: root.querySelector("#pp-list"),
    readout: root.querySelector("#pp-readout"),
    live: root.querySelector("#pp-live"),
    presets: root.querySelector("#pp-presets"),
    nudge: root.querySelector("#pp-nudge"),
    status: root.querySelector("#pp-status"),
  };

  const SVG_NS = "http://www.w3.org/2000/svg";
  const state = {
    projectionKey: "mercator",
    lambda: 0, // central meridian rotation, degrees
    phi: 0, // tilt, used by the globe and azimuthal views only
    moved: [], // { id, name, feature, anchor:[lon,lat], target:[lon,lat], color }
    selected: -1,
    tissot: false,
    graticule: true,
  };
  let features = [];
  let byName = new Map();
  let projection;
  let path;
  let animation = null;

  // ---------- helpers ----------

  const wrapLon = (x) => ((((x + 180) % 360) + 360) % 360) - 180;
  const clampLat = (y) => Math.max(-80, Math.min(80, y));
  const tilts = () => ["orthographic", "azimuthalEquidistant"].includes(state.projectionKey);

  function svgNode(name, attrs) {
    const node = document.createElementNS(SVG_NS, name);
    for (const k in attrs) node.setAttribute(k, attrs[k]);
    return node;
  }

  function formatArea(km2) {
    if (km2 >= 1e6) return (km2 / 1e6).toFixed(km2 >= 1e7 ? 1 : 2) + " million km²";
    return Math.round(km2 / 1000).toLocaleString() + " thousand km²";
  }

  function formatLat(lat) {
    const r = Math.round(Math.abs(lat));
    return r === 0 ? "0° (Equator)" : r + "° " + (lat > 0 ? "N" : "S");
  }

  function formatTimes(x) {
    if (!isFinite(x) || x <= 0) return "–";
    return x >= 10 ? Math.round(x) + "×" : x.toFixed(x >= 2 ? 1 : 2) + "×";
  }

  // The point a country is dragged by: the centroid of its largest piece,
  // so the United States moves by the lower 48 and not a point near Alaska.
  function anchorOf(feature) {
    const g = feature.geometry;
    if (g.type === "Polygon") return d3.geoCentroid(feature);
    let best = null;
    let bestArea = -1;
    for (const coords of g.coordinates) {
      const piece = { type: "Polygon", coordinates: coords };
      const a = d3.geoArea(piece);
      if (a > bestArea) {
        bestArea = a;
        best = piece;
      }
    }
    return d3.geoCentroid(best);
  }

  // Slide a country across the sphere so `from` lands on `to`, keeping its
  // size and shape on the globe and keeping north roughly up.
  function moveFeature(feature, from, to) {
    const r1 = d3.geoRotation([-from[0], -from[1]]);
    const r2 = d3.geoRotation([-to[0], -to[1]]);
    const f = (p) => r2.invert(r1(p));
    const ring = (r) => r.map(f);
    const g = feature.geometry;
    const coordinates = g.type === "Polygon"
      ? g.coordinates.map(ring)
      : g.coordinates.map((poly) => poly.map(ring));
    return { type: "Feature", properties: feature.properties, geometry: { type: g.type, coordinates } };
  }

  // ---------- projection ----------

  const MERC_Y80 = Math.log(Math.tan(Math.PI / 4 + (80 * Math.PI) / 360));

  function buildProjection() {
    // Mercator has no edge at the poles, so it shows 80° S to 80° N, and
    // needs a taller map than the others to fill the width.
    H = state.projectionKey === "mercator"
      ? Math.round(((W - 2 * PAD) * MERC_Y80) / Math.PI) + 2 * PAD
      : BASE_H;
    el.svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    const p = PROJECTIONS[state.projectionKey].make()
      .rotate([state.lambda, tilts() ? state.phi : 0])
      .precision(0.3);
    if (state.projectionKey === "mercator") {
      const s = Math.min((W - 2 * PAD) / (2 * Math.PI), (H - 2 * PAD) / (2 * MERC_Y80));
      p.scale(s).translate([W / 2, H / 2]).clipExtent([
        [W / 2 - Math.PI * s, H / 2 - MERC_Y80 * s],
        [W / 2 + Math.PI * s, H / 2 + MERC_Y80 * s],
      ]);
    } else {
      p.fitExtent([[PAD, PAD], [W - PAD, H - PAD]], { type: "Sphere" });
    }
    projection = p;
    path = d3.geoPath(projection);
  }

  // Screen area (px²) per steradian at the middle of the map: the yardstick
  // for "how much bigger than it would be at the center".
  function centerScale() {
    const c = projection.invert([W / 2, H / 2]);
    if (!c || !isFinite(c[0])) return NaN;
    const circle = d3.geoCircle().center(c).radius(2)();
    return path.area(circle) / d3.geoArea(circle);
  }

  // ---------- drawing ----------

  const layers = {};
  function setupSvg() {
    el.svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    const defs = svgNode("defs", {});
    const clip = svgNode("clipPath", { id: "pp-clip" });
    layers.clipPath = svgNode("path", {});
    clip.appendChild(layers.clipPath);
    defs.appendChild(clip);
    el.svg.appendChild(defs);
    layers.ocean = svgNode("path", { class: "pp-ocean" });
    el.svg.appendChild(layers.ocean);
    const inner = svgNode("g", { "clip-path": "url(#pp-clip)" });
    el.svg.appendChild(inner);
    layers.graticule = svgNode("path", { class: "pp-graticule" });
    layers.home = svgNode("g", { class: "pp-home" });
    layers.tissot = svgNode("g", { class: "pp-tissot" });
    layers.ghosts = svgNode("g", { class: "pp-ghosts" });
    layers.moved = svgNode("g", { class: "pp-moved" });
    layers.labels = svgNode("g", { class: "pp-labels" });
    inner.append(layers.graticule, layers.home, layers.tissot, layers.ghosts, layers.moved, layers.labels);
    layers.outline = svgNode("path", { class: "pp-outline" });
    el.svg.appendChild(layers.outline);

    for (const f of features) {
      const node = svgNode("path", { class: "pp-country", "data-home": f.id });
      const title = svgNode("title", {});
      title.textContent = f.properties.name;
      node.appendChild(title);
      f.node = node;
      layers.home.appendChild(node);
    }
  }

  function sphereOutline() {
    if (state.projectionKey === "mercator") {
      const [[x0, y0], [x1, y1]] = projection.clipExtent();
      return `M${x0},${y0}H${x1}V${y1}H${x0}Z`;
    }
    return path({ type: "Sphere" });
  }

  function drawBase() {
    const outline = sphereOutline();
    layers.ocean.setAttribute("d", outline);
    layers.outline.setAttribute("d", outline);
    layers.clipPath.setAttribute("d", outline);
    layers.graticule.setAttribute("d", state.graticule ? path(d3.geoGraticule10()) : "");
    for (const f of features) f.node.setAttribute("d", path(f) || "");

    layers.tissot.replaceChildren();
    if (state.tissot) {
      for (let lat = -75; lat <= 75; lat += 25) {
        for (let lon = -180; lon < 180; lon += 30) {
          const circle = d3.geoCircle().center([lon, lat]).radius(4)();
          const d = path(circle);
          if (d) layers.tissot.appendChild(svgNode("path", { d }));
        }
      }
    }
    drawMoved();
  }

  function drawMoved() {
    layers.ghosts.replaceChildren();
    layers.moved.replaceChildren();
    layers.labels.replaceChildren();
    for (const f of features) f.node.classList.remove("pp-is-home");

    state.moved.forEach((m, i) => {
      const selected = i === state.selected;
      const home = byName.get(m.name);
      if (selected && home) home.node.classList.add("pp-is-home");
      const ghost = svgNode("path", {
        d: path(m.feature) || "",
        class: "pp-ghost" + (selected ? " pp-selected" : ""),
        stroke: m.color,
      });
      layers.ghosts.appendChild(ghost);

      m.current = moveFeature(m.feature, m.anchor, m.target);
      const shape = svgNode("path", {
        d: path(m.current) || "",
        class: "pp-moved-shape" + (selected ? " pp-selected" : ""),
        fill: m.color,
        stroke: m.color,
        "data-moved": i,
      });
      const title = svgNode("title", {});
      title.textContent = m.name + " (moved copy, drag me)";
      shape.appendChild(title);
      layers.moved.appendChild(shape);

      const xy = projection(m.target);
      const visible = xy && isFinite(xy[0]) && inView(m.target);
      if (visible) {
        const label = svgNode("text", { x: xy[0], y: xy[1], class: "pp-label", "aria-hidden": "true" });
        label.textContent = m.name;
        layers.labels.appendChild(label);
      }
    });
    updateReadout();
  }

  // ---------- read-out ----------

  // False when a point is on the hidden back of the globe (or far round the
  // rim of the azimuthal map), where drawn sizes mean nothing.
  function inView(point) {
    const clipAngle = projection.clipAngle();
    if (!clipAngle) return true;
    const center = [-state.lambda, -(tilts() ? state.phi : 0)];
    return d3.geoDistance(point, center) < (Math.min(clipAngle, 150) - 10) * Math.PI / 180;
  }

  function stats(m) {
    const k = centerScale();
    const homeArea = path.area(m.feature);
    const nowArea = path.area(m.current || moveFeature(m.feature, m.anchor, m.target));
    const sr = d3.geoArea(m.feature);
    return {
      trueArea: sr * EARTH_RADIUS_KM * EARTH_RADIUS_KM,
      vsCenter: nowArea / (sr * k),
      vsHome: inView(m.anchor) && homeArea > 0 ? nowArea / homeArea : NaN,
      lat: m.target[1],
    };
  }

  function updateReadout() {
    // Moved-country list.
    el.list.replaceChildren();
    state.moved.forEach((m, i) => {
      const li = document.createElement("li");
      const pick = document.createElement("button");
      pick.type = "button";
      pick.className = "pp-pick";
      pick.setAttribute("aria-pressed", String(i === state.selected));
      const swatch = document.createElement("span");
      swatch.className = "pp-swatch";
      swatch.style.background = m.color;
      swatch.setAttribute("aria-hidden", "true");
      pick.append(swatch, document.createTextNode(m.name));
      pick.addEventListener("click", () => select(i));
      const remove = document.createElement("button");
      remove.type = "button";
      remove.className = "pp-remove";
      remove.textContent = "Remove";
      remove.setAttribute("aria-label", "Remove " + m.name);
      remove.addEventListener("click", () => removeMoved(i));
      li.append(pick, remove);
      el.list.appendChild(li);
    });
    el.clear.disabled = state.moved.length === 0;
    el.nudge.hidden = state.selected < 0;

    const m = state.moved[state.selected];
    if (!m) {
      el.readout.innerHTML = "<p class=\"pp-empty\">Click a country on the map, or pick one above and press <strong>Add to map</strong>. Then drag the colored copy somewhere else.</p>";
      el.svg.setAttribute("aria-label", "World map, " + PROJECTIONS[state.projectionKey].name + " projection. No countries moved yet.");
      return;
    }
    const s = stats(m);
    const fam = PROJECTIONS[state.projectionKey].family;
    el.readout.innerHTML = "";
    const h = document.createElement("p");
    h.className = "pp-readout-name";
    h.textContent = m.name;
    const dl = document.createElement("dl");
    const rows = [
      ["True area (never changes)", formatArea(s.trueArea)],
      ["Now centered near", formatLat(s.lat)],
      ["Drawn size vs. the same country at the map's center", formatTimes(s.vsCenter)],
      ["Drawn size vs. at its real home, on this map",
        isFinite(s.vsHome) ? formatTimes(s.vsHome) : "– (home is out of view)"],
    ];
    for (const [k, v] of rows) {
      const dt = document.createElement("dt");
      dt.textContent = k;
      const dd = document.createElement("dd");
      dd.textContent = v;
      const pair = document.createElement("div");
      pair.append(dt, dd);
      dl.appendChild(pair);
    }
    el.readout.append(h, dl);
    if (fam === "Equal-area") {
      const p = document.createElement("p");
      p.className = "pp-hint";
      p.textContent = "Equal-area projection: the drawn size stays about 1× wherever you drag it. Only the shape changes.";
      el.readout.appendChild(p);
    }
    el.svg.setAttribute("aria-label",
      "World map, " + PROJECTIONS[state.projectionKey].name + " projection. " +
      state.moved.map((x) => x.name + " moved to " + formatLat(x.target[1])).join("; ") + ".");
  }

  function announce(text) {
    el.live.textContent = "";
    window.setTimeout(() => { el.live.textContent = text; }, 30);
  }

  function announceSelected() {
    const m = state.moved[state.selected];
    if (!m) return;
    const s = stats(m);
    announce(m.name + " at " + formatLat(s.lat) + ", longitude " + Math.round(m.target[0]) +
      ". Drawn " + formatTimes(s.vsCenter).replace("×", " times") + " the size it would be at the map's center.");
  }

  // ---------- actions ----------

  function addCountry(name, target) {
    const f = byName.get(name);
    if (!f) return -1;
    const existing = state.moved.findIndex((m) => m.name === name);
    if (existing >= 0) {
      if (target) state.moved[existing].target = target.slice();
      select(existing, true);
      return existing;
    }
    if (state.moved.length >= MAX_MOVED) {
      state.moved.shift();
    }
    const used = new Set(state.moved.map((m) => m.color));
    const color = COLORS.find((c) => !used.has(c)) || COLORS[0];
    const anchor = anchorOf(f);
    state.moved.push({ name, feature: f, anchor, target: (target || anchor).slice(), color });
    state.selected = state.moved.length - 1;
    drawMoved();
    return state.selected;
  }

  function select(i, quiet) {
    state.selected = i;
    drawMoved();
    if (!quiet) announceSelected();
  }

  function removeMoved(i) {
    const [m] = state.moved.splice(i, 1);
    state.selected = state.moved.length ? Math.min(i, state.moved.length - 1) : -1;
    drawMoved();
    announce(m.name + " removed.");
  }

  function setProjection(key) {
    if (!PROJECTIONS[key]) return;
    state.projectionKey = key;
    if (!tilts()) state.phi = 0;
    el.projection.value = key;
    el.family.textContent = PROJECTIONS[key].family;
    el.note.textContent = PROJECTIONS[key].note;
    buildProjection();
    drawBase();
  }

  function nudge(dLon, dLat) {
    const m = state.moved[state.selected];
    if (!m) return;
    m.target = [wrapLon(m.target[0] + dLon), clampLat(m.target[1] + dLat)];
    drawMoved();
    announceSelected();
  }

  function animateTo(i, target, done) {
    const m = state.moved[i];
    if (animation) cancelAnimationFrame(animation);
    if (reduceMotion) {
      m.target = target.slice();
      drawMoved();
      if (done) done();
      return;
    }
    const interp = d3.geoInterpolate(m.target, target);
    const t0 = performance.now();
    const ms = 1600;
    const step = (now) => {
      const t = Math.min(1, (now - t0) / ms);
      const e = t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
      m.target = interp(e);
      drawMoved();
      if (t < 1) animation = requestAnimationFrame(step);
      else {
        animation = null;
        if (done) done();
      }
    };
    animation = requestAnimationFrame(step);
  }

  function runPreset(key) {
    const p = PRESETS[key];
    state.moved = [];
    state.selected = -1;
    state.lambda = 0;
    state.phi = 0;
    setProjection(p.projection);
    p.moves.forEach(([name, target]) => {
      const i = addCountry(name);
      if (i >= 0) animateTo(i, target, () => announce(p.message));
    });
    el.status.textContent = p.message;
  }

  // ---------- pointer dragging ----------

  function svgPoint(evt) {
    const pt = el.svg.createSVGPoint();
    pt.x = evt.clientX;
    pt.y = evt.clientY;
    const ctm = el.svg.getScreenCTM();
    if (!ctm) return [0, 0];
    const p = pt.matrixTransform(ctm.inverse());
    return [p.x, p.y];
  }

  function invert(xy) {
    const p = projection.invert(xy);
    if (!p || !isFinite(p[0]) || !isFinite(p[1])) return null;
    // Points off the visible half of the globe invert to junk; reject them.
    const back = projection(p);
    if (!back || Math.hypot(back[0] - xy[0], back[1] - xy[1]) > 1) return null;
    return p;
  }

  let drag = null;

  el.svg.addEventListener("pointerdown", (evt) => {
    if (evt.button !== 0) return;
    const xy = svgPoint(evt);
    const t = evt.target;
    let i = -1;
    if (t.hasAttribute("data-moved")) {
      i = Number(t.getAttribute("data-moved"));
      select(i, true);
    } else if (t.hasAttribute("data-home")) {
      const f = features.find((x) => String(x.id) === t.getAttribute("data-home"));
      if (f) i = addCountry(f.properties.name);
    }
    if (animation) {
      cancelAnimationFrame(animation);
      animation = null;
    }
    if (i >= 0) {
      const start = invert(xy);
      if (!start) return;
      drag = { kind: "country", i, start, target0: state.moved[i].target.slice(), moved: false };
    } else {
      drag = { kind: "pan", xy0: xy, lambda0: state.lambda, phi0: state.phi };
    }
    el.svg.setPointerCapture(evt.pointerId);
    el.map.classList.add("pp-dragging");
    evt.preventDefault();
  });

  el.svg.addEventListener("pointermove", (evt) => {
    if (!drag) return;
    const xy = svgPoint(evt);
    if (drag.kind === "country") {
      const p = invert(xy);
      if (!p) return;
      const m = state.moved[drag.i];
      m.target = [
        wrapLon(drag.target0[0] + wrapLon(p[0] - drag.start[0])),
        clampLat(drag.target0[1] + (p[1] - drag.start[1])),
      ];
      drag.moved = true;
      drawMoved();
    } else {
      const k = 180 / (Math.PI * projection.scale());
      state.lambda = wrapLon(drag.lambda0 + (xy[0] - drag.xy0[0]) * k);
      if (tilts()) state.phi = Math.max(-90, Math.min(90, drag.phi0 - (xy[1] - drag.xy0[1]) * k));
      buildProjection();
      drawBase();
    }
  });

  function endDrag() {
    if (!drag) return;
    if (drag.kind === "country") announceSelected();
    drag = null;
    el.map.classList.remove("pp-dragging");
  }
  el.svg.addEventListener("pointerup", endDrag);
  el.svg.addEventListener("pointercancel", endDrag);

  // ---------- keyboard ----------

  el.map.addEventListener("keydown", (evt) => {
    const step = evt.shiftKey ? 10 : 2;
    const moves = {
      ArrowLeft: [-step, 0],
      ArrowRight: [step, 0],
      ArrowUp: [0, step],
      ArrowDown: [0, -step],
    };
    if (moves[evt.key]) {
      if (state.selected < 0) return;
      evt.preventDefault();
      nudge(...moves[evt.key]);
    } else if (evt.key === "Home" && state.selected >= 0) {
      evt.preventDefault();
      const m = state.moved[state.selected];
      m.target = m.anchor.slice();
      drawMoved();
      announceSelected();
    }
  });

  el.nudge.addEventListener("click", (evt) => {
    const b = evt.target.closest("button[data-dir]");
    if (!b) return;
    const dir = b.getAttribute("data-dir");
    const m = state.moved[state.selected];
    if (!m) return;
    if (dir === "home") {
      animateTo(state.selected, m.anchor, announceSelected);
    } else if (dir === "equator") {
      animateTo(state.selected, [m.target[0], 0], announceSelected);
    } else {
      const [dx, dy] = dir.split(",").map(Number);
      nudge(dx, dy);
    }
  });

  // ---------- controls ----------

  el.projection.addEventListener("change", () => setProjection(el.projection.value));
  el.add.addEventListener("click", () => {
    const i = addCountry(el.country.value);
    if (i >= 0) announceSelected();
  });
  el.tissot.addEventListener("change", () => {
    state.tissot = el.tissot.checked;
    drawBase();
  });
  el.graticule.addEventListener("change", () => {
    state.graticule = el.graticule.checked;
    drawBase();
  });
  el.resetView.addEventListener("click", () => {
    state.lambda = 0;
    state.phi = 0;
    buildProjection();
    drawBase();
    announce("Map recentered on longitude 0.");
  });
  el.clear.addEventListener("click", () => {
    state.moved = [];
    state.selected = -1;
    el.status.textContent = "";
    drawMoved();
    announce("All moved countries removed.");
  });

  // ---------- start ----------

  function fillControls() {
    for (const key in PROJECTIONS) {
      const o = document.createElement("option");
      o.value = key;
      o.textContent = PROJECTIONS[key].name;
      el.projection.appendChild(o);
    }
    const names = features.map((f) => f.properties.name).sort((a, b) => a.localeCompare(b));
    for (const n of names) {
      const o = document.createElement("option");
      o.value = n;
      o.textContent = n;
      el.country.appendChild(o);
    }
    el.country.value = "Greenland";
    for (const key in PRESETS) {
      const b = document.createElement("button");
      b.type = "button";
      b.className = "pp-preset";
      b.textContent = PRESETS[key].label;
      b.addEventListener("click", () => runPreset(key));
      el.presets.appendChild(b);
    }
  }

  const dataUrl = root.getAttribute("data-world");
  fetch(dataUrl)
    .then((r) => {
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    })
    .then((world) => {
      features = window.topojson.feature(world, world.objects.countries).features;
      features.forEach((f, i) => { if (f.id == null) f.id = "x" + i; });
      byName = new Map(features.map((f) => [f.properties.name, f]));
      fillControls();
      setupSvg();
      setProjection("mercator");
      root.classList.add("pp-ready");
    })
    .catch((err) => {
      el.readout.textContent = "The world map could not load (" + err.message + "). Check your connection and reload the page.";
    });
})();
