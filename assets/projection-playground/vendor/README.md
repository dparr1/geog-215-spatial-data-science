# Vendored files for the projection playground

Copied unchanged from npm so the page works offline in the home-screen app
and never depends on a CDN. All are ISC licensed (Mike Bostock and others);
the map data is Natural Earth (public domain).

| File | npm package |
|------|-------------|
| d3-array.min.js | d3-array 3.2.5 |
| d3-geo.min.js | d3-geo 3.1.2 |
| d3-geo-projection.min.js | d3-geo-projection 4.0.1 |
| topojson-client.min.js | topojson-client 3.1.0 |
| countries-110m.json | world-atlas 2.0.2 (Natural Earth 1:110m countries, v4.1.0) |

To update: `npm i d3-array@3 d3-geo@3 d3-geo-projection@4 topojson-client@3 world-atlas@2`
and copy the same files from `node_modules/*/dist/` (and `world-atlas/`).
