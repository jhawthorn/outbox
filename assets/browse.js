// What every page does in the browser besides the diff viewer (diffs.js):
// the branch and tag picker, finding a file by name, copying, keyboard
// shortcuts, filtering the branch list, rendering markdown, and
// remembering how branches are approved into a trunk. Pages work
// without it: the picker's menu links to the branch list, markdown shows
// as its source, and every button that only this drives is a convenience.
//
// Everything listens on the document, so the repository page, which swaps
// in new content when something changes (the script in views/layout.erb),
// needs only its markdown drawn again ("outbox:swap").

import { hasMatch, score, positions } from "fzy.js";
import { shebangLang } from "./lang.js";

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];

function el(tag, attrs = {}, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k === "class") e.className = v;
    else if (k === "text") e.textContent = v;
    else e.setAttribute(k, v === true ? "" : v);
  }
  e.append(...children.filter((c) => c != null));
  return e;
}

// A branch name or path in a URL: each segment escaped, slashes kept.
const urlPath = (path) => path.split("/").map(encodeURIComponent).join("/");

function toast(text) {
  const t = el("div", { class: "toast", role: "status", text });
  document.body.append(t);
  setTimeout(() => t.remove(), 1400);
}

// --- copying ------------------------------------------------------------

// navigator.clipboard only exists on https and localhost; a server on the
// LAN is neither, so fall back to the old way.
async function copy(text) {
  try {
    await navigator.clipboard.writeText(text);
  } catch {
    const area = el("textarea", { style: "position:fixed;opacity:0" });
    area.value = text;
    document.body.append(area);
    area.select();
    document.execCommand("copy");
    area.remove();
  }
  toast("Copied");
}

document.addEventListener("click", (e) => {
  const b = e.target.closest?.("[data-copy]");
  if (!b) return;
  e.preventDefault();
  copy(b.dataset.copy);
});

// --- menus that drop from a <details> -------------------------------------

// One open at a time; a click outside or Escape closes it.
document.addEventListener("click", (e) => {
  for (const d of $$("details.refpick[open], details.clone[open], details.approve-menu[open]")) {
    if (!d.contains(e.target)) d.open = false;
  }
});

// --- the branch and tag picker ------------------------------------------

const GROUPS = { branch: "Branches", tag: "Tags", remote: "Remote branches" };
let refsCache = null;

async function refs(url) {
  refsCache ??= fetch(url, { headers: { accept: "application/json" } }).then((r) => (r.ok ? r.json() : []));
  return refsCache;
}

function setupPicker(picker) {
  if (picker.dataset.ready) return;
  picker.dataset.ready = "1";
  const input = $("input.filter", picker);
  const list = $("ul.refs", picker);
  let all = [];
  let selected = 0;

  const draw = () => {
    const q = input.value.trim().toLowerCase();
    const shown = all.filter((r) => r.name.toLowerCase().includes(q)).slice(0, 200);
    list.replaceChildren();
    let group = null;
    shown.forEach((r, i) => {
      if (r.kind !== group) {
        group = r.kind;
        list.append(el("li", { class: "group", role: "presentation", text: GROUPS[r.kind] ?? r.kind }));
      }
      const a = el("a", {
        href: picker.dataset.href.replace("{rev}", urlPath(r.name)),
        class: r.name === picker.dataset.current ? "current" : null,
        role: "option",
        "aria-selected": String(i === selected),
      }, el("span", { class: "ref", text: r.name }), r.default ? el("span", { class: "badge same", text: "default" }) : null);
      list.append(el("li", {}, a));
    });
    if (!shown.length) list.append(el("li", { class: "group", text: "Nothing matches" }));
  };
  const options = () => $$("a[role=option]", list);
  const mark = () => options().forEach((a, i) => {
    a.setAttribute("aria-selected", String(i === selected));
    if (i === selected) a.scrollIntoView({ block: "nearest" });
  });

  const opened = async () => {
    if (!picker.open) return;
    for (const other of $$("details.refpick[open], details.clone[open], details.approve-menu[open]")) if (other !== picker) other.open = false;
    input.focus();
    all = await refs(picker.dataset.refsUrl);
    selected = 0;
    draw();
  };
  picker.addEventListener("toggle", opened);
  opened(); // set up by the first toggle, which this listener missed
  input.addEventListener("input", () => { selected = 0; draw(); });
  input.addEventListener("keydown", (e) => {
    const n = options().length;
    if (e.key === "ArrowDown") { selected = Math.min(selected + 1, n - 1); mark(); e.preventDefault(); }
    else if (e.key === "ArrowUp") { selected = Math.max(selected - 1, 0); mark(); e.preventDefault(); }
    else if (e.key === "Enter") { options()[selected]?.click(); e.preventDefault(); }
  });
}

