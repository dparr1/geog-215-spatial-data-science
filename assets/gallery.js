/*
  Class map gallery (gallery.qmd): students post project maps and vote for
  their favorites. Database: supabase/setup.sql section 22 (gallery_list,
  gallery_submit, gallery_update, gallery_delete, gallery_vote); pictures in
  the private Storage bucket "class-maps" under <course>/<account id>/.

  Waits for the sign-in gate (assets/auth-gate.html) to send "sds:unlocked",
  then uses its Supabase client. Pictures are made smaller here before they
  are uploaded (Supabase's free plan has no image resizing): the full picture
  is at most FULL_PX pixels across and the grid uses a THUMB_PX thumbnail, so
  the gallery stays well inside the free plan's 1 GB of storage and 5 GB of
  downloads a month. Pictures are shown through signed links that expire
  after a day; they are reused (and so cached by the browser) until then.
*/
(() => {
  "use strict";
  const BUCKET = "class-maps";
  const FULL_PX = 1600;
  const THUMB_PX = 480;
  const MAX_SOURCE_BYTES = 25 * 1024 * 1024;   // what we agree to read and shrink
  const URL_SECONDS = 24 * 3600;
  const PROJECTS = { 1: "Project 1", 2: "Project 2", 3: "Project 3", 4: "Project 4", 0: "Other" };
  const ORDER = [1, 2, 3, 4, 0];
  const STATUS = {
    pending: ["Waiting for approval", "Your instructor will look at it before classmates can see it."],
    approved: ["In the gallery", ""],
    hidden: ["Hidden by your instructor", ""],
  };

  const root = document.getElementById("gal-root");
  if (!root) return;

  let auth = null;           // { client, course, user } from the gate
  let data = null;           // gallery_list result
  let filter = "all";
  let sort = "new";
  const urlCache = {};       // path -> { url, exp }

  const el = (tag, attrs, ...kids) => {
    const n = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v == null || v === false) continue;
      if (k === "class") n.className = v;
      else if (k === "text") n.textContent = v;
      else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
      else n.setAttribute(k, v === true ? "" : v);
    }
    for (const kid of kids.flat()) if (kid != null && kid !== false) n.append(kid);
    return n;
  };

  async function rpc(name, args) {
    const { data: d, error } = await auth.client.rpc(name, args || {});
    if (error) throw new Error(error.message);
    return d;
  }

  function message(text, kind) {
    root.replaceChildren(el("div", { class: "gal-note " + (kind || "") }, text));
  }

  function toast(text, kind) {
    let t = document.getElementById("gal-toast");
    if (!t) { t = el("div", { id: "gal-toast", role: "status" }); document.body.append(t); }
    t.className = kind || "";
    t.textContent = text;
    t.hidden = false;
    clearTimeout(toast.timer);
    toast.timer = setTimeout(() => { t.hidden = true; }, 3500);
  }

  // ---- Signed picture links ---------------------------------------------------
  const cacheKey = () => "sds-gallery-urls:" + (auth.user && auth.user.id);
  function loadUrlCache() {
    try {
      const saved = JSON.parse(localStorage.getItem(cacheKey()) || "{}");
      const now = Date.now();
      for (const [p, v] of Object.entries(saved)) if (v && v.exp > now + 3600e3) urlCache[p] = v;
    } catch (_) { /* fine */ }
  }
  function saveUrlCache() {
    try { localStorage.setItem(cacheKey(), JSON.stringify(urlCache)); } catch (_) { /* fine */ }
  }
  async function signedUrls(paths) {
    const now = Date.now();
    const need = [...new Set(paths)].filter((p) => !(urlCache[p] && urlCache[p].exp > now + 3600e3));
    for (let i = 0; i < need.length; i += 100) {
      const chunk = need.slice(i, i + 100);
      const { data: rows, error } = await auth.client.storage.from(BUCKET).createSignedUrls(chunk, URL_SECONDS);
      if (error) throw new Error(error.message);
      for (const r of rows || []) {
        if (r && r.signedUrl && !r.error) urlCache[r.path] = { url: r.signedUrl, exp: now + URL_SECONDS * 1000 };
      }
    }
    if (need.length) saveUrlCache();
    const out = {};
    for (const p of paths) if (urlCache[p]) out[p] = urlCache[p].url;
    return out;
  }

  // ---- Making pictures smaller --------------------------------------------------
  function loadImage(file) {
    return new Promise((resolve, reject) => {
      const url = URL.createObjectURL(file);
      const img = new Image();
      img.onload = () => resolve({ img, url });
      img.onerror = () => { URL.revokeObjectURL(url); reject(new Error("This browser can't open that picture. Save the map as a PNG or JPEG (for example with ggsave() or tmap_save()) and try again.")); };
      img.src = url;
    });
  }
  function toBlob(canvas, type, quality) {
    return new Promise((resolve) => canvas.toBlob(resolve, type, quality));
  }
  async function shrink(img, maxPx, quality) {
    const scale = Math.min(1, maxPx / Math.max(img.naturalWidth, img.naturalHeight));
    const w = Math.max(1, Math.round(img.naturalWidth * scale));
    const h = Math.max(1, Math.round(img.naturalHeight * scale));
    const canvas = document.createElement("canvas");
    canvas.width = w; canvas.height = h;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "#ffffff";            // transparent PNG backgrounds become white
    ctx.fillRect(0, 0, w, h);
    ctx.imageSmoothingQuality = "high";
    ctx.drawImage(img, 0, 0, w, h);
    let blob = await toBlob(canvas, "image/webp", quality);
    if (!blob || blob.type !== "image/webp") blob = await toBlob(canvas, "image/jpeg", quality);
    if (!blob) throw new Error("Couldn't prepare the picture. Try a PNG or JPEG.");
    return { blob, w, h, ext: blob.type === "image/webp" ? "webp" : "jpg" };
  }
  function uuid() {
    if (crypto.randomUUID) return crypto.randomUUID();
    return ([1e7] + -1e3 + -4e3 + -8e3 + -1e11).replace(/[018]/g, (c) =>
      (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16));
  }

  // ---- Page ----------------------------------------------------------------------
  async function load() {
    try {
      data = await rpc("gallery_list", { p_course: auth.course });
    } catch (e) {
      if (/function|schema cache/i.test(e.message)) message("The map gallery isn't set up yet.");
      else if (/consent/i.test(e.message)) message("To use the map gallery, agree to the course data consent (it appears when you sign in), or ask your instructor.");
      else message("Couldn't load the gallery: " + e.message, "error");
      return;
    }
    if (!data.enabled && !data.instructor) {
      message("The class map gallery isn't open right now. Your instructor will tell the class when it opens.");
      return;
    }
    await render();
  }

  function votesUsed(project) {
    return (data.my_votes && data.my_votes[String(project)]) || 0;
  }

  async function render() {
    const maps = data.maps || [];
    const mine = maps.filter((m) => m.mine);
    // The gallery: approved maps (a student's own ones too); instructors see all.
    const others = maps.filter((m) => data.instructor || !m.mine || m.status === "approved");
    let urls = {};
    try {
      urls = await signedUrls(maps.map((m) => m.thumb_path));
    } catch (e) {
      toast("Couldn't load the pictures: " + e.message, "error");
    }

    const parts = [];
    if (data.instructor) {
      parts.push(el("div", { class: "gal-note instructor" },
        el("strong", { text: data.enabled ? "The gallery is on for students. " : "The gallery is off: students can't see this page. " }),
        "You see every map for " + (data.term || "this term") + ", including ones waiting for approval. ",
        el("a", { href: "/admin/gallery.html", text: "Manage the gallery" }), "."));
    }

    // Status line
    const bits = [];
    bits.push(data.submissions_open ? "Posting is open." : "Posting is closed.");
    if (data.voting_open) bits.push(`Voting is open: you have ${data.votes_per_project} vote${data.votes_per_project === 1 ? "" : "s"} for each project.`);
    else bits.push("Voting is closed.");
    parts.push(el("p", { class: "gal-status" }, bits.join(" ")));

    // Post button
    const canPost = data.instructor || (data.submissions_open && data.my_maps < data.maps_per_student);
    const actions = el("div", { class: "gal-actions" });
    if (canPost) {
      actions.append(el("button", { type: "button", class: "btn btn-primary", onclick: () => openForm(null) }, "Post a map"));
      if (!data.instructor) actions.append(el("span", { class: "gal-muted", text: `You've posted ${data.my_maps} of ${data.maps_per_student}.` }));
    } else if (data.submissions_open) {
      actions.append(el("span", { class: "gal-muted", text: `You've posted ${data.my_maps} of ${data.maps_per_student} maps, the most allowed. Delete one to post another.` }));
    }
    parts.push(actions);

    // My maps
    if (mine.length && !data.instructor) {
      parts.push(el("h2", { class: "anchored", text: "My maps" }));
      parts.push(el("div", { class: "gal-grid" }, mine.map((m) => card(m, urls, true))));
    }

    // Favorites
    if (data.show_votes) {
      const favs = [];
      for (const p of ORDER) {
        const ranked = others.filter((m) => m.project === p && m.status !== "hidden" && m.status !== "pending" && m.votes > 0)
          .sort((a, b) => b.votes - a.votes).slice(0, 3);
        if (ranked.length) favs.push(el("div", { class: "gal-fav" },
          el("h3", { text: PROJECTS[p] }),
          el("ol", {}, ranked.map((m) => el("li", {},
            el("button", { type: "button", class: "gal-link", onclick: () => openView(m) , text: m.title }),
            ` (${m.author}, ${m.votes} vote${m.votes === 1 ? "" : "s"})`)))));
      }
      if (favs.length) {
        parts.push(el("h2", { class: "anchored", text: "Class favorites" }));
        parts.push(el("div", { class: "gal-favs" }, favs));
      }
    }

    // Gallery
    parts.push(el("h2", { class: "anchored", text: "The gallery" }));
    const present = ORDER.filter((p) => others.some((m) => m.project === p));
    const filters = el("div", { class: "gal-filters", role: "group", "aria-label": "Show maps from" },
      [["all", "All"]].concat(present.map((p) => [String(p), PROJECTS[p]])).map(([v, label]) =>
        el("button", { type: "button", class: "gal-filter", "aria-pressed": String(filter === v),
          onclick: () => { filter = v; render(); } }, label)));
    const sorter = el("label", { class: "gal-sort" }, "Sort ",
      el("select", { onchange: (e) => { sort = e.target.value; render(); } },
        el("option", { value: "new", selected: sort === "new" }, "Newest first"),
        data.show_votes || data.instructor ? el("option", { value: "votes", selected: sort === "votes" }, "Most votes") : null,
        el("option", { value: "project", selected: sort === "project" }, "By project")));
    parts.push(el("div", { class: "gal-toolbar" }, filters, sorter));

    let shown = others.filter((m) => filter === "all" || String(m.project) === filter);
    shown = shown.slice().sort((a, b) =>
      sort === "votes" ? (b.votes || 0) - (a.votes || 0)
      : sort === "project" ? (ORDER.indexOf(a.project) - ORDER.indexOf(b.project)) || (b.created_at > a.created_at ? 1 : -1)
      : (b.created_at > a.created_at ? 1 : -1));
    if (!shown.length) {
      parts.push(el("p", { class: "gal-muted", text: others.length ? "No maps for that project yet." : "No maps yet. Be the first to post one!" }));
    } else {
      parts.push(el("div", { class: "gal-grid" }, shown.map((m) => card(m, urls, false))));
    }
    root.replaceChildren(...parts);
  }

  function card(m, urls, ownSection) {
    const fig = el("figure", { class: "gal-card" + (m.status && m.status !== "approved" ? " is-" + m.status : "") });
    const img = urls[m.thumb_path]
      ? el("img", { src: urls[m.thumb_path], alt: m.alt_text, loading: "lazy", decoding: "async",
          width: m.width ? Math.min(THUMB_PX, m.width) : null,
          height: m.width && m.height ? Math.round(m.height * Math.min(THUMB_PX, m.width) / m.width) : null })
      : el("div", { class: "gal-noimg", text: "Picture unavailable" });
    fig.append(el("button", { type: "button", class: "gal-thumb", "aria-label": "Open larger: " + m.title, onclick: () => openView(m) }, img));
    const cap = el("figcaption", {},
      el("div", { class: "gal-title", text: m.title }),
      el("div", { class: "gal-meta" }, el("span", { text: PROJECTS[m.project] || "Other" }), " · ", el("span", { text: m.author })));
    if (m.status && (ownSection || data.instructor) && m.status !== "approved") {
      cap.append(el("div", { class: "gal-pill " + m.status, text: STATUS[m.status][0] }));
    }
    if (m.note && (ownSection || data.instructor)) cap.append(el("div", { class: "gal-teacher-note" }, el("strong", { text: "Note: " }), m.note));
    const row = el("div", { class: "gal-row" });
    if (!m.mine && !data.instructor && data.voting_open) {
      const left = data.votes_per_project - votesUsed(m.project);
      row.append(el("button", {
        type: "button", class: "gal-vote" + (m.voted ? " on" : ""), "aria-pressed": String(!!m.voted),
        disabled: !m.voted && left <= 0 ? true : null,
        title: !m.voted && left <= 0 ? `You've used your ${data.votes_per_project} votes for ${PROJECTS[m.project]}. Take one back to vote for this map.` : null,
        onclick: (e) => vote(m, e.currentTarget),
      }, el("span", { "aria-hidden": "true", text: m.voted ? "\u2605 " : "\u2606 " }), m.voted ? "Voted" : "Vote"));
    }
    if (typeof m.votes === "number") row.append(el("span", { class: "gal-count", text: `${m.votes} vote${m.votes === 1 ? "" : "s"}` }));
    if (m.mine && ownSection) {
      if (data.submissions_open) row.append(el("button", { type: "button", class: "btn btn-outline-primary btn-sm", onclick: () => openForm(m) }, "Edit"));
      row.append(el("button", { type: "button", class: "btn btn-outline-danger btn-sm", onclick: () => remove(m) }, "Delete"));
    }
    if (row.childNodes.length) cap.append(row);
    fig.append(cap);
    return fig;
  }

  async function vote(m, btn) {
    btn.disabled = true;
    try {
      const r = await rpc("gallery_vote", { p_id: m.id, p_vote: !m.voted });
      m.voted = r.voted;
      if (typeof r.votes === "number") m.votes = r.votes;
      data.my_votes = Object.assign({}, data.my_votes, { [String(r.project)]: r.used });
      const left = data.votes_per_project - r.used;
      toast(r.voted ? `Voted. ${left} vote${left === 1 ? "" : "s"} left for ${PROJECTS[m.project]}.` : `Vote taken back. ${left} left for ${PROJECTS[m.project]}.`, "ok");
      await render();
    } catch (e) {
      toast(e.message, "error");
      btn.disabled = false;
    }
  }

  async function remove(m) {
    if (!confirm(`Delete "${m.title}" from the gallery? Its votes are deleted too. This can't be undone.`)) return;
    try {
      const paths = await rpc("gallery_delete", { p_id: m.id });
      if (paths && paths.length) await auth.client.storage.from(BUCKET).remove(paths);
      toast("Deleted.", "ok");
      await load();
    } catch (e) {
      toast(e.message, "error");
    }
  }

  // ---- Larger view ------------------------------------------------------------------
  async function openView(m) {
    const dlg = el("dialog", { class: "gal-dialog gal-view", "aria-label": m.title });
    const close = () => { dlg.close(); dlg.remove(); };
    dlg.addEventListener("close", () => dlg.remove());
    dlg.addEventListener("click", (e) => { if (e.target === dlg) close(); });
    const frame = el("div", { class: "gal-full" }, el("p", { class: "gal-muted", text: "Loading\u2026" }));
    dlg.append(
      el("div", { class: "gal-dialog-head" },
        el("h2", { text: m.title }),
        el("button", { type: "button", class: "gal-x", "aria-label": "Close", onclick: close, text: "\u00d7" })),
      frame,
      el("p", { class: "gal-meta" }, `${PROJECTS[m.project] || "Other"} · ${m.author}`),
      m.caption ? el("p", { class: "gal-caption", text: m.caption }) : null,
      el("details", {}, el("summary", { text: "Map description (alt text)" }), el("p", { text: m.alt_text })));
    document.body.append(dlg);
    dlg.showModal();
    try {
      const urls = await signedUrls([m.image_path]);
      const src = urls[m.image_path];
      frame.replaceChildren(src
        ? el("a", { href: src, target: "_blank", rel: "noopener", title: "Open the full-size picture in a new tab" },
            el("img", { src, alt: m.alt_text, width: m.width, height: m.height }))
        : el("p", { class: "gal-muted", text: "Picture unavailable." }));
    } catch (e) {
      frame.replaceChildren(el("p", { class: "gal-error", text: "Couldn't load the picture: " + e.message }));
    }
  }

  // ---- Post or edit form -------------------------------------------------------------
  function openForm(m) {
    const editing = !!m;
    const dlg = el("dialog", { class: "gal-dialog gal-form-dialog", "aria-labelledby": "gal-form-title" });
    dlg.addEventListener("close", () => dlg.remove());
    const say = el("p", { class: "gal-form-msg", role: "status" });
    const preview = el("div", { class: "gal-preview" });
    const file = el("input", { type: "file", id: "gal-file", accept: "image/png,image/jpeg,image/webp,image/gif", required: !editing });
    const project = el("select", { id: "gal-project" },
      ORDER.map((p) => el("option", { value: String(p), selected: (m ? m.project : 1) === p }, PROJECTS[p])));
    const title = el("input", { type: "text", id: "gal-title", maxlength: "100", required: true, value: m ? m.title : "" });
    const alt = el("textarea", { id: "gal-alt", maxlength: "400", rows: "3", required: true });
    alt.value = m ? m.alt_text : "";
    const caption = el("textarea", { id: "gal-caption", maxlength: "600", rows: "3" });
    caption.value = m ? m.caption : "";
    const showName = el("input", { type: "checkbox", id: "gal-showname", checked: m ? m.show_name : false });
    let picked = null;

    file.addEventListener("change", async () => {
      picked = null;
      preview.replaceChildren();
      const f = file.files && file.files[0];
      if (!f) return;
      if (f.size > MAX_SOURCE_BYTES) { say.textContent = "That file is over 25 MB. Export the map smaller and try again."; return; }
      try {
        const { img, url } = await loadImage(f);
        picked = img;
        preview.append(el("img", { src: url, alt: "Preview of the map you picked" }));
        say.textContent = `${img.naturalWidth} \u00d7 ${img.naturalHeight} pixels` +
          (Math.max(img.naturalWidth, img.naturalHeight) > FULL_PX ? `; it will be made ${FULL_PX} pixels across.` : ".");
        if (Math.max(img.naturalWidth, img.naturalHeight) < 800) say.textContent += " That's small: labels may be hard to read. Try saving it larger (for example ggsave(..., width = 8, height = 6, dpi = 200)).";
      } catch (e) {
        say.textContent = e.message;
      }
    });

    const submit = el("button", { type: "submit", class: "btn btn-primary" }, editing ? "Save changes" : "Post map");
    const form = el("form", { method: "dialog", class: "gal-form" },
      el("div", { class: "gal-dialog-head" },
        el("h2", { id: "gal-form-title", text: editing ? "Edit your map" : "Post a map" }),
        el("button", { type: "button", class: "gal-x", "aria-label": "Close", onclick: () => dlg.close(), text: "\u00d7" })),
      editing ? null : el("div", { class: "gal-field" },
        el("label", { for: "gal-file", text: "Map picture (PNG, JPEG or WebP)" }), file,
        el("p", { class: "gal-help", text: "In R: ggsave(\"my-map.png\", width = 8, height = 6, dpi = 200), or tmap_save(m, \"my-map.png\")." }),
        preview),
      el("div", { class: "gal-field" }, el("label", { for: "gal-project", text: "Project" }), project),
      el("div", { class: "gal-field" }, el("label", { for: "gal-title", text: "Title" }), title),
      el("div", { class: "gal-field" }, el("label", { for: "gal-alt", text: "Describe the map for someone who can't see it (alt text)" }), alt,
        el("p", { class: "gal-help", text: "One or two sentences: what is mapped, where, and the main pattern. For example: \"Choropleth of median household income by census tract in Durham County; incomes are highest in the south and lowest near downtown.\"" })),
      el("div", { class: "gal-field" }, el("label", { for: "gal-caption", text: "Caption (optional)" }), caption,
        el("p", { class: "gal-help", text: "What the map shows, why you made it, and where the data came from." })),
      el("div", { class: "gal-check" }, showName, el("label", { for: "gal-showname", text: "Show my name with this map (for example \"Ada L.\"). If you leave this off, classmates see \"A classmate\"." })),
      data.require_approval && !data.instructor
        ? el("p", { class: "gal-help", text: editing ? "Changing the title, caption or description sends the map back to your instructor for approval." : "Your instructor will look at your map before your classmates can see it." })
        : null,
      say,
      el("div", { class: "gal-form-actions" }, submit,
        el("button", { type: "button", class: "btn btn-outline-secondary", onclick: () => dlg.close() }, "Cancel")));

    form.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (!title.value.trim() || !alt.value.trim()) { say.textContent = "Give the map a title and a description."; return; }
      submit.disabled = true;
      try {
        if (editing) {
          const status = await rpc("gallery_update", {
            p_id: m.id, p_project: Number(project.value), p_title: title.value.trim(),
            p_caption: caption.value.trim(), p_alt_text: alt.value.trim(), p_show_name: showName.checked,
          });
          toast(status === "pending" ? "Saved. It's waiting for your instructor's approval again." : "Saved.", "ok");
        } else {
          if (!picked) { say.textContent = "Pick the picture of your map first."; submit.disabled = false; return; }
          say.textContent = "Preparing the picture\u2026";
          const full = await shrink(picked, FULL_PX, 0.9);
          const thumb = await shrink(picked, THUMB_PX, 0.82);
          const id = uuid();
          const folder = `${auth.course}/${auth.user.id}/`;
          const fullPath = `${folder}${id}.${full.ext}`;
          const thumbPath = `${folder}${id}-thumb.${thumb.ext}`;
          say.textContent = `Uploading (${Math.round((full.blob.size + thumb.blob.size) / 1024)} KB)\u2026`;
          const store = auth.client.storage.from(BUCKET);
          const up1 = await store.upload(fullPath, full.blob, { contentType: full.blob.type, cacheControl: "86400", upsert: false });
          if (up1.error) throw new Error(up1.error.message);
          const up2 = await store.upload(thumbPath, thumb.blob, { contentType: thumb.blob.type, cacheControl: "86400", upsert: false });
          if (up2.error) { await store.remove([fullPath]); throw new Error(up2.error.message); }
          try {
            await rpc("gallery_submit", {
              p_course: auth.course, p_image_path: fullPath, p_thumb_path: thumbPath,
              p_project: Number(project.value), p_title: title.value.trim(), p_caption: caption.value.trim(),
              p_alt_text: alt.value.trim(), p_show_name: showName.checked, p_width: full.w, p_height: full.h,
            });
          } catch (err) {
            await store.remove([fullPath, thumbPath]);
            throw err;
          }
          toast(data.require_approval && !data.instructor ? "Posted. It will appear in the gallery once your instructor approves it." : "Posted to the gallery.", "ok");
        }
        dlg.close();
        await load();
      } catch (err) {
        say.textContent = /row-level security/i.test(err.message)
          ? "The gallery isn't taking new maps right now. Reload the page and try again."
          : err.message;
        submit.disabled = false;
      }
    });
    dlg.append(form);
    document.body.append(dlg);
    dlg.showModal();
  }

  // ---- Start -----------------------------------------------------------------------
  function start(detail) {
    if (auth || !detail || !detail.client) return;
    auth = detail;
    if (!auth.user || !auth.user.id) {
      message("Sign in with your own account to see the map gallery.");
      return;
    }
    loadUrlCache();
    message("Loading the gallery\u2026");
    load();
  }

  document.addEventListener("sds:unlocked", (e) => start(e.detail));
  if (window.sdsAuth) start(window.sdsAuth);
})();
