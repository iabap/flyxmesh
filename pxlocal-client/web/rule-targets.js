import { escapeHTML as escape, flagLabelHTML, flaggedName, groupLabelHTML } from "./popover.js";

const pageSize = 60;
const scopes = { all: "全部", favorites: "收藏", groups: "策略组", nodes: "节点" };
const marks = {
  group: "m3 7 9-4 9 4-9 4ZM3 12l9 4 9-4M3 17l9 4 9-4",
  star: "m12 3 2.9 5.9 6.5.9-4.7 4.6 1.1 6.5-5.8-3-5.8 3 1.1-6.5-4.7-4.6 6.5-.9Z",
  check: "m4 12 5 5L20 6",
};
const mark = (name) => `<svg class="icon target-${name}" viewBox="0 0 24 24"
  ${name === "star" ? 'role="img" aria-label="已收藏"' : 'aria-hidden="true"'}><path d="${marks[name]}"/></svg>`;

// Keep a short-lived index of display fields only. Never attach complete
// profiles to the DOM or keep the catalog alive after the dialog closes.
export function ruleTargetDirectory(groups, nodes, favorites) {
  const byName = new Map();
  const parents = new Map();
  const skipped = new Set();
  const starred = new Set(nodes.filter((node) => favorites.has(node.id)).map((node) => node.name));
  function eligible(name) {
    if (!name || byName.has(name)) return false;
    if (name !== name.trim() || /[,\p{Cc}]/u.test(name) || (name.length > 128 && [...name].length > 128)) {
      skipped.add(name);
      return false;
    }
    return true;
  }
  for (const { name, type, members } of groups) {
    const key = name.toLowerCase();
    for (const member of new Set(members)) {
      if (!parents.has(member)) parents.set(member, []);
      parents.get(member).push(key);
    }
    if (!eligible(name)) continue;
    byName.set(name, { name, kind: "groups", favorite: false, detail: `${type} · ${members.length} 个成员`,
      fields: [key, "策略组", type.toLowerCase()] });
  }
  for (const { name, protocol, label } of nodes) {
    if (!eligible(name)) continue;
    const memberships = parents.get(name) || [];
    byName.set(name, { name, kind: "nodes", favorite: starred.has(name),
      detail: memberships.length ? `${label} · ${memberships.length} 个策略组` : label,
      fields: [name.toLowerCase(), "节点", protocol.toLowerCase(), label.toLowerCase(), ...memberships] });
  }
  return { byName, skipped: skipped.size };
}