document.addEventListener("toggle", (e) => {
  if (e.target.matches?.("details.refpick")) setupPicker(e.target);
}, true);

// --- the file finder ----------------------------------------------------

function highlighted(text, positions) {
  const out = document.createDocumentFragment();
  let last = 0;
  for (const p of positions) {
    if (p > last) out.append(text.slice(last, p));
    out.append(el("b", { text: text[p] }));
    last = p + 1;
  }
  out.append(text.slice(last));
  return out;
}

const finderFiles = new Map();

async function openFinder(button) {
  const treeBase = button.dataset.treeBase;
  const dialog = el("dialog", { class: "overlay finder", "aria-label": "Go to file" });
  const input = el("input", { class: "find", type: "text", placeholder: "Find a file…", "aria-label": "Find a file", spellcheck: "false", autocomplete: "off" });
  const list = el("ul", { role: "listbox" });
  const foot = el("div", { class: "foot", text: "Loading files…" });
  dialog.append(input, list, foot);
  document.body.append(dialog);
  dialog.addEventListener("close", () => dialog.remove());
  dialog.addEventListener("click", (e) => { if (e.target === dialog) dialog.close(); });
  dialog.showModal();

  const url = button.dataset.finder;
  if (!finderFiles.has(url)) {
    finderFiles.set(url, fetch(url).then((r) => (r.ok ? r.text() : Promise.reject(new Error(r.status)))).then((t) => (t ? t.split("\0") : [])));
  }
  let files = [];
  try {
    files = await finderFiles.get(url);
  } catch (err) {
    finderFiles.delete(url);
    foot.textContent = `Could not load the file list (${err.message}).`;
    return;
  }
  let selected = 0;
  let shown = [];
  const draw = () => {
    const q = input.value.replace(/\s+/g, "");
    if (!q) shown = files.slice(0, 50).map((f) => [f, []]);
    else {
      // fzy's ranking; ties keep git's order. Positions only for what is shown.
      const scored = [];
      for (const f of files) if (hasMatch(q, f)) scored.push([f, score(q, f)]);
      scored.sort((a, b) => b[1] - a[1]);
      shown = scored.slice(0, 50).map(([f]) => [f, positions(q, f)]);
    }
    selected = Math.min(selected, Math.max(shown.length - 1, 0));
    list.replaceChildren(...shown.map(([f, pos], i) => el("li", {}, el("a", {
      href: `${treeBase}/${urlPath(f)}`, role: "option", "aria-selected": String(i === selected),
    }, el("span", {}, highlighted(f, pos))))));
    foot.textContent = `${files.length.toLocaleString()} files · ↑↓ to choose · Enter to open · Esc to close`;
  };
  const mark = () => $$("a", list).forEach((a, i) => {
    a.setAttribute("aria-selected", String(i === selected));
    if (i === selected) a.scrollIntoView({ block: "nearest" });
  });
  input.addEventListener("input", () => { selected = 0; draw(); });
  input.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown" || (e.ctrlKey && e.key === "n")) { selected = Math.min(selected + 1, shown.length - 1); mark(); e.preventDefault(); }
    else if (e.key === "ArrowUp" || (e.ctrlKey && e.key === "p")) { selected = Math.max(selected - 1, 0); mark(); e.preventDefault(); }
    else if (e.key === "Enter") { $$("a", list)[selected]?.click(); e.preventDefault(); }
  });
  draw();
}

document.addEventListener("click", (e) => {
  const b = e.target.closest?.("[data-finder]");
  if (!b) return;
  e.preventDefault();
  openFinder(b);
});

// --- keyboard shortcuts -------------------------------------------------

