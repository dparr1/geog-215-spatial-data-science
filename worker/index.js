// geog215.org Worker. Almost everything is a static file from _book/, served
// by Cloudflare without running this code. Only /videos/* comes here
// (run_worker_first in wrangler.jsonc), because static assets ignore the
// Range header and Safari won't play a video it can't fetch in byte ranges.
// This answers a Range request with 206 Partial Content and just those bytes.

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!url.pathname.startsWith("/videos/")) return env.ASSETS.fetch(request);
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD" } });
    }

    // Ask the asset store for the whole file (it ignores Range anyway).
    const plain = new Request(url.toString(), { method: "GET" });
    const asset = await env.ASSETS.fetch(plain);
    if (!asset.ok) return asset;

    const headers = new Headers(asset.headers);
    headers.set("Accept-Ranges", "bytes");
    headers.set("Cache-Control", "public, max-age=86400");
    const range = request.headers.get("Range");

    if (!range) {
      return new Response(request.method === "HEAD" ? null : asset.body, { status: 200, headers });
    }

    const body = await asset.arrayBuffer();
    const size = body.byteLength;
    const m = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
    let start, end;
    if (m && (m[1] !== "" || m[2] !== "")) {
      if (m[1] === "") {             // bytes=-N: the last N bytes
        start = Math.max(0, size - Number(m[2]));
        end = size - 1;
      } else {
        start = Number(m[1]);
        end = m[2] === "" ? size - 1 : Math.min(Number(m[2]), size - 1);
      }
    }
    if (start === undefined || start >= size || start > end) {
      headers.set("Content-Range", `bytes */${size}`);
      headers.delete("Content-Length");
      return new Response(null, { status: 416, headers });
    }

    headers.set("Content-Range", `bytes ${start}-${end}/${size}`);
    headers.set("Content-Length", String(end - start + 1));
    return new Response(request.method === "HEAD" ? null : body.slice(start, end + 1), { status: 206, headers });
  },
};
