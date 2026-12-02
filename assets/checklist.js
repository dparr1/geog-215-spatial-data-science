// Semester Checklist page (checklist.qmd). Ticks, the filter, and "hide
// finished" are saved in this browser only (localStorage); nothing is sent
// to the server. Without JavaScript the page is a plain list with checkboxes.
(function () {
  const lists = document.querySelectorAll(".ck-list");
  if (!lists.length) return;
  const KEY = document.getElementById("ck-tools").dataset.store || "sds-checklist";
  const items = Array.from(document.querySelectorAll(".ck-item"));
  const tools = document.getElementById("ck-tools");
  tools.hidden = false;

  function load() {
    try { return JSON.parse(localStorage.getItem(KEY)) || {}; } catch (e) { return {}; }
  }
  function save(state) {
    try { localStorage.setItem(KEY, JSON.stringify(state)); } catch (e) { /* private mode */ }
  }
  const state = load();
  state.done = state.done || {};

  const today = new Date();
  const todayIso = today.getFullYear() + "-" + String(today.getMonth() + 1).padStart(2, "0") +
    "-" + String(today.getDate()).padStart(2, "0");

  items.forEach(function (li) {
    const box = li.querySelector("input[type=checkbox]");
    box.checked = !!state.done[li.dataset.id];
    if (li.dataset.date < todayIso) li.classList.add("ck-late");
    box.addEventListener("change", function () {
      if (box.checked) state.done[li.dataset.id] = 1; else delete state.done[li.dataset.id];
      save(state);
      refresh();
    });
  });

  // Filters
  const filters = Array.from(document.querySelectorAll(".ck-filter"));
  filters.forEach(function (b) {
    b.addEventListener("click", function () {
      state.filter = b.dataset.filter;
      save(state);
      refresh();
    });
  });
  const hide = document.getElementById("ck-hide-done");
  hide.checked = !!state.hide;
  hide.addEventListener("change", function () { state.hide = hide.checked; save(state); refresh(); });

  document.getElementById("ck-clear").addEventListener("click", function () {
    if (!Object.keys(state.done).length) return;
    const b = this;
    if (b.dataset.confirm !== "1") {          // two clicks instead of a dialog
      b.dataset.confirm = "1";
      b.textContent = "Click again to clear all ticks";
      setTimeout(function () { b.dataset.confirm = ""; b.textContent = "Clear my ticks"; }, 4000);
      return;
    }
    state.done = {};
    save(state);
    items.forEach(function (li) { li.querySelector("input").checked = false; });
    b.dataset.confirm = ""; b.textContent = "Clear my ticks";
    refresh();
  });

  // This week: the first week whose last task is today or later.
  const thisWeek = Array.from(lists).find(function (ul) { return ul.dataset.end >= todayIso; });
  if (thisWeek) thisWeek.classList.add("ck-this-week");
  document.getElementById("ck-jump").addEventListener("click", function () {
    const target = thisWeek || lists[lists.length - 1];
    const h = target.closest("section") || target;
    h.scrollIntoView({ behavior: "smooth", block: "start" });
  });

  function link(li) {
    const a = li.querySelector(".ck-text a");
    const t = li.querySelector(".ck-text").textContent;
    const when = li.querySelector(".ck-when").textContent;
    const el = document.createElement("li");
    const s = document.createElement("strong");
    s.textContent = when + ": ";
    el.appendChild(s);
    if (a) { const c = a.cloneNode(true); el.appendChild(c); } else el.appendChild(document.createTextNode(t));
    return el;
  }

  function refresh() {
    const f = (state.filter || "all").split(" ");
    filters.forEach(function (b) { b.setAttribute("aria-pressed", String(b.dataset.filter === (state.filter || "all"))); });
    let done = 0;
    items.forEach(function (li) {
      const isDone = !!state.done[li.dataset.id];
      if (isDone) done++;
      li.classList.toggle("ck-done", isDone);
      const show = (f[0] === "all" || f.includes(li.dataset.cat)) && !(state.hide && isDone);
      li.classList.toggle("ck-hidden", !show);
    });
    // Hide a week whose tasks are all hidden.
    lists.forEach(function (ul) {
      const any = ul.querySelector(".ck-item:not(.ck-hidden)");
      const sec = ul.closest("section");
      if (sec) sec.classList.toggle("ck-hidden", !any);
    });
    document.getElementById("ck-done").textContent = done;
    document.getElementById("ck-bar-fill").style.width = (100 * done / items.length) + "%";
    document.querySelector(".ck-bar").setAttribute("aria-valuenow", done);

    // Up next: the first 4 unfinished tasks dated today or later, plus a
    // count of unfinished tasks whose date has passed.
    const next = items.filter(function (li) { return !state.done[li.dataset.id] && li.dataset.date >= todayIso; }).slice(0, 4);
    const behind = items.filter(function (li) { return !state.done[li.dataset.id] && li.dataset.date < todayIso; }).length;
    const box = document.getElementById("ck-next");
    box.textContent = "";
    if (next.length) {
      const p = document.createElement("strong");
      p.textContent = "Up next:";
      box.appendChild(p);
      const ul = document.createElement("ul");
      next.forEach(function (li) { ul.appendChild(link(li)); });
      box.appendChild(ul);
    }
    if (behind) {
      const p = document.createElement("div");
      p.textContent = behind + (behind === 1 ? " unticked task has" : " unticked tasks have") +
        " a date that has passed (marked “past date”).";
      box.appendChild(p);
    }
  }
  refresh();
})();