const SHORTCUTS = [
  ["/", "Search code"],
  ["t", "Find a file by name"],
  ["y", "Make the URL a permalink (this commit, not the branch)"],
  ["b", "Blame the file"],
  ["h", "History of the file or directory"],
  ["j / k", "Next / previous file in a diff"],
  ["?", "This list"],
];

function showShortcuts() {
  if ($("dialog.shortcuts")) return;
  const dialog = el("dialog", { class: "overlay shortcuts", "aria-label": "Keyboard shortcuts" },
    el("h2", { text: "Keyboard shortcuts" }),
    el("table", { class: "keys" }, ...SHORTCUTS.map(([k, what]) => el("tr", {},
      el("td", {}, ...k.split(" / ").flatMap((key, i) => [i ? " / " : null, el("kbd", { text: key })])),
      el("td", { text: what })))));
  document.body.append(dialog);
  dialog.addEventListener("close", () => dialog.remove());
  dialog.addEventListener("click", (e) => { if (e.target === dialog) dialog.close(); });
  dialog.showModal();
}

document.addEventListener("click", (e) => {
  if (e.target.closest?.("[data-shortcuts]")) showShortcuts();
});

document.addEventListener("keydown", (e) => {
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  // Where it was typed: inside a shadow root (the editor in a diff), the
  // event's target is only the root's host.
  const at = e.composedPath?.()[0] ?? e.target;
  if (at.closest?.("input, textarea, select, [contenteditable], dialog") || e.target.closest?.("dialog")) {
    if (e.key === "Escape" && e.target.matches?.("[data-hotkey]")) e.target.blur();
    return;
  }
  if (e.key === "Escape") {
    for (const d of $$("details.refpick[open], details.clone[open], details.approve-menu[open]")) d.open = false;
    return;
  }
  const click = (sel) => {
    const target = $(sel);
    if (!target) return false;
    e.preventDefault();
    target.click();
    return true;
  };
  switch (e.key) {
    case "/": {
      const input = $("[data-hotkey='/']");
      if (input) { e.preventDefault(); input.focus(); input.select(); }
      break;
    }
    case "t": click("[data-finder]"); break;
    case "b": click("[data-hotkey-blame]"); break;
    case "h": click("[data-hotkey-history]"); break;
    case "?": e.preventDefault(); showShortcuts(); break;
    case "y": {
      const link = $("[data-permalink]");
      if (link) {
        e.preventDefault();
        history.pushState(history.state, "", link.getAttribute("href") + location.search + location.hash);
        toast("URL is now a permalink");
      }
      break;
    }
  }
});

// --- filtering a list ---------------------------------------------------

document.addEventListener("input", (e) => {
  const input = e.target.closest?.("input[data-filter]");
  if (!input) return;
  const q = input.value.trim().toLowerCase();
  let any = false;
  for (const row of $$(input.dataset.filter)) {
    const hit = !q || row.dataset.name.toLowerCase().includes(q);
    row.hidden = !hit;
    any ||= hit;
  }
  for (const group of $$("details.ref-group")) {
    const rows = $$(input.dataset.filter, group);
    const visible = rows.filter((r) => !r.hidden).length;
    group.hidden = visible === 0;
    if (q && visible) group.open = true;
  }
  const empty = $("[data-filter-empty]");
  if (empty) empty.hidden = any;
});

// --- markdown -----------------------------------------------------------

// Whatever is in the file is the pusher's, and the page is behind the
// reviewer's password, so it goes through DOMPurify with anything that can
// act removed: scripts and handlers (DOMPurify's own job), and forms, which
// could post an approval from this origin.
const FORBID_TAGS = ["form", "input", "button", "textarea", "select", "option", "style", "iframe", "frame", "object", "embed", "base", "link", "meta", "dialog",
  "video", "audio", "source", "picture", "track"];

function slug(text) {
  return text.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, "").replace(/\s/g, "-");
}

