#!/usr/bin/env bash
# Build step for the geog215.org Worker (Cloudflare Workers Builds).
# Run by `npx wrangler deploy` through build.command in wrangler.jsonc.
#
# Cloudflare's build image has no Quarto, so install a pinned version, then
# render the gated book (geog215 profile adds the Supabase sign-in gate) into
# _book/, which wrangler uploads. No R needed: code results come from _freeze/.
set -euo pipefail

QUARTO_VERSION="1.11.9"   # keep in step with the GitHub Action's Quarto

if ! command -v quarto >/dev/null 2>&1; then
  dir="${TMPDIR:-/tmp}/quarto-${QUARTO_VERSION}"
  if [ ! -x "${dir}/bin/quarto" ]; then
    echo "Installing Quarto ${QUARTO_VERSION}..."
    mkdir -p "${dir}"
    curl -fsSL "https://github.com/quarto-dev/quarto-cli/releases/download/v${QUARTO_VERSION}/quarto-${QUARTO_VERSION}-linux-amd64.tar.gz" \
      | tar -xz -C "${dir}" --strip-components=1
  fi
  export PATH="${dir}/bin:${PATH}"
fi

quarto --version
quarto render --to html --profile geog215

# Take the hidden Ask Rastie pages (about-dr-parr, about-rastie) out of the
# sidebar, the previous/next buttons and search; they stay at their addresses.
node scripts/hide-pages.mjs _book

# Instructor admin page (geog215.org/admin/). Copied in only here, so it is
# never part of the public daveparr.com copy rendered by the GitHub Action.
rm -rf _book/admin
cp -R admin _book/admin

# Live polls, the phone side (geog215.org/live/): students answer the
# questions you present from /admin/live.html. geog215.org only.
rm -rf _book/live
cp -R live _book/live

# Home-screen app files (manifest, icons, splash screens, offline page,
# service worker) go in
# the site root, where assets/pwa-head.html links to them. geog215.org only.
cp pwa/site.webmanifest pwa/sw.js pwa/offline.html pwa/*.png _book/
cp -R pwa/splash _book/splash

# Course videos (V215-001.mp4, ...), played in the textbook with the video
# shortcode at /videos/. geog215.org only: the daveparr.com copy links here.
# Each file must stay under Cloudflare's 25 MiB static-file limit.
rm -rf _book/videos
cp -R videos _book/videos

# The PDF textbook is built by the GitHub Action and published on
# daveparr.com. The "Download PDF" links on geog215.org point to
# /Introduction-to-Spatial-Data-Science.pdf, which redirects there, so students
# always get the latest PDF. (_redirects is read by Cloudflare, not served.)
cat > _book/_redirects <<'REDIRECTS'
/Introduction-to-Spatial-Data-Science.pdf https://daveparr.com/intro-spatial-data-science/Introduction-to-Spatial-Data-Science.pdf 302
REDIRECTS
