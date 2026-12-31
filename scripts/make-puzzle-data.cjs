// Builds assets/puzzle/places.json, assets/puzzle/land-110m.json and
// assets/puzzle/states-10m.json for the Daily Map Puzzle (puzzle.qmd,
// assets/puzzle/puzzle.js) from Natural Earth via the world-atlas and us-atlas
// npm packages. Run it again only to change the places in the puzzle:
//
//   mkdir -p /tmp/pz && cd /tmp/pz && npm i world-atlas@2 us-atlas@3 \
//     d3-array@3 d3-geo@3 topojson-client@3 topojson-server@3 topojson-simplify@3
//   node scripts/make-puzzle-data.cjs /tmp/pz/node_modules
//
// places.json has
//   countries: every country students can guess: [name, lon, lat, region]
//   states:    the 50 states: [name, lon, lat, region]
//   shapes:    { countries: {name: TopoJSON}, states: {name: TopoJSON} }:
//              outlines of the countries in the answer pool and of the 50
//              states, each its own small TopoJSON (object "f") (only the main part of each, so France has no
//              French Guiana and the United States is the lower 48)
// The lon/lat is the centre of that main part; distances and directions in
// the puzzle are measured between these centres.
"use strict";
const fs = require("fs");
const path = require("path");
const nm = path.resolve(process.argv[2] || "node_modules");
const req = (p) => require(path.join(nm, p));
const d3 = Object.assign({}, req("d3-array"), req("d3-geo"));
const topo = req("topojson-client");
const server = req("topojson-server");
const simplify = req("topojson-simplify");

const out = path.join(__dirname, "..", "assets", "puzzle");

// Friendlier names than Natural Earth's short ones.
const RENAME = {
  "Bosnia and Herz.": "Bosnia and Herzegovina", "Central African Rep.": "Central African Republic",
  "Dem. Rep. Congo": "Democratic Republic of the Congo", "Congo": "Republic of the Congo",
  "Dominican Rep.": "Dominican Republic", "Eq. Guinea": "Equatorial Guinea", "S. Sudan": "South Sudan",
  "Solomon Is.": "Solomon Islands", "eSwatini": "Eswatini", "Macedonia": "North Macedonia",
  "Côte d'Ivoire": "Côte d'Ivoire (Ivory Coast)", "Czechia": "Czechia (Czech Republic)",
  "United States of America": "United States", "Timor-Leste": "Timor-Leste (East Timor)",
  "Myanmar": "Myanmar (Burma)", "Turkey": "Türkiye (Turkey)",
};
// Not countries students should guess (territories, disputed areas, Antarctica).
const SKIP = new Set(["Antarctica", "Fr. S. Antarctic Lands", "Falkland Is.", "N. Cyprus", "Somaliland",
  "W. Sahara", "New Caledonia", "Puerto Rico"]);
// Guessable but never the answer.
const NOT_ANSWERS = new Set(["Palestine", "Kosovo"]);

const R = {
  Africa: "Algeria Angola Benin Botswana Burkina_Faso Burundi Cameroon Central_African_Rep. Chad Congo Côte_d'Ivoire Dem._Rep._Congo Djibouti Egypt Eq._Guinea Eritrea Ethiopia Gabon Gambia Ghana Guinea Guinea-Bissau Kenya Lesotho Liberia Libya Madagascar Malawi Mali Mauritania Morocco Mozambique Namibia Niger Nigeria Rwanda S._Sudan Senegal Sierra_Leone Somalia South_Africa Sudan Tanzania Togo Tunisia Uganda Zambia Zimbabwe eSwatini",
  Asia: "Afghanistan Armenia Azerbaijan Bangladesh Bhutan Brunei Cambodia China Cyprus Georgia India Indonesia Iran Iraq Israel Japan Jordan Kazakhstan Kuwait Kyrgyzstan Laos Lebanon Malaysia Mongolia Myanmar Nepal North_Korea Oman Pakistan Palestine Philippines Qatar Saudi_Arabia South_Korea Sri_Lanka Syria Taiwan Tajikistan Thailand Timor-Leste Turkey Turkmenistan United_Arab_Emirates Uzbekistan Vietnam Yemen",
  Europe: "Albania Austria Belarus Belgium Bosnia_and_Herz. Bulgaria Croatia Czechia Denmark Estonia Finland France Germany Greece Hungary Iceland Ireland Italy Kosovo Latvia Lithuania Luxembourg Macedonia Moldova Montenegro Netherlands Norway Poland Portugal Romania Russia Serbia Slovakia Slovenia Spain Sweden Switzerland Ukraine United_Kingdom",
  "North America": "Bahamas Belize Canada Costa_Rica Cuba Dominican_Rep. El_Salvador Greenland Guatemala Haiti Honduras Jamaica Mexico Nicaragua Panama Trinidad_and_Tobago United_States_of_America",
  "South America": "Argentina Bolivia Brazil Chile Colombia Ecuador Guyana Paraguay Peru Suriname Uruguay Venezuela",
  Oceania: "Australia Fiji New_Zealand Papua_New_Guinea Solomon_Is. Vanuatu",
};
const region = {};
for (const [r, list] of Object.entries(R)) list.split(" ").forEach((n) => (region[n.replace(/_/g, " ")] = r));

