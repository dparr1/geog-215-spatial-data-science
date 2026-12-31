# Daily Map Puzzle files

Used by `puzzle.qmd` (geog215.org/puzzle.html); see "Daily map puzzle" in
`supabase/README.md`.

- `puzzle.js`, `puzzle.css`: the game. Projections and thematic maps are
  lists at the top of `puzzle.js`.
- `places.json`: country and U.S. state outlines and centers, made by
  `scripts/make-puzzle-data.cjs` (don't edit by hand).
- `land-110m.json` (world-atlas 2) and `states-10m.json` (us-atlas 3):
  Natural Earth (public domain) and U.S. Census Bureau boundaries as TopoJSON.
- `lib/`: d3-array 3.2.5, d3-geo 3.1.2, d3-geo-projection 4.0.1 and
  topojson-client 3.1.0 (ISC licence, Mike Bostock), copied from npm so the
  puzzle needs no CDN.