// A link relative to the file, made into a page here: into the tree for
// links, raw for images. Absolute URLs and anchors stay as they are.
function resolveRelative(href, base, root) {
  if (!href || /^([a-z][a-z0-9+.-]*:|#|\/\/)/i.test(href)) return null;
  const cut = href.search(/[?#]/);
  const path = cut < 0 ? href : href.slice(0, cut);
  const rest = cut < 0 ? "" : href.slice(cut);
  // A leading slash is the top of the repository, as on GitHub, and ".."
  // stops there: it cannot climb out of the branch into the URL.
  const parts = path.startsWith("/") ? [] : base.slice(root.length).split("/").filter(Boolean);
  for (const seg of path.split("/")) {
    if (seg === "..") parts.pop();
    else if (seg !== "." && seg !== "") parts.push(encodeURIComponent(decodeURIComponentSafe(seg)));
  }
  return [root, ...parts].join("/") + rest;
}

function decodeURIComponentSafe(s) {
  try { return decodeURIComponent(s); } catch { return s; }
}

async function renderMarkdown(article) {
  if (article.dataset.rendered) return;
  const source = $("pre.md-source", article)?.textContent;
  if (source == null) return;
  const [{ marked }, { default: DOMPurify }] = await Promise.all([import("marked"), import("dompurify")]);
  // GFM task lists come out as disabled checkboxes, which the form rule
  // below would remove; draw them as characters instead.
  const html = marked.parse(source, { gfm: true })
    .replace(/<input [^>]*type="checkbox"[^>]*>/g, (box) => (/checked/.test(box) ? "☑" : "☐"));
  const sanitized = DOMPurify.sanitize(html, {
    // HTML alone: SVG and MathML bring their own ways of loading things.
    USE_PROFILES: { html: true },
    FORBID_TAGS,
    FORBID_ATTR: ["style", "class", "id", "name", "form", "formaction", "srcset", "poster", "background"],
    ADD_ATTR: ["target"],
  });
  // Worked on in a document of its own, which loads nothing, until what
  // should not load is gone; then moved into the page.
  const clean = new DOMParser().parseFromString(sanitized, "text/html").body;
  const { treeBase, treeRoot, rawBase, rawRoot } = article.dataset;
  for (const a of clean.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href");
    const local = resolveRelative(href, treeBase, treeRoot);
    if (local) a.setAttribute("href", local);
    else if (/^https?:|^\/\//i.test(href)) { a.target = "_blank"; a.rel = "noopener noreferrer"; }
    else if (href.startsWith("#")) a.setAttribute("href", `#user-content-${href.slice(1)}`);
    else a.removeAttribute("target");
  }
  // Images from elsewhere wait to be asked for: loading one would tell
  // whoever wrote the file when it was read, and from where.
  for (const img of clean.querySelectorAll("img[src]")) {
    const src = img.getAttribute("src");
    const local = resolveRelative(src, rawBase, rawRoot);
    img.setAttribute("referrerpolicy", "no-referrer");
    img.setAttribute("loading", "lazy");
    let url = null;
    try { url = new URL(local ?? src, location.href); } catch {}
    if (local) img.setAttribute("src", local);
    if (url && url.origin !== location.origin && url.protocol !== "data:") {
      const host = url.host || url.protocol;
      const stand = el("a", { href: src, class: "ext-img", title: `Load ${src}`, text: `${img.getAttribute("alt") || "image"} (from ${host}; click to load)` });
      stand.addEventListener("click", (e) => {
        e.preventDefault();
        e.stopPropagation();
        stand.replaceWith(img);
      }, { once: true });
      img.replaceWith(stand);
    }
  }
  const seen = new Map();
  for (const h of clean.querySelectorAll("h1, h2, h3, h4, h5, h6")) {
    let id = slug(h.textContent);
    const n = seen.get(id) ?? 0;
    seen.set(id, n + 1);
    if (n) id += `-${n}`;
    h.id = `user-content-${id}`;
    h.prepend(el("a", { class: "anchor", href: `#user-content-${id}`, "aria-label": "Link to this section", text: "#" }));
  }
  article.replaceChildren(...clean.childNodes);
  article.dataset.rendered = "1";
  if (location.hash.startsWith("#user-content-")) document.getElementById(location.hash.slice(1))?.scrollIntoView();
}

// --- the last commit beside each entry of a directory --------------------

function ago(iso) {
  const s = Math.max(0, (Date.now() - Date.parse(iso)) / 1000);
  const units = [["year", 31536000], ["month", 2592000], ["week", 604800], ["day", 86400], ["hour", 3600], ["minute", 60]];
  for (const [unit, size] of units) {
    const n = Math.floor(s / size);
    if (n >= 1) return `${n} ${unit}${n === 1 ? "" : "s"} ago`;
  }
  return "just now";
}

async function treeCommits(table) {
  if (table.dataset.filled) return;
  table.dataset.filled = "1";
  const res = await fetch(table.dataset.commitsUrl, { headers: { accept: "application/json" } });
  if (!res.ok) return;
  const found = await res.json();
  for (const row of $$("tr[data-entry]", table)) {
    const c = found[row.dataset.entry];
    if (!c) continue;
    $("td.msg", row).replaceChildren(el("a", { href: `${table.dataset.commitBase}${c.sha}`, title: `${c.subject} — ${c.author}`, text: c.subject }));
    $("td.when", row).replaceChildren(el("span", { title: c.date, text: ago(c.date) }));
  }
}

// --- blame, highlighted -------------------------------------------------

// The blame table is the server's, a row a line; its code is coloured
// afterwards with the highlighter the file view uses, both themes at once,
// the dark one in a variable the stylesheet switches to.
const BLAME_MAX_LINES = 20000;

async function highlightBlame(box) {
  if (box.dataset.highlighted) return;
  box.dataset.highlighted = "1";
  const cells = $$("td.code", box);
  if (!cells.length || cells.length > BLAME_MAX_LINES) return;
  const { getSharedHighlighter, getFiletypeFromFileName } = await import("@pierre/diffs");
  let lang = getFiletypeFromFileName(box.dataset.blameFile);
  if (!lang || lang === "text") lang = shebangLang(cells[0].textContent);
  if (!lang) return;
  const highlighter = await getSharedHighlighter({ themes: ["pierre-light", "pierre-dark"], langs: [lang] });
  const code = cells.map((td) => td.textContent.replace(/[\r\n]/g, " ")).join("\n");
  const { tokens } = highlighter.codeToTokens(code, { lang, themes: { light: "pierre-light", dark: "pierre-dark" } });
  // A line the highlighter splits differently from git would put code
  // beside the wrong number and commit: then leave it plain.
  if (tokens.length !== cells.length) return;
  tokens.forEach((line, i) => {
    const td = cells[i];
    if (!td) return;
    td.replaceChildren(...line.map((t) => {
      const span = el("span", { text: t.content });
      for (const [k, v] of Object.entries(t.htmlStyle ?? {})) span.style.setProperty(k, v);
      return span;
    }));
  });
}

// The compare page's inputs suggest every branch and tag.
async function fillRefs(list) {
  if (list.dataset.filled) return;
  list.dataset.filled = "1";
  for (const r of await refs(list.dataset.refsUrl)) list.append(el("option", { value: r.name }));
}

// --- approving ------------------------------------------------------------

// How a branch is approved into its trunk (rebase or merge) is chosen from
// the approve button's menu once per repository, like GitHub's merge
// button, and offered again next time if it can be used then.
function remembered(split) {
  try {
    const value = localStorage.getItem(`outbox:${split.dataset.remember}`);
    const radio = $$("input[name=method]", split).find((r) => r.value === value);
    if (radio && !radio.disabled) radio.checked = true;
  } catch {}
}

document.addEventListener("change", (e) => {
  const split = e.target.closest?.(".split-button[data-remember]");
  if (!split) return;
  try { localStorage.setItem(`outbox:${split.dataset.remember}`, e.target.value); } catch {}
  const menu = e.target.closest("details");
  if (menu) {
    menu.open = false;
    $("button[type=submit]", split).focus();
  }
});

function hydrate() {
  for (const split of $$(".split-button[data-remember]")) remembered(split);
  for (const box of $$("[data-blame-file]")) highlightBlame(box).catch((err) => console.error("blame", err));
  for (const list of $$("datalist[data-refs-url]")) fillRefs(list).catch(() => {});
  for (const table of $$("table.tree[data-commits-url]")) treeCommits(table).catch((err) => console.error("tree commits", err));
  for (const article of $$("[data-markdown]")) {
    renderMarkdown(article).catch((err) => console.error("markdown", err));
  }
  // A line in a markdown file's URL means its code, not its preview.
  if (/^#L\d+/.test(location.hash) && $("[data-markdown]") && $("a[href$='?plain=1']")) {
    location.replace(`${location.pathname}?plain=1${location.hash}`);
  }
}

document.addEventListener("outbox:swap", hydrate);
hydrate();