// Census regions of the states (by FIPS code).
const STATE_REGION = {};
"09 23 25 33 44 50 34 36 42".split(" ").forEach((f) => (STATE_REGION[f] = "Northeast"));
"17 18 26 39 55 19 20 27 29 31 38 46".split(" ").forEach((f) => (STATE_REGION[f] = "Midwest"));
"10 12 13 24 37 45 51 54 01 21 28 47 05 22 40 48 11".split(" ").forEach((f) => (STATE_REGION[f] = "South"));
"04 08 16 30 32 35 49 56 02 06 15 41 53".split(" ").forEach((f) => (STATE_REGION[f] = "West"));

// The main part of a shape: its biggest polygon plus any polygon whose centre
// is within 1,500 km of it (keeps Corsica and Hawaii's islands, drops French
// Guiana and Alaska).
function mainPart(feature) {
  const g = feature.geometry;
  if (g.type !== "MultiPolygon") return feature;
  const polys = g.coordinates.map((c) => ({ type: "Polygon", coordinates: c }));
  const areas = polys.map((p) => d3.geoArea(p));
  const big = polys[areas.indexOf(Math.max(...areas))];
  const c0 = d3.geoCentroid(big);
  const keep = polys.filter((p) => d3.geoDistance(c0, d3.geoCentroid(p)) * 6371 < 1500);
  return { type: "Feature", properties: feature.properties, id: feature.id,
    geometry: keep.length === 1 ? keep[0] : { type: "MultiPolygon", coordinates: keep.map((p) => p.coordinates) } };
}
const round2 = (x) => Math.round(x * 100) / 100;

const w50 = req("world-atlas/countries-50m.json");
const w110 = req("world-atlas/countries-110m.json");
const states10 = req("us-atlas/states-10m.json");

const names = w110.objects.countries.geometries.map((g) => g.properties.name).filter((n) => !SKIP.has(n));
const byName = new Map(topo.feature(w50, w50.objects.countries).features.map((f) => [f.properties.name, f]));

const countries = [], answerShapes = [];
for (const n of names.sort()) {
  const f = byName.get(n);
  if (!f) throw new Error("No 50m shape for " + n);
  if (!region[n]) throw new Error("No region for " + n);
  const main = mainPart(f);
  const c = d3.geoCentroid(main);
  const shown = RENAME[n] || n;
  countries.push([shown, round2(c[0]), round2(c[1]), region[n]]);
  if (!NOT_ANSWERS.has(n)) answerShapes.push({ type: "Feature", properties: { n: shown }, geometry: main.geometry });
}

const states = [], stateShapes = [];
for (const f of topo.feature(states10, states10.objects.states).features) {
  if (!STATE_REGION[f.id] || f.id === "11") continue;   // 50 states only
  const main = mainPart(f);
  const c = d3.geoCentroid(main);
  states.push([f.properties.name, round2(c[0]), round2(c[1]), STATE_REGION[f.id]]);
  stateShapes.push({ type: "Feature", properties: { n: f.properties.name }, geometry: main.geometry });
}
states.sort((a, b) => a[0].localeCompare(b[0]));

// Each outline is simplified on its own, so small places (Rhode Island,
// Luxembourg) keep as much detail as big ones: about 160 points each (fewer
// if the outline has fewer), quantized within its own bounding box.
function slim(feature) {
  let t = server.topology({ f: feature });
  t = simplify.presimplify(t, simplify.sphericalTriangleArea);
  const n = t.arcs.reduce((s, a) => s + a.length, 0);
  t = simplify.simplify(t, simplify.quantile(t, Math.min(1, 160 / n)));
  t.arcs = t.arcs.map((arc) => arc.map((p) => [p[0], p[1]]));
  t = topo.quantize(t, 1e3);
  delete t.bbox;
  return t;
}
const shapes = {
  countries: Object.fromEntries(answerShapes.map((f) => [f.properties.n, slim(f)])),
  states: Object.fromEntries(stateShapes.map((f) => [f.properties.n, slim(f)])),
};
const json = JSON.stringify({ countries, states, shapes });
fs.writeFileSync(path.join(out, "places.json"), json + "\n");
fs.copyFileSync(path.join(nm, "world-atlas/land-110m.json"), path.join(out, "land-110m.json"));
fs.copyFileSync(path.join(nm, "us-atlas/states-10m.json"), path.join(out, "states-10m.json"));
console.log(countries.length + " countries (" + answerShapes.length + " answers), " + states.length +
  " states; places.json " + Math.round(json.length / 1024) + " KB");