export function chooseRuleTarget({ directory, source, rule, selected, showDialog }) {
  const el = (key) => document.getElementById("rule-target-" + key);
  const dialog = el("dialog");
  if (dialog.open) return Promise.resolve();
  const search = el("search");
  const list = el("list");
  const defaultChoice = el("default");
  const filters = el("filters");
  const accept = document.getElementById("accept-rule-target");
  const entries = [...directory.byName.values()];
  const original = directory.byName.get(selected);
  const display = entries.filter((row) => row !== original);
  if (original) display.unshift(original);
  const hasFavorites = entries.some((row) => row.favorite);
  const hasGroups = entries.some((row) => row.kind === "groups");
  let draft = selected;
  let matches = [];
  let scope = "all";
  let page = 0;
  let result;
  const lifetime = new AbortController();
  const listen = (node, type, handler) => node.addEventListener(type, handler, { signal: lifetime.signal });

  search.value = "";
  el("context").textContent = rule ? `${source} · ${rule.value}` : source;
  filters.hidden = !hasGroups && !hasFavorites;
  el("limits").hidden = !directory.skipped;
  el("limits").textContent = directory.skipped
    ? `已略过 ${directory.skipped} 个名称格式不支持或超过 128 字符的目标。` : "";
  accept.textContent = rule ? "更新规则" : "使用此出口";

  function syncChoice() {
    const missing = draft && !directory.byName.has(draft);
    defaultChoice.setAttribute("aria-pressed", String(!draft));
    for (const control of list.querySelectorAll("button[data-choice]")) {
      control.setAttribute("aria-pressed", String(matches[Number(control.dataset.choice)].name === draft));
    }
    const selectedRow = list.querySelector('[data-choice][aria-pressed="true"]');
    setTabStop(selectedRow || list.querySelector("button[data-choice]"));
    const status = el("selection");
    status.textContent = missing ? `原目标不可用 · ${draft}` : `已选 · ${draft || "默认主代理"}`;
    status.title = status.textContent;
    status.classList.toggle("target-unavailable", !!missing);
    accept.disabled = selected === draft || !!missing;
  }

  function setTabStop(active) {
    for (const control of list.querySelectorAll("button[data-choice]")) {
      control.tabIndex = control === active ? 0 : -1;
    }
  }

  function renderPage() {
    const start = page * pageSize;
    const visible = matches.slice(start, start + pageSize);
    const end = start + visible.length;
    list.innerHTML = visible.map((entry, i) => {
      const group = entry.kind === "groups";
      const title = group ? groupLabelHTML(entry.name) : flagLabelHTML(flaggedName(entry.name));
      return `<button type="button" data-choice="${i + start}">
        <span class="target-caption">${group ? mark("group") : ""}<span>${title}</span>${entry.favorite ? mark("star") : ""}</span>
        <small>${escape(entry.detail)}</small>${mark("check")}</button>`;
    }).join("") || (entries.length ? '<div class="empty">没有匹配的出口。<button type="button" data-reset>清除筛选</button></div>'
      : '<p class="empty">当前来源没有可指定的出口，可先使用默认主代理。</p>');
    list.scrollTop = 0;
    el("count").textContent = matches.length > pageSize
      ? `${start + 1}–${end} / ${matches.length} 个出口` : `${matches.length} 个出口`;
    el("prev").parentElement.hidden = matches.length <= pageSize;
    el("prev").disabled = !start;
    el("next").disabled = end >= matches.length;
    syncChoice();
  }

  function filter() {
    const terms = search.value.trim().toLowerCase().split(/\s+/u).filter(Boolean);
    const counts = { all: 0, favorites: 0, groups: 0, nodes: 0 };
    page = 0;
    matches = display.filter((entry) => {
      if (!terms.every((term) => entry.fields.some((field) => field.includes(term)))) return false;
      counts.all++;
      counts[entry.kind]++;
      if (entry.favorite) counts.favorites++;
      return scope === "all" || scope === entry.kind || (scope === "favorites" && entry.favorite);
    });
    for (const control of filters.querySelectorAll("button")) {
      const key = control.dataset.scope;
      control.hidden = key === "favorites" ? !hasFavorites : !hasGroups && key !== "all";
      control.setAttribute("aria-pressed", String(scope === key));
      control.textContent = `${scopes[key]} ${counts[key]}`;
    }
    renderPage();
  }

  function turn(delta) {
    if (page + delta < 0 || (page + delta) * pageSize >= matches.length) return;
    page += delta;
    renderPage();
    list.querySelector(delta > 0 ? "button:first-child" : "button:last-child")?.focus();
  }

  listen(el("prev"), "click", () => turn(-1));
  listen(el("next"), "click", () => turn(1));
  listen(search, "input", filter);
  listen(filters, "click", (event) => {
    const control = event.target.closest("button[data-scope]");
    if (control) { scope = control.dataset.scope; filter(); }
  });
  listen(search, "keydown", (event) => {
    if (event.isComposing || !["ArrowDown", "Enter"].includes(event.key)) return;
    event.preventDefault();
    list.querySelector("button[data-choice]")?.focus();
  });
  listen(list, "focusin", (event) => {
    const item = event.target.closest("button[data-choice]");
    if (item) setTabStop(item);
  });
  listen(list, "keydown", (event) => {
    const item = event.target.closest("button[data-choice]");
    if (!item) return;
    switch (event.key) {
      case "ArrowDown": item.nextElementSibling ? item.nextElementSibling.focus() : turn(1); break;
      case "ArrowUp": item.previousElementSibling ? item.previousElementSibling.focus() : page ? turn(-1) : search.focus(); break;
      case "PageUp": turn(-1); break;
      case "PageDown": turn(1); break;
      case "Home": list.firstElementChild.focus(); break;
      case "End": list.lastElementChild.focus(); break;
      default: return;
    }
    event.preventDefault();
  });
  listen(list, "click", (event) => {
    if (event.target.closest("[data-reset]")) {
      scope = "all";
      search.value = "";
      filter();
      search.focus();
      return;
    }
    const item = event.target.closest("button[data-choice]");
    if (item) {
      draft = matches[Number(item.dataset.choice)].name;
      syncChoice();
      if (event.detail === 0 && !accept.disabled) accept.focus();
    }
  });
  listen(defaultChoice, "click", () => { draft = ""; syncChoice(); });
  listen(accept, "click", () => { result = draft; dialog.close(); });
  for (const id of ["close-rule-target", "cancel-rule-target"]) {
    listen(document.getElementById(id), "click", () => dialog.close());
  }
  filter();
  showDialog(dialog);
  dialog.scrollTop = 0;
  return new Promise((resolve) => {
    listen(dialog, "close", () => {
      lifetime.abort();
      search.value = "";
      list.replaceChildren();
      el("selection").textContent = el("selection").title = el("context").textContent = "";
      resolve(result);
    });
  });
}
