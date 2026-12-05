"use strict";

const $ = (selector) => document.querySelector(selector);
const all = (selector) => [...document.querySelectorAll(selector)];
const token = location.hash.slice(1) || sessionStorage.getItem("pxlocal-token");
if (location.hash) {
  sessionStorage.setItem("pxlocal-token", token);
  history.replaceState(null, "", "/");
}
const root = document.documentElement;
const desktop = window.chrome?.webview;
root.toggleAttribute("data-desktop", Boolean(desktop));
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
function setTheme(theme) {
  const color = theme === "dark" || theme === "light" ? theme : (systemTheme.matches ? "dark" : "light");
  if (root.dataset.theme === color) return;
  root.dataset.theme = color;
  $("#theme").setAttribute("aria-pressed", String(color === "dark"));
  $("#theme span").textContent = color === "dark" ? "浅色主题" : "深色主题";
  desktop?.postMessage(color);
}
setTheme();
$("#theme").onclick = (e) => perform(async () => {
  const theme = root.dataset.theme === "dark" ? "light" : "dark";
  await command("theme", { theme }, "");
}, e.currentTarget);
systemTheme.addEventListener("change", () => { if (!config?.theme) setTheme(); });

document.addEventListener("contextmenu", (e) => {
  if (!e.target.closest("input, textarea, code, .logs")) e.preventDefault();
});

let config, status, isWindows;
let tab = "overview";
let portsDirty = false;
let pending = false;
let actionVersion = 0;
let changingEngine = false;
let exiting = false;
let noticeTimer;
let logs = [];
const escape = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
}[c]));
const local = (port) => `127.0.0.1:${port}`;
const iconPaths = {
  alert: "m10.3 4.8-7.2 13A2 2 0 0 0 4.9 21h14.2a2 2 0 0 0 1.8-3.2l-7.2-13a2 2 0 0 0-3.4 0ZM12 9v4m0 4h.01",
  monitor: "M3 4h18v13H3zM8 21h8m-4-4v4",
  terminal: "M3 5h18v14H3z m4 4 3 3-3 3m6 0h4",
  startup: "M12 3v9m-5-6a8 8 0 1 0 10 0",
};
const icon = (name) => `<svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="${iconPaths[name]}"/></svg>`;
const button = (label, action, id = "", css = "") =>
  `<button type="button" class="${css}" data-action="${action}" data-id="${escape(id)}">${label}</button>`;
const badge = (label, css = "") => `<span class="badge ${css}">${escape(label)}</span>`;
const engines = { https: "内置 HTTPS", mihomo: "Mihomo", singbox: "sing-box", xray: "Xray" };
const modes = { rule: "规则分流", global: "全局代理", direct: "全局直连" };
const statuses = { running: "运行中", stopped: "已停止", error: "异常", switching: "切换中…" };

async function api(path, payload, signal) {
  if (pending && siteRouteActions.has(path)) {
    siteMutating = true;
    syncSitePage();
  }
  const headers = { "X-PxLocal-Token": token || "" };
  const options = { headers, cache: "no-store", signal };
  if (payload !== undefined) {
    options.method = "POST";
    headers["Content-Type"] = "application/json";
    options.body = JSON.stringify(payload);
  }
  const res = await fetch("/api/" + path, options);
  if (!res.ok) throw new Error((await res.text()).trim());
  return res.json();
}

function notify(text, failure = false) {
  clearTimeout(noticeTimer);
  all("#notice, .dialog-notice").forEach((notice) => { notice.hidden = true; });
  const el = $("dialog[open] .dialog-notice") || $("#notice");
  (el.id === "notice" ? $("#notice-text") : el).textContent = text;
  el.dataset.error = String(failure);
  el.hidden = false;
  noticeTimer = setTimeout(() => { el.hidden = true; }, failure ? 8000 : 3000);
}

$("#notice").addEventListener("click", () => { $("#notice").hidden = true; });

const copyTimers = new WeakMap();
function showCopied(button) {
  const label = button.querySelector("span");
  clearTimeout(copyTimers.get(button));
  if (!button.hasAttribute("data-copied")) label.dataset.original = label.textContent;
  button.toggleAttribute("data-copied", true);
  label.textContent = "✓ 已复制";
  copyTimers.set(button, setTimeout(() => {
    button.removeAttribute("data-copied");
    label.textContent = label.dataset.original;
  }, 1400));
}

async function perform(work, element) {
  if (pending || exiting || !config) return;
  const hadFocus = document.activeElement === element;
  pending = true;
  actionVersion++;
  if (element) element.disabled = true;
  try {
    await work();
  } catch (err) {
    notify(err.message || "操作失败", true);
  } finally {
    pending = false;
    if (siteMutating) {
      siteMutating = false;
      syncSitePage();
    }
    if (element && !exiting) {
      element.disabled = false;
      if (hadFocus && document.activeElement === document.body) {
        const replacement = element.isConnected ? element : all("button, input").find((control) =>
          sameControl(element, control) && !control.disabled && !control.closest("[hidden], dialog:not([open])"));
        replacement?.focus({ preventScroll: true });
      }
    }
  }
}

async function command(action, data = {}, message = "已保存") {
  await api(action, data);
  await refresh();
  if (message) notify(message);
}

async function refresh() {
  const version = actionVersion;
  const data = await api("state");
  if (version !== actionVersion || exiting) return;
  config = data.config;
  xrayNodes = data.xray_nodes || [];
  xrayActive = data.xray_active;
  status = data.status;
  isWindows = data.windows;
  render();
  void pollClash();
  if (tab === "rules") void pollFeedRules();
}

function activate(name) {
  if (tab !== name) $("main").scrollTop = 0;
  tab = name;
  all("main > section").forEach((pane) => { pane.hidden = pane.id !== tab; });
  all("nav [role=tab]").forEach((control) => {
    control.setAttribute("aria-selected", String(control.dataset.tab === tab));
    control.tabIndex = control.dataset.tab === tab ? 0 : -1;
  });
  if (tab === "logs" && config) pollLogs()?.catch(() => {});
  if (tab === "rules" && config) {
    renderCustomRules();
    renderFeedRules();
    void pollFeedRules();
  }
  if (config) pollClash();
  syncSitePage();
}

function sameControl(from, to) {
  const keys = ["action", "id", "feedAuto", "setting", "ruleToggle", "ruleAction", "ruleMove", "ruleDelete"];
  return (from.id && from.id === to.id) || keys.some((key) => from.dataset[key] !== undefined)
    && keys.every((key) => from.dataset[key] === to.dataset[key]);
}

function replaceMarkup(container, markup) {
  const focused = document.activeElement;
  container.innerHTML = markup;
  if (focused && !focused.isConnected) {
    [...container.querySelectorAll("button, input")].find((control) => sameControl(focused, control))
      ?.focus({ preventScroll: true });
  }
}

function navigateTabs(event, tabs, orientation, select) {
  const index = tabs.indexOf(event.target);
  if (index < 0) return;
  const [previous, next] = orientation === "vertical" ? ["ArrowUp", "ArrowDown"] : ["ArrowLeft", "ArrowRight"];
  const destinations = { [previous]: (index + tabs.length - 1) % tabs.length, [next]: (index + 1) % tabs.length,
    Home: 0, End: tabs.length - 1 };
  const target = tabs[destinations[event.key]];
  if (!target) return;
  event.preventDefault();
  select(target);
  target.focus();
}

all("[data-tab]").forEach((control) => {
  control.onclick = (e) => {
    e.preventDefault();
    activate(control.dataset.tab);
    if (control.tagName === "A") $("#tab-overview").focus();
  };
});
$("nav").onkeydown = (event) => navigateTabs(event, all("nav [role=tab]"), "vertical", (control) => activate(control.dataset.tab));

document.addEventListener("keydown", (event) => {
  if (event.defaultPrevented || event.isComposing || $("dialog[open]")) return;
  const { altKey, ctrlKey, metaKey, shiftKey } = event;
  if (altKey && !ctrlKey && !metaKey && !shiftKey && /^Digit[1-6]$/.test(event.code)) {
    event.preventDefault();
    const control = all("nav [role=tab]")[Number(event.code.at(-1)) - 1];
    activate(control.dataset.tab);
    control.focus();
    return;
  }
  if (!config || altKey || shiftKey) return;
  const key = event.key.toLowerCase();
  const editable = event.target.closest?.("input, textarea, select, [contenteditable]");
  if ((ctrlKey && !metaKey && key === "k") || (!ctrlKey && !metaKey && key === "/" && !editable)) {
    const search = $(`#${tab} input[type=search]:not([hidden] input)`);
    if (!search) return;
    event.preventDefault();
    search.focus();
  }
});

function isSwitching() {
  return changingEngine || status.state === "switching";
}

function renderStatus() {
  const switching = isSwitching();
  if (switching) cancelCoreRequests();
  const el = $("#status");
  el.dataset.state = switching ? "switching" : status.state;
  const label = statuses[el.dataset.state];
  const statusText = el.querySelector("span");
  if (statusText.textContent !== label) statusText.textContent = label;
  $("#fault-box").hidden = !status.fault;
  $("#fallback").hidden = switching || config.engine === "https" || status.running;
  $("#proxy-hint").hidden = !isWindows || !status.running || config.settings.system_proxy;
  $("#fault").textContent = status.fault || "";
  $("#toggle").disabled = switching;
  $("#toggle").dataset.running = String(status.running);
  $("#toggle span").textContent = status.running ? "停止代理" : "启动代理";
  const statusTraffic = !clashEngine() ? status.traffic : null;
  if (switching || !status.running ||
      (!clashEngine() && (!statusTraffic || trafficRevision !== status.site_revision))) clearTraffic();
  trafficRevision = status.site_revision;
  all("[data-engine]").forEach((control) => {
    control.disabled = switching;
    control.setAttribute("aria-pressed", String(control.dataset.engine === config.engine));
  });
  all("[data-mode]").forEach((el) => el.setAttribute("aria-pressed", String(el.dataset.mode === config.mode)));
  renderNodes();
  if (tab === "overview" && !switching && status.running && statusTraffic) recordTraffic(statusTraffic);
  syncSitePage();
}

const byteUnits = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"];
function bytes(value) {
  if (value == null) return "未知";
  const unit = Math.min(byteUnits.length - 1, Math.floor(Math.log2(Math.max(1, value)) / 10));
  return `${(value / (1024 ** unit)).toLocaleString(undefined, { maximumFractionDigits: 1 })} ${byteUnits[unit]}`;
}

function dateTime(value) {
  return !value || value.startsWith("0001-") ? "尚未同步" : new Date(value).toLocaleString();
}

function feedMetrics(feed) {
  const sub = feed.subscription || {};
  const used = (sub.upload_bytes || 0) + (sub.download_bytes || 0);
  const quota = sub.total_bytes === 0 ? "不限流量" : sub.total_bytes > 0 ? `总配额 ${bytes(sub.total_bytes)}` : "未提供流量配额";
  const percent = sub.total_bytes > 0 ? 100 * used / sub.total_bytes : null;
  const usage = sub.upload_bytes != null || sub.download_bytes != null
    ? `已用 ${bytes(used)}${percent == null ? "" : ` · ${percent.toLocaleString(undefined, { maximumFractionDigits: 1 })}%`}` : "";
  const tier = percent >= 95 ? "danger" : percent >= 80 ? "warn" : "normal";
  const progress = percent == null ? "" : `<progress aria-label="流量使用量" data-usage="${tier}" value="${Math.min(used, sub.total_bytes)}" max="${sub.total_bytes}"></progress>`;
  return `<div class="feed-metrics">
    <div class="quota-usage"><span>${escape(usage || quota)}</span>${usage ? `<small>${escape(quota)}</small>` : ""}</div>
    ${progress}
    ${usage ? `<div class="quota-detail"><small>上传 ${bytes(sub.upload_bytes)}</small><small>下载 ${bytes(sub.download_bytes)}</small></div>` : ""}
    <small>上次同步 · ${escape(dateTime(feed.synced_at))}${feed.url ? ` · 每 ${escape(sub.update_interval_hours || 12)} 小时` : ""}</small>
    ${feed.sync_error ? `<div class="feed-error warning" role="status">${icon("alert")}<span>${escape(feed.sync_error)}</span></div>` : ""}
    ${(sub.notices || []).map((notice) => `<small>${escape(notice)}</small>`).join("")}
  </div>`;
}

function feedHealth(feed) {
  const expiry = feed.subscription?.expire_time;
  const badges = [];
  if (expiry > 0) {
    const date = new Date(expiry * 1000);
    const days = Math.ceil((date - Date.now()) / 86400000);
    badges.push(`<span class="badge ${days <= 0 ? "danger-chip" : days <= 7 ? "warning-chip" : "good-chip"}" title="${escape(date.toLocaleString())}">${days <= 0 ? "已到期" : `剩余 ${days} 天`}</span>`);
  } else {
    badges.push(badge(expiry === 0 ? "无到期限制" : feed.url ? "未提供到期时间" : "离线配置"));
  }
  return badges.join("");
}

function autoToggle(feed) {
  return feed.url ? `<label class="auto-sync">自动同步<input type="checkbox" role="switch" data-feed-auto="${escape(feed.id)}" ${feed.auto_sync ? "checked" : ""}></label>` : "";
}

function render() {
  setTheme(config.theme);
  const isClash = clashEngine();
  const activeFeed = config.feeds.find((feed) => feed.id === activeNodeFeedId());
  const summary = activeFeed || config.feeds[0];
  $("#https-protection").hidden = isClash;
  $("#rule-fallback-bar").hidden = isClash;
  $("#overview-feed").innerHTML = summary
    ? `<div class="feed-heading"><strong>${escape(summary.name)}</strong><div class="label-line">${feedHealth(summary)}</div></div>${feedMetrics(summary)}`
    : '<p class="empty">导入订阅后可查看流量和到期时间。</p>';
  $("#add-profile").hidden = config.engine !== "https";
  replaceMarkup($("#addresses"), [["HTTP", config.http_port], ["SOCKS5", config.socks_port]].map(([kind, port]) =>
    `<div><span class="badge">${kind}</span><code>${local(port)}</code><button type="button" class="quiet" data-action="copy-address" data-id="${local(port)}" aria-label="复制 ${kind} 监听地址"><span>复制</span></button></div>`,
  ).join(""));
  if (!portsDirty) {
    $("#ports").elements.http_port.value = config.http_port;
    $("#ports").elements.socks_port.value = config.socks_port;
  }
  replaceMarkup($("#integration"), [
    ["system_proxy", "系统代理", "monitor"],
    ["env_vars", "用户环境变量", "terminal", "HTTP_PROXY / HTTPS_PROXY"],
    ["auto_start", "开机自启", "startup"],
  ].map(([key, title, glyph, note]) => `
    <label class="setting">${icon(glyph)}<span>${title}${note ? `<small>${note}</small>` : ""}</span>
    <input type="checkbox" role="switch" data-setting="${key}" ${config.settings[key] ? "checked" : ""} ${isWindows ? "" : "disabled"}>
    </label>`).join("") + (isWindows
    ? '<p class="small">停止或退出时恢复系统代理和环境变量。</p>'
    : '<p class="small">当前平台仅提供本机代理。</p>'));

  $("#nav-feeds").textContent = config.feeds.length;
  replaceMarkup($("#feeds"), config.feeds.map((f) => `
    <article class="surface feed">
      <header class="feed-heading"><h2>${escape(f.name)}</h2><div class="label-line">${feedHealth(f)}</div></header>
      <div class="label-line">
        ${f.kind === "flyx" ? badge("FLYX", "core-badge") : ""}
        ${f.yaml ? badge("Mihomo", "core-badge") : ""}
        ${f.singbox ? badge("sing-box", "core-badge") : ""}
        ${f.base64 ? badge("Xray", "core-badge") : ""}
        ${f.id === activeFeed?.id ? badge("当前生效", "feed-state good-chip") : ""}
        ${f.id === config.mihomo_feed && config.engine !== "mihomo" ? badge("Mihomo 已选配置", "feed-state active") : ""}
        ${f.id === config.singbox_feed && config.engine !== "singbox" ? badge("sing-box 已选配置", "feed-state active") : ""}
      </div>
      ${feedMetrics(f)}
      <footer class="feed-actions">
        ${autoToggle(f)}
        <div class="actions">
          ${f.yaml && f.id !== config.mihomo_feed ? button("用于 Mihomo", "mihomo-feed", f.id) : ""}
          ${f.singbox && f.id !== config.singbox_feed ? button("用于 sing-box", "singbox-feed", f.id) : ""}
          ${button("查看节点", "view-feed", f.id)}
          ${f.url ? button("立即同步", "sync", f.id) : ""}
          ${button("移除", "delete-feed", f.id, "quiet destructive")}
        </div>
      </footer>
    </article>`).join("") || '<p class="surface empty">还没有订阅。可拉取在线链接，或离线导入配置。</p>');
  renderCustomRules();
  renderRuleFallback();
  renderStatus();
  if (tab === "rules") {
    renderFeedRules();
    void pollFeedRules();
  }
}

async function changeEngine(action, data, message) {
  changingEngine = true;
  renderStatus();
  try {
    await api(action, data);
    await refresh();
    notify(message);
  } finally {
    changingEngine = false;
    renderStatus();
    void pollClash();
  }
}

all("[data-engine]").forEach((el) => {
  el.onclick = () => perform(() => changeEngine("engine", { engine: el.dataset.engine }, "已切换代理内核"), el);
});
$("#fallback").onclick = (e) => perform(() => changeEngine("fallback", {}, "内置 HTTPS 已启动"), e.currentTarget);
document.addEventListener("change", (e) => {
  const id = e.target.dataset.feedAuto;
  if (!id) return;
  const enabled = e.target.checked;
  e.target.checked = !enabled;
  perform(() => command("feed-auto", { id, enabled }), e.target);
});
$("#toggle").onclick = (e) => perform(() => command("run", { running: !status.running }, ""), e.currentTarget);
all("[data-mode]").forEach((el) => {
  el.onclick = () => perform(() => command("mode", { mode: el.dataset.mode }, "已切换分流模式"), el);
});
$("#ports").oninput = () => { portsDirty = true; };
$("#ports").onsubmit = (e) => {
  e.preventDefault();
  const data = Object.fromEntries(new FormData(e.target));
  perform(async () => {
    await api("ports", { http_port: Number(data.http_port), socks_port: Number(data.socks_port) });
    portsDirty = false;
    await refresh();
    notify("监听端口已保存");
  }, e.submitter);
};
$("#integration").onchange = (e) => {
  if (!e.target.dataset.setting) return;
  const settings = { ...config.settings, [e.target.dataset.setting]: e.target.checked };
  e.target.checked = !e.target.checked;
  perform(() => command("settings", { settings }), e.target);
};
const confirmDialog = $("#confirm-dialog");
let confirmPending = false;
const dialogOpeners = new WeakMap();

function showDialog(modal) {
  dialogOpeners.set(modal, document.activeElement);
  modal.showModal();
}

all("dialog").forEach((modal) => {
  let clickedBackdrop = false;
  modal.addEventListener("pointerdown", (event) => { clickedBackdrop = event.target === modal; });
  modal.addEventListener("click", (event) => {
    if (clickedBackdrop && event.target === modal) modal.close();
    clickedBackdrop = false;
  });
  modal.addEventListener("close", () => {
    if (document.activeElement !== document.body) return; // Native dialog focus restoration succeeded.
    const opener = dialogOpeners.get(modal);
    const replacement = opener && all("button, input").find((control) =>
      sameControl(opener, control) && !control.disabled && !control.closest("[hidden], dialog:not([open])"));
    (replacement || $(`#tab-${tab}`))?.focus({ preventScroll: true });
  });
});

function askConfirm({ title, message, confirmLabel, danger = false }) {
  if (pending || exiting || confirmPending) return Promise.resolve(false);
  $("#confirm-title").textContent = title;
  $("#confirm-message").textContent = message;
  const accept = $("#confirm-accept");
  accept.textContent = confirmLabel;
  accept.classList.toggle("danger", danger);
  confirmDialog.dataset.danger = String(danger);
  confirmDialog.returnValue = "";
  confirmPending = true;
  showDialog(confirmDialog);
  return new Promise((resolve) => {
    confirmDialog.addEventListener("close", () => {
      confirmPending = false;
      resolve(confirmDialog.returnValue === "accept");
    }, { once: true });
  });
}
$("#confirm-cancel").onclick = () => confirmDialog.close();
$("#confirm-accept").onclick = () => confirmDialog.close("accept");

$("#quit").onclick = async (e) => {
  const control = e.currentTarget;
  if (!await askConfirm({ title: "退出 FlyxMesh？", message: "将停止代理并恢复系统代理和环境变量。", confirmLabel: "退出" })) return;
  perform(async () => {
    await api("quit", {});
    exiting = true;
    cancelCoreRequests();
    syncSitePage();
    if (!desktop) notify("FlyxMesh 已退出，可以关闭此页面");
    clearInterval(refreshTimer);
    clearTraffic();
    $("#toggle").disabled = true;
    $("#test-current").disabled = true;
    $("#status").dataset.state = "stopped";
    $("#status span").textContent = "已退出";
  }, control);
};

const form = $("#profile-form");
const dialog = $("#profile-dialog");
function editProfile(p) {
  form.reset();
  form.elements.port.value = 443;
  $("#profile-title").textContent = p ? "编辑节点" : "新增节点";
  $("#sync-warning").hidden = !p?.feed;
  for (const [key, value] of Object.entries(p || {})) {
    if (key === "insecure") form.elements.insecure.checked = value;
    else if (form.elements.namedItem(key)) form.elements.namedItem(key).value = value;
  }
  $("#profile-edit-actions").innerHTML = p ? button("复制节点", "copy-profile", p.id, "quiet") + button("删除节点", "delete-profile", p.id, "quiet destructive") : "";
  $("#tls-warning").hidden = !form.elements.insecure.checked;
  dialog.querySelector(".dialog-notice").hidden = true;
  showDialog(dialog);
}
$("#add-profile").onclick = () => editProfile(null);
$("#close-profile").onclick = () => dialog.close();
form.elements.insecure.onchange = () => { $("#tls-warning").hidden = !form.elements.insecure.checked; };
form.onsubmit = (e) => {
  e.preventDefault();
  const profile = Object.fromEntries(new FormData(form));
  profile.port = Number(profile.port);
  profile.insecure = form.elements.insecure.checked;
  perform(async () => {
    await api("save-profile", { profile });
    if (!profile.id) {
      nodeFeed = manualFeed;
      resetNodeFilters();
    }
    await refresh();
    dialog.close();
    form.reset();
    notify("节点已保存");
  }, e.submitter);
};
dialog.addEventListener("close", () => form.reset());

document.addEventListener("click", async (e) => {
  const el = e.target.closest("[data-action]");
  if (!el || !config) return;
  const { action, id } = el.dataset;
  if (action === "profiles") {
    activate("profiles");
    $("#node-search").focus();
    return;
  }
  if (action === "node-feed" || action === "view-feed") {
    perform(async () => {
      const feed = config.feeds.find((item) => item.id === id);
      const supported = clashEngine() && feed?.[config.engine === "singbox" ? "singbox" : "yaml"];
      if (supported && id !== activeClashFeed()) {
        await api(config.engine + "-feed", { id });
        nodeFeed = null;
        await refresh();
      } else {
        nodeFeed = supported ? null : id;
      }
      if (action === "view-feed") {
        resetNodeFilters();
        activate("profiles");
        $("#node-search").focus();
      }
      renderNodes();
    }, el);
    return;
  }
  if (action === "node-test") { testNodes(scopedNodes().filter((node) => node.id === id)); return; }
  if (action === "node-group") { selectedGroup = id; renderNodes(); return; }
  if (action === "toggle-groups") { groupsExpanded = !groupsExpanded; renderNodes(); return; }
  if (action === "node-select") {
    perform(async () => {
      if (clashEngine()) {
        const name = selectedGroup;
        const scope = nodeScope();
        await api("mihomo-select", { group: name, name: id });
        const group = scope === nodeScope() ? clashProxies[name] : null;
        if (group) group.now = id;
        renderNodes();
        notify("已切换节点");
      } else {
        await command(config.engine === "xray" ? "xray-select" : "select", { id }, "已切换节点");
      }
    }, el);
    return;
  }
  if (action === "edit") { editProfile(config.profiles.find((p) => p.id === id)); return; }
  if (action === "delete-profile" && !await askConfirm({
    title: "删除此节点？", message: "此节点将从节点列表移除。", confirmLabel: "删除节点", danger: true,
  })) return;
  if (action === "delete-feed" && !await askConfirm({
    title: "移除此订阅？", message: "此订阅及其全部节点都将被移除。", confirmLabel: "移除订阅", danger: true,
  })) return;
  perform(async () => {
    if (action === "copy-address") {
      await navigator.clipboard.writeText(id);
      showCopied(el);
      notify("地址已复制");
    } else {
      try {
        await command(action, { id }, "");
        if (action === "copy-profile" || action === "delete-profile") dialog.close();
        notify(({ sync: "订阅已同步", "delete-feed": "订阅已移除", "mihomo-feed": "已选择 Mihomo 配置",
          "singbox-feed": "已选择 sing-box 配置" })[action] || "节点配置已更新");
      } catch (err) {
        if (action === "sync") await refresh();
        throw err;
      }
    }
  }, el);
});

$("#feed-url").onsubmit = (e) => {
  e.preventDefault();
  const form = e.target;
  perform(async () => {
    try {
      await command("subscribe", { link: form.elements.link.value, kind: form.elements.kind.value }, "订阅已同步");
    } catch (err) {
      await refresh();
      throw err;
    }
    form.reset();
  }, e.submitter);
};
function readFile(file, limit = 2) {
  if (file.size > limit * 1024 * 1024) throw new Error(`文件不能超过 ${limit} MB`);
  return file.text();
}
const importDialog = $("#import-dialog");
const importTabs = all("#import-tabs [role=tab]");
function selectImportTab(selected) {
  importTabs.forEach((control) => {
    const active = control === selected;
    control.setAttribute("aria-selected", String(active));
    control.tabIndex = active ? 0 : -1;
    document.getElementById(control.getAttribute("aria-controls")).hidden = !active;
  });
  importDialog.querySelector(".dialog-notice").hidden = true;
}

$("#open-import").onclick = () => {
  importDialog.querySelector(".dialog-notice").hidden = true;
  showDialog(importDialog);
  $("#import-tabs [aria-selected=true]").focus();
};
$("#close-import").onclick = () => importDialog.close();
importTabs.forEach((control) => { control.onclick = () => selectImportTab(control); });
$("#import-tabs").onkeydown = (event) => navigateTabs(event, importTabs, "horizontal", selectImportTab);

all(".dropzone").forEach((zone) => {
  const input = zone.querySelector("input");
  const list = zone.querySelector(".file-list");
  function showFiles() {
    list.textContent = Array.from(input.files, (file) => file.name).join("\n");
    list.hidden = !input.files.length;
  }
  input.addEventListener("change", showFiles);
  input.form.addEventListener("reset", () => queueMicrotask(showFiles));
  for (const type of ["dragenter", "dragover"]) {
    zone.addEventListener(type, (event) => {
      if (!event.dataTransfer.types.includes("Files")) return;
      event.preventDefault();
      zone.dataset.dragging = "";
      event.dataTransfer.dropEffect = "copy";
    });
  }
  zone.addEventListener("dragleave", (event) => {
    if (!zone.contains(event.relatedTarget)) zone.removeAttribute("data-dragging");
  });
  zone.addEventListener("drop", (event) => {
    event.preventDefault();
    zone.removeAttribute("data-dragging");
    const files = event.dataTransfer.files;
    if (!files.length) return;
    if (!input.multiple && files.length > 1) { notify("此类型每次只能选择一个文件。", true); return; }
    input.files = files;
    showFiles();
  });
});

function importForm(selector, action) {
  $(`${selector} form`).onsubmit = (e) => {
    e.preventDefault();
    const form = e.target;
    perform(async () => {
      const texts = await Promise.all([...form.elements.files.files].map((file) => readFile(file, ["import-mihomo", "import-singbox", "import-xray"].includes(action) ? 8 : 2)));
      if (form.elements.text.value.trim()) texts.push(form.elements.text.value);
      if (!texts.length) throw new Error("请粘贴配置内容或选择文件");
      const name = form.elements.namedItem("name")?.value || form.elements.files.files[0]?.name;
      await command(action, { texts, name }, "");
      form.reset();
      importDialog.close();
      notify("导入完成");
    }, e.submitter);
  };
}
importForm("#feed-json", "import-flyx");
importForm("#feed-yaml", "import-mihomo");
importForm("#feed-singbox", "import-singbox");
importForm("#feed-xray", "import-xray");

function highlightMatch(text, matcher) {
  let markup = "";
  let end = 0;
  for (const match of text.matchAll(matcher)) {
    markup += escape(text.slice(end, match.index)) + `<mark>${escape(match[0])}</mark>`;
    end = match.index + match[0].length;
  }
  return markup + escape(text.slice(end));
}

function searchMatcher(query) {
  return new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"), "giu");
}

const ruleTypeLabels = {
  domain_suffix: "DOMAIN-SUFFIX",
  domain: "DOMAIN",
  domain_keyword: "KEYWORD",
  ip_cidr: "IP-CIDR",
};
const ruleTypePlaceholders = {
  domain_suffix: "输入域名或粘贴网址，如 openai.com",
  domain: "输入完整域名，如 api.github.com",
  domain_keyword: "输入域名关键词，如 google",
  ip_cidr: "输入 IP 或 CIDR，如 1.1.1.1 或 203.0.113.0/24",
};

function customRules() {
  return Array.isArray(config?.custom_rules) ? config.custom_rules : [];
}

async function saveCustomRules(next, message) {
  await api("custom-rules", { custom_rules: next });
  await refresh();
  if (message) notify(message);
}

function renderCustomRules() {
  const list = customRules();
  $("#custom-rule-count").textContent = list.length;
  $("#clear-custom-rules").hidden = !list.length;
  const container = $("#custom-rule-list");
  if (!list.length) {
    container.innerHTML = '<p class="empty">暂无自定义规则。在上方输入域名、网址、关键词或 IP 即可快速添加，支持回车提交。</p>';
    return;
  }
  replaceMarkup(container, list.map((rule, index) => `
    <div class="custom-rule-row" data-enabled="${rule.enabled}">
      <input type="checkbox" role="switch" data-rule-toggle="${escape(rule.id)}" aria-label="启用规则 ${escape(rule.value)}" ${rule.enabled ? "checked" : ""}>
      <span class="badge">${escape(ruleTypeLabels[rule.type] || rule.type)}</span>
      <code>${escape(rule.value)}</code>
      <select class="rule-action-select" data-rule-action="${escape(rule.id)}" data-action-kind="${escape(rule.action)}" aria-label="规则动作 ${escape(rule.value)}">
        <option value="proxy"${rule.action === "proxy" ? " selected" : ""}>走代理</option>
        <option value="direct"${rule.action === "direct" ? " selected" : ""}>直连</option>
        <option value="reject"${rule.action === "reject" ? " selected" : ""}>拒绝</option>
      </select>
      <div class="rule-row-actions">
        <button type="button" class="quiet" data-rule-move="up" data-id="${escape(rule.id)}" aria-label="上移" title="上移优先级"${index === 0 ? " disabled" : ""}>↑</button>
        <button type="button" class="quiet" data-rule-move="down" data-id="${escape(rule.id)}" aria-label="下移" title="下移优先级"${index === list.length - 1 ? " disabled" : ""}>↓</button>
        <button type="button" class="quiet destructive" data-rule-delete="${escape(rule.id)}" aria-label="删除 ${escape(rule.value)}" title="删除">×</button>
      </div>
    </div>`).join(""));
}

function renderRuleFallback() {
  if (!config) return;
  const current = config.rule_fallback || "";
  for (const input of all("#rule-fallback input[name=rule-fallback]")) {
    input.checked = input.value === current;
  }
  const subDefault = feedRulesData?.feed_default;
  $("#fallback-auto-label").textContent = subDefault === "proxy"
    ? "跟随订阅（默认代理）" : subDefault === "direct" ? "跟随订阅（默认直连）" : "跟随订阅（默认直连）";
}

$("#custom-rule-type").onchange = (e) => {
  $("#custom-rule-value").placeholder = ruleTypePlaceholders[e.target.value] || "";
};

$("#custom-rule-form").onsubmit = (e) => {
  e.preventDefault();
  const form = e.target;
  const value = form.elements.value.value.trim();
  if (!value) return;
  const entry = {
    type: form.elements.type.value,
    value,
    action: form.elements.action.value,
    enabled: true,
  };
  perform(async () => {
    await saveCustomRules([entry, ...customRules()], "已添加自定义规则并生效");
    form.elements.value.value = "";
    form.elements.value.focus();
  }, e.submitter);
};

$("#custom-rule-list").addEventListener("change", (e) => {
  const toggleId = e.target.dataset.ruleToggle;
  if (toggleId) {
    const enabled = e.target.checked;
    e.target.checked = !enabled;
    const next = customRules().map((r) => (r.id === toggleId ? { ...r, enabled } : r));
    perform(() => saveCustomRules(next, enabled ? "规则已启用" : "规则已暂停"), e.target);
    return;
  }
  const actionId = e.target.dataset.ruleAction;
  if (actionId) {
    const action = e.target.value;
    const next = customRules().map((r) => (r.id === actionId ? { ...r, action } : r));
    perform(() => saveCustomRules(next, "规则动作已更新"), e.target);
  }
});

$("#custom-rule-list").addEventListener("click", (e) => {
  const moveBtn = e.target.closest("button[data-rule-move]");
  if (moveBtn) {
    const id = moveBtn.dataset.id;
    const dir = moveBtn.dataset.ruleMove === "up" ? -1 : 1;
    const list = customRules().slice();
    const index = list.findIndex((r) => r.id === id);
    const target = index + dir;
    if (index < 0 || target < 0 || target >= list.length) return;
    [list[index], list[target]] = [list[target], list[index]];
    perform(() => saveCustomRules(list, "规则顺序已更新"), moveBtn);
    return;
  }
  const delBtn = e.target.closest("button[data-rule-delete]");
  if (delBtn) {
    const id = delBtn.dataset.ruleDelete;
    const next = customRules().filter((r) => r.id !== id);
    perform(() => saveCustomRules(next, "规则已删除"), delBtn);
  }
});

$("#clear-custom-rules").onclick = async (e) => {
  const control = e.currentTarget;
  if (!await askConfirm({
    title: "清空自定义规则？",
    message: "将移除所有自定义规则，订阅分流规则不受影响。",
    confirmLabel: "清空自定义", danger: true,
  })) return;
  perform(() => saveCustomRules([], "已清空自定义规则"), control);
};

$("#rule-fallback").onchange = (e) => {
  if (e.target.name !== "rule-fallback") return;
  const fallback = e.target.value;
  perform(() => command("rule-fallback", { rule_fallback: fallback }, "兜底策略已生效"), e.target);
};

const ruleImportDialog = $("#rule-import-dialog");
$("#open-rule-import").onclick = () => {
  ruleImportDialog.querySelector(".dialog-notice").hidden = true;
  showDialog(ruleImportDialog);
  ruleImportDialog.querySelector("textarea").focus();
};
$("#close-rule-import").onclick = () => ruleImportDialog.close();
$("#rule-import-form").onsubmit = (e) => {
  e.preventDefault();
  const form = e.target;
  perform(async () => {
    const chunks = [];
    for (const file of form.elements.files.files) {
      chunks.push(await readFile(file, 2));
    }
    if (form.elements.text.value.trim()) chunks.push(form.elements.text.value);
    if (!chunks.length) throw new Error("请粘贴规则内容或选择文件");
    const result = await api("custom-rules-import", {
      text: chunks.join("\n"),
      action: form.elements.action.value,
    });
    form.reset();
    ruleImportDialog.close();
    await refresh();
    notify(`已导入 ${result.added} 条规则${result.skipped ? `，跳过 ${result.skipped} 条` : ""}`);
  }, e.submitter);
};

$("#export-rules").onclick = () => {
  const payload = { custom_rules: customRules(), rule_fallback: config.rule_fallback || "" };
  const url = URL.createObjectURL(new Blob([JSON.stringify(payload, null, 2)], { type: "application/json" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = "flyxmesh-rules.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
};

let logsPaused = false;
let logsRequest;
const logLevels = all("#log-level button");
const logLabels = logLevels.map((control) => control.textContent);

function renderLogs() {
  const level = $("#log-level [aria-pressed=true]").dataset.level;
  const filter = $("#log-search").value.trim().toLowerCase();
  const counts = new Map();
  for (const log of logs) counts.set(log.level, (counts.get(log.level) || 0) + 1);
  logLevels.forEach((control, i) => {
    const kind = control.dataset.level;
    const count = kind ? counts.get(kind) || 0 : logs.length;
    control.textContent = `${logLabels[i]} ${count}`;
    control.toggleAttribute("data-has-logs", count > 0);
  });
  $("#log-list").innerHTML = logs.slice().reverse().filter((log) =>
    (!level || log.level === level) &&
    `${log.level} ${log.target || ""} ${log.message}`.toLowerCase().includes(filter),
  ).map((log) => `
    <div class="log"><time>${escape(new Date(log.at).toLocaleTimeString(undefined, { hour12: false }))}</time>
      <span class="level" data-level="${escape(log.level)}">${escape(log.level)}</span>
      <span>${formatLog(log.message)}${log.target ? ` <code>${escape(log.target)}</code>` : ""}</span></div>`,
  ).join("") || '<p class="empty">暂无符合条件的日志。</p>';
}
function formatLog(message) {
  // Core summaries put the optional recognized node label after the second separator.
  const node = message.match(/^((?:mihomo|sing-?box|xray) [^·]+ · [^·]+ · )(.+)$/i);
  if (node) return `${escape(node[1])}<code>${escape(node[2])}</code>`;
  return escape(message).replace(/\b(?:HTTP \d{3}|SOCKS5|TLS|CONNECT|EOF)\b/g, "<code>$&</code>");
}
function pollLogs(force = false) {
  if (!force && (logsPaused || logsRequest)) return;
  const request = api("logs");
  logsRequest = request;
  return request.then((current) => {
    if (logsRequest !== request) return;
    current ||= [];
    if (JSON.stringify(current) === JSON.stringify(logs) && $("#log-list").hasChildNodes()) return;
    logs = current;
    renderLogs();
  }).catch((err) => {
    if (logsRequest === request) throw err;
  }).finally(() => {
    if (logsRequest === request) logsRequest = undefined;
  });
}

$("#pause-logs").onclick = (event) => {
  logsPaused = !logsPaused;
  const control = event.currentTarget;
  control.setAttribute("aria-pressed", String(logsPaused));
  control.querySelector("span").textContent = logsPaused ? "继续刷新" : "暂停刷新";
  if (logsPaused) logsRequest = undefined;
  else if (config) pollLogs()?.catch((err) => notify(err.message, true));
};
$("#log-level").onclick = (event) => {
  const selected = event.target.closest("button[data-level]");
  if (!selected) return;
  all("#log-level button").forEach((control) => control.setAttribute("aria-pressed", String(control === selected)));
  renderLogs();
};
$("#log-search").oninput = renderLogs;
$("#diagnostics").onclick = (e) => perform(async () => {
  const report = await api("diagnostics");
  await navigator.clipboard.writeText(report);
  showCopied($("#diagnostics"));
  notify("脱敏诊断已复制");
}, e.currentTarget);
$("#clear-logs").onclick = (e) => perform(async () => {
  await api("clear-logs", {});
  await pollLogs(true);
}, e.currentTarget);

let clashProxies = {};
let selectedGroup = "";
let groupsExpanded = false;
const visibleGroupCount = 6;
let clashKey = "";
let clashTraffic = null;
let trafficRevision;
const trafficLimit = 28;
const trafficHistory = [];
let trafficSampleTime = 0;
let clashRequest;
let clashProxyRevision = -1;
let feedRulesData = null;
let feedRulesKey = "";
let feedRulesRequest = null;
let xrayNodes = [];
let xrayActive = "";
let byDelay = false;
let nodeFilter = "all";
let ruleFilter = "all";
let nodeMarkup = "";
let groupMarkup = "";
let feedMarkup = "";
let nodeFeed = null;
let nodeFeedEngine;
const manualFeed = "manual";
const allFeeds = "all";
const latencies = new Map();
const testing = new Set();
const batches = new Map();
let nodeTestController = new AbortController();
const testKey = (scope, id) => `${scope}\n${id}`;

function clashEngine() {
  return ["mihomo", "singbox"].includes(config?.engine);
}

function activeClashFeed() {
  return config.engine === "singbox" ? config.singbox_feed : config.mihomo_feed;
}

function nodeScope() {
  const feed = config.feeds.find((item) => item.id === activeClashFeed());
  if (clashEngine()) return `${config.engine}:${feed?.id}:${feed?.yaml}:${feed?.singbox}`;
  return config.engine;
}

function groupPriority(name, group) {
  const label = name.toLowerCase().replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, "");
  if (["global", "direct", "全球直连", "漏网之鱼", "兜底", "final", "fallback"].includes(label)) return 3;
  if (isSelector(group) && ["节点选择", "proxy", "select", "代理选择"].includes(label)) return 0;
  if (/^(ai\b|openai\b|chatgpt\b|claude\b|人工智能|流媒体|telegram\b|netflix\b|youtube\b)/.test(label)) return 1;
  return 2;
}

function groupEntries() {
  return Object.entries(clashProxies).filter(([, value]) => value.all?.length).sort(([a, left], [b, right]) =>
    groupPriority(a, left) - groupPriority(b, right) ||
    Number(isSelector(right)) - Number(isSelector(left)) || a.localeCompare(b));
}

function renderNodeGroups(groups, unavailableFeed) {
  const container = $("#node-groups");
  container.hidden = !groups.length || Boolean(unavailableFeed);
  const collapsible = groups.length > visibleGroupCount;
  let visible = groups;
  if (collapsible && !groupsExpanded) {
    visible = groups.slice(0, visibleGroupCount);
    const selectedIndex = groups.findIndex(([name]) => name === selectedGroup);
    if (selectedIndex >= visibleGroupCount) visible[visibleGroupCount - 1] = groups[selectedIndex];
  }
  const markup = visible.map(([name, group]) => `
    <button type="button" data-action="node-group" data-id="${escape(name)}" aria-pressed="${name === selectedGroup}">
      <strong>${escape(name)}</strong>${group.now ? `<span title="${escape(group.now)}">${escape(group.now)}</span>` : ""}
    </button>`).join("") + (collapsible ? `
    <button type="button" class="group-toggle quiet" data-action="toggle-groups" aria-expanded="${groupsExpanded}">
      ${groupsExpanded ? "收起 ▴" : `展开全部 (${groups.length}) ▾`}
    </button>` : "");
  if (markup !== groupMarkup) {
    replaceMarkup(container, markup);
    groupMarkup = markup;
  }
}

function isSelector(group) {
  return group?.type?.toLowerCase() === "selector";
}

function nodeRows() {
  if (config.engine === "xray") return xrayNodes;
  if (config.engine === "https") return config.profiles.map((p) => ({ ...p, protocol: p.protocol || "https" }));
  const names = clashProxies[selectedGroup]?.all || Object.keys(clashProxies);
  return names.map((name) => ({ id: name, name, protocol: clashProxies[name]?.type }));
}

function activeNodeFeedId() {
  if (clashEngine()) return activeClashFeed();
  const node = nodeRows().find((item) => item.id === currentNodeId());
  return node ? node.feed || manualFeed : undefined;
}

function nodeFeedOptions(rows) {
  if (clashEngine()) {
    const version = config.engine === "singbox" ? "singbox" : "yaml";
    return config.feeds.filter((feed) => feed[version]);
  }
  const counts = new Map();
  for (const node of rows) {
    const id = node.feed || manualFeed;
    counts.set(id, (counts.get(id) || 0) + 1);
  }
  const options = config.feeds.filter((feed) => counts.has(feed.id))
    .map((feed) => ({ id: feed.id, name: feed.name, count: counts.get(feed.id) }));
  if (config.engine === "https" && counts.has(manualFeed)) {
    options.push({ id: manualFeed, name: "手动节点", count: counts.get(manualFeed) });
  }
  if (options.length >= 2) {
    options.push({ id: allFeeds, name: config.engine === "xray" ? "全部订阅" : "全部", count: rows.length });
  }
  return options;
}

function scopedNodes(rows = nodeRows()) {
  if (clashEngine()) return nodeFeed === null ? rows : [];
  const selected = nodeFeed || activeNodeFeedId() || nodeFeedOptions(rows)[0]?.id;
  return selected === allFeeds ? rows : rows.filter((node) => (node.feed || manualFeed) === selected);
}

function renderNodeFeeds(rows) {
  const options = nodeFeedOptions(rows);
  const active = activeNodeFeedId();
  if (nodeFeed !== null && !options.some(({ id }) => id === nodeFeed) &&
      !config.feeds.some(({ id }) => id === nodeFeed)) nodeFeed = null;
  const selected = nodeFeed ?? active ?? options[0]?.id;
  $("#node-feeds").hidden = !options.length;
  const markup = options.map(({ id, name, count }) => `
    <button type="button" data-action="node-feed" data-id="${escape(id)}" aria-pressed="${id === selected}"
      ${id === active ? 'aria-current="true"' : ""} title="${escape(name)}${id === active ? " · 当前生效" : ""}">
      ${id === active ? '<span class="feed-dot" aria-hidden="true"></span>' : ""}
      <span class="feed-name">${escape(name)}</span>${count == null ? "" : `<small>${count} 个</small>`}
    </button>`).join("");
  if (markup !== feedMarkup) {
    replaceMarkup($("#node-feed-options"), markup);
    feedMarkup = markup;
  }
}

function resetNodeFilters() {
  $("#node-search").value = "";
  nodeFilter = "all";
  for (const control of all("#node-filter button")) {
    control.setAttribute("aria-pressed", String(control.dataset.filter === nodeFilter));
  }
}

function latencyFor(scope, id) {
  const cached = latencies.get(scope)?.get(id);
  const live = scope === "https" ? status.probes[id] : undefined;
  return live && (!cached || Date.parse(live.at) > Date.parse(cached.at)) ? live : cached ?? live;
}

function protocolName(type = "") {
  return ({ https: "HTTPS", http: "HTTP", socks: "SOCKS5", socks5: "SOCKS5", shadowsocks: "SS",
    hysteria2: "Hysteria2", anytls: "AnyTLS", selector: "Selector", urltest: "URLTest",
    direct: "直连", reject: "拒绝", fallback: "Fallback", "load-balance": "Load Balance", loadbalance: "Load Balance" })[type.toLowerCase()] || type.toUpperCase();
}

function latencyDisplay(result, busy = false) {
  if (busy) return { speed: "idle", value: "测速中…", title: "正在测速" };
  if (!result) return { speed: "idle", value: "--", title: "未测速" };
  if (result.error) return { speed: "timeout", value: "超时", title: result.error };
  const speed = result.latency_ms < 300 ? "fast" : result.latency_ms <= 1000 ? "medium" : "slow";
  return { speed, value: `${result.latency_ms} ms`, title: `延迟 ${result.latency_ms} 毫秒` };
}

function clearTraffic() {
  clashTraffic = null;
  trafficHistory.length = 0;
  trafficSampleTime = 0;
  $("#traffic-chart").hidden = true;
}

function recordTraffic(traffic) {
  if (!Number.isFinite(traffic?.up) || !Number.isFinite(traffic.down)) return;
  const now = Date.now();
  if (now - trafficSampleTime < 1500) return;
  trafficSampleTime = now;
  trafficHistory.push(traffic);
  if (trafficHistory.length > trafficLimit) trafficHistory.shift();
  const max = Math.max(1, ...trafficHistory.flatMap(({ up, down }) => [up, down]));
  const step = 540 / Math.max(1, trafficHistory.length - 1);
  for (const channel of ["down", "up"]) {
    const points = trafficHistory.map((sample, i) => [
      Number((540 - step * (trafficHistory.length - 1 - i)).toFixed(2)),
      Number((62 - 59 * Math.max(0, sample[channel]) / max).toFixed(2)),
    ]);
    if (points.length === 1) points.unshift([540 - step, points[0][1]]);
    const [start] = points;
    let line = `M${start.join(" ")}`;
    for (let i = 1; i < points.length; i++) {
      const [x0, y0] = points[i - 1];
      const [x, y] = points[i];
      const mid = ((x0 + x) / 2).toFixed(2);
      line += ` C${mid} ${y0} ${mid} ${y} ${x} ${y}`;
    }
    $(`#traffic-${channel}-line`).setAttribute("d", line);
    $(`#traffic-${channel}-fill`).setAttribute("d", `${line} V64 H${start[0]} Z`);
  }
  $("#traffic-chart").hidden = false;
}

function currentNodeId() {
  return clashEngine() ? clashProxies[selectedGroup]?.now :
    config.engine === "xray" ? xrayActive : config.active;
}

function renderConnection(selected, node, scope) {
  const isClash = clashEngine();
  const traffic = status.running && !isSwitching() ? (isClash ? clashTraffic?.traffic : status.traffic) : null;
  const result = selected ? latencyFor(scope, selected) : null;
  const busy = Boolean(selected && testing.has(testKey(scope, selected)));
  const latency = latencyDisplay(result);
  const test = $("#test-current");
  test.disabled = isSwitching() || !node || busy || (isClash && !status.running);
  test.querySelector("span").textContent = busy ? "测速中…" : "测速";
  const detail = $("#active-detail");
  $("#active-engine").textContent = engines[config.engine];
  $("#active-mode").textContent = modes[config.mode];
  $("#active-caption").textContent = isClash ? "当前策略组" : "当前节点";
  $("#active-node").textContent = isClash ? selectedGroup || "尚未选择策略组" : node?.name || "尚未配置节点";
  $("#active-node").title = $("#active-node").textContent;
  const feedId = activeNodeFeedId();
  const feedName = feedId === manualFeed ? "手动节点" : config.feeds.find((feed) => feed.id === feedId)?.name;
  const source = $("#active-feed");
  source.textContent = feedName ? `节点来源 · ${feedName}` : "";
  source.title = source.textContent;
  source.hidden = !feedName;
  if (isClash) {
    detail.textContent = selected ? `当前节点 · ${selected}` : "";
  } else if (node) {
    const protocol = protocolName(node.protocol);
    if (config.mode === "direct") detail.textContent = `${protocol} · 当前流量直连`;
    else if (config.engine === "https") {
      const tls = node.insecure ? "已跳过证书验证" : result?.error ? "TLS / CONNECT 探测失败" : result ? "TLS / CONNECT 探测通过" : "等待 TLS / CONNECT 探测";
      detail.textContent = `${protocol} · ${tls}`;
    } else {
      detail.textContent = `${protocol} · ${result?.error ? "连接探测失败" : result ? "连接探测通过" : "等待连接探测"}`;
    }
  } else {
    detail.textContent = "";
  }
  detail.hidden = !detail.textContent;
  detail.title = detail.textContent;
  const connections = $("#core-traffic");
  connections.hidden = false;
  connections.textContent = !status.running ? "代理已停止" : !isClash ? "连接数 --"
    : clashTraffic ? `${clashTraffic.connections} 个连接` : "正在读取连接";
  connections.title = isClash ? connections.textContent : "此内核未提供实时连接数";
  for (const [id, rate] of [["#speed-up", traffic?.up], ["#speed-down", traffic?.down]]) {
    $(id).textContent = rate == null ? "--" : `${bytes(rate)}/s`;
    $(id).title = rate == null ? "暂无实时速率" : $(id).textContent;
  }
  $("#current-latency").dataset.speed = latency.speed;
  $("#current-latency").textContent = latency.value;
  $("#current-latency").title = latency.title;
}

function renderNodes() {
  if (nodeFeedEngine !== config.engine) {
    nodeFeedEngine = config.engine;
    nodeFeed = null;
  }
  if (clashKey !== nodeScope()) {
    cancelCoreRequests();
    groupsExpanded = false;
    if (clashKey.startsWith("mihomo:") || clashKey.startsWith("singbox:")) latencies.delete(clashKey);
    clashKey = nodeScope();
    clashProxies = {};
    clearTraffic();
    clashProxyRevision = -1;
    selectedGroup = "";
  }
  const groups = clashEngine() ? groupEntries() : [];
  if (!groups.some(([name]) => name === selectedGroup)) {
    selectedGroup = config.engine === "mihomo" && config.mode === "global" && clashProxies.GLOBAL?.all?.length
      ? "GLOBAL" : groups.find(([name]) => name === "节点选择")?.[0] || groups[0]?.[0] || "";
  }
  const selected = currentNodeId();
  const allRows = nodeRows();
  renderNodeFeeds(allRows);
  const rows = scopedNodes(allRows);
  const unavailableFeed = nodeFeed && !rows.length && config.feeds.find(({ id }) => id === nodeFeed);
  const search = $("#node-search").value.trim().toLocaleLowerCase();
  const scope = nodeScope();
  const filtered = matchingNodes(rows);
  const counts = { available: 0, timeout: 0 };
  for (const node of rows) {
    const state = nodeTestState(scope, node.id);
    if (state !== "idle") counts[state]++;
  }
  for (const control of all("#node-filter button")) {
    const state = control.dataset.filter;
    const label = { all: "全部", available: "可用", timeout: "超时" }[state];
    control.textContent = state !== "all" && (counts.available || counts.timeout) ? `${label} ${counts[state]}` : label;
  }
  const score = (id) => {
    const p = latencyFor(scope, id);
    return p?.error ? Infinity : p?.latency_ms ?? Number.MAX_SAFE_INTEGER;
  };
  if (byDelay) filtered.sort((a, b) => score(a.id) - score(b.id));
  const canSelect = !isSwitching() && (!clashEngine() || status.running && isSelector(clashProxies[selectedGroup]));
  const canTest = !isSwitching() && (!clashEngine() || status.running);

  renderConnection(selected, allRows.find((node) => node.id === selected), scope);
  $("#nav-nodes").textContent = allRows.length;
  renderNodeGroups(groups, unavailableFeed);
  const runningTests = rows.filter((node) => testing.has(testKey(scope, node.id))).length;
  $("#node-summary").textContent = [
    `${filtered.length} 个节点`,
    runningTests ? `正在测速 ${runningTests} 个` : "",
    clashEngine() && !status.running ? "启动代理后可切换节点和测速" : "",
    clashEngine() && status.running && selectedGroup && !canSelect ? "此策略组自动选择节点" : "",
  ].filter(Boolean).join(" · ");
  const batch = batches.get(nodeBatchKey(scope));
  const progress = $("#test-progress");
  progress.hidden = !batch;
  if (batch) {
    const bar = progress.querySelector("progress");
    bar.max = batch.total;
    bar.value = batch.done;
    $("#test-progress-label").textContent = `测速中 ${batch.done} / ${batch.total}`;
  }
  $("#test-all").disabled = !canTest || !filtered.length || runningTests > 0 || Boolean(batch);
  $("#sort-nodes").setAttribute("aria-pressed", String(byDelay));
  const nextMarkup = filtered.map((node) => {
    const id = escape(node.id);
    const name = escape(node.name);
    const current = node.id === selected;
    const result = latencyFor(scope, node.id);
    const busy = testing.has(testKey(scope, node.id));
    const { speed, value, title } = latencyDisplay(result, busy);
    return `<article class="node-card${current ? " selected" : ""}">
      <button type="button" class="node-choice" data-action="node-select" data-id="${id}" aria-pressed="${current}" ${canSelect ? "" : "disabled"}>
        <strong class="node-name" title="${name}">${name}</strong>
        <span class="node-badges">${node.protocol ? badge(protocolName(node.protocol)) : ""}${node.line_type ? badge(node.line_type) : ""}
          ${current ? badge("✓ 当前", "active") : ""}</span>
      </button>
      <div class="node-card-footer">
        <span class="latency" data-speed="${speed}" title="${escape(title)}">${value}</span>
        <div class="node-card-actions">
          <button type="button" class="quiet" data-action="node-test" data-id="${id}" aria-label="测速 ${name}" ${canTest && !busy ? "" : "disabled"}>测速</button>
          ${config.engine === "https" ? `<button type="button" class="quiet" data-action="edit" data-id="${id}" aria-label="编辑 ${name}">编辑</button>` : ""}
        </div>
      </div>
    </article>`;
  }).join("") || `<p class="empty">${unavailableFeed ? `「${escape(unavailableFeed.name)}」暂无 ${engines[config.engine]} 节点。` : nodeFilter !== "all" ? "当前节点列表没有符合此状态的节点，可切回「全部」。" :
    search ? "没有匹配的节点。" : config.engine === "xray"
    ? "导入 Xray 分享链接或同步含兼容节点的 FLYX 订阅。" : "添加节点或导入订阅配置。"}</p>`;
  if (nextMarkup !== nodeMarkup) {
    replaceMarkup($("#profile-list"), nextMarkup);
    nodeMarkup = nextMarkup;
  }
}

function nodeBatchKey(scope) {
  return testKey(scope, nodeFeed ?? activeNodeFeedId() ?? "");
}

async function testNodes(nodes, bulk = false) {
  const scope = nodeScope();
  const clash = clashEngine();
  if (exiting || isSwitching() || !nodes.length || (clash && !status.running)) return;
  const { signal } = nodeTestController;
  const action = clash ? "mihomo-delay" : config.engine === "xray" ? "xray-test" : "test";
  const queue = nodes.filter((node) => !testing.has(testKey(scope, node.id)));
  if (!queue.length) return;
  const batchKey = nodeBatchKey(scope);
  const batch = bulk && queue.length > 1 ? { total: queue.length, done: 0 } : null;
  if (batch) batches.set(batchKey, batch);
  if (!latencies.has(scope)) latencies.set(scope, new Map());
  const results = latencies.get(scope);
  queue.forEach((node) => testing.add(testKey(scope, node.id)));
  renderNodes();
  let index = 0;
  await Promise.all(Array.from({ length: Math.min(4, queue.length) }, async () => {
    while (!signal.aborted && index < queue.length) {
      const { id } = queue[index++];
      try {
        if (scope !== nodeScope() || (clash && !status.running)) continue;
        const result = await api(action, clash ? { name: id } : { id }, signal);
        if (signal.aborted) return;
        results.set(id, !clash ? result : Number.isFinite(result.delay) ? { latency_ms: result.delay } : { error: "测速未返回延迟" });
      } catch (err) {
        if (!signal.aborted) results.set(id, { error: err.message, at: new Date().toISOString() });
      } finally {
        if (!signal.aborted) {
          testing.delete(testKey(scope, id));
          if (batch && ++batch.done === batch.total) batches.delete(batchKey);
          renderNodes();
        }
      }
    }
  }));
}

function nodeTestState(scope, id) {
  const result = latencyFor(scope, id);
  return !result ? "idle" : result.error ? "timeout" : "available";
}
function matchingNodes(rows) {
  const query = $("#node-search").value.trim().toLocaleLowerCase();
  const scope = nodeScope();
  return rows.filter((node) =>
    (nodeFilter === "all" || nodeTestState(scope, node.id) === nodeFilter) &&
    `${node.name} ${protocolName(node.protocol)} ${node.line_type || ""}`.toLocaleLowerCase().includes(query));
}

function bindFilters(selector, update) {
  const filters = $(selector);
  filters.addEventListener("click", (event) => {
    const selected = event.target.closest("button[data-filter]");
    if (!selected) return;
    for (const control of filters.querySelectorAll("button")) {
      control.setAttribute("aria-pressed", String(control === selected));
    }
    update(selected.dataset.filter);
  });
}
bindFilters("#node-filter", (filter) => { nodeFilter = filter; if (config) renderNodes(); });
$("#node-search").oninput = () => { if (config) renderNodes(); };
$("#sort-nodes").onclick = () => { byDelay = !byDelay; if (config) renderNodes(); };
$("#test-all").onclick = () => { if (config) testNodes(matchingNodes(scopedNodes()), true); };
$("#test-current").onclick = () => testNodes(nodeRows().filter((node) => node.id === currentNodeId()));

function cancelCoreRequests() {
  clashRequest?.controller.abort();
  clashRequest = null;
  nodeTestController.abort();
  nodeTestController = new AbortController();
  testing.clear();
  batches.clear();
}

async function pollClash() {
  if (exiting || !clashEngine() || isSwitching()) return;
  const scope = nodeScope();
  const revision = status.revision;
  const running = status.running;
  const view = tab;
  const showNodes = view === "overview" || view === "profiles";
  const loadProxies = showNodes || clashProxyRevision !== revision;
  const key = JSON.stringify([scope, revision, running, view]);
  if (clashRequest?.key === key) return;
  clashRequest?.controller.abort();
  clashRequest = null;
  if (!loadProxies) return;
  const controller = new AbortController();
  const request = { key, controller };
  clashRequest = request;
  const { signal } = controller;
  const current = () => !signal.aborted && scope === nodeScope() &&
    revision === status.revision && running === status.running && view === tab;
  try {
    const proxiesRequest = api("mihomo/proxies", undefined, signal);
    const [proxies, overview] = await Promise.all([
      proxiesRequest,
      view === "overview" && running ? api("mihomo/overview", undefined, signal) : null,
    ]);
    if (!current()) return;
    clashProxies = proxies || {};
    clashProxyRevision = revision;
    if (overview) {
      clashTraffic = overview;
      recordTraffic(overview.traffic);
    }
    renderNodes();
  } catch (err) {
    if (!current()) return;
    if (view === "overview") $("#core-traffic").textContent = err.message;
    else $("#node-summary").textContent = err.message;
  } finally {
    controller.abort();
    if (clashRequest === request) clashRequest = null;
  }
}

async function pollFeedRules() {
  if (exiting || !config || tab !== "rules") return;
  const key = JSON.stringify([config.engine, status.running, status.revision, activeNodeFeedId()]);
  if (feedRulesKey === key && feedRulesData) {
    renderFeedRules();
    return;
  }
  if (feedRulesRequest?.key === key) return;
  feedRulesRequest?.controller.abort();
  const controller = new AbortController();
  const request = { key, controller };
  feedRulesRequest = request;
  try {
    const data = await api("rules/feed", undefined, controller.signal);
    if (controller.signal.aborted || feedRulesRequest !== request) return;
    feedRulesData = data;
    feedRulesKey = key;
    renderRuleFallback();
    renderFeedRules();
  } catch (err) {
    if (controller.signal.aborted || feedRulesRequest !== request) return;
    $("#feed-rule-count").textContent = err.message;
  } finally {
    if (feedRulesRequest === request) feedRulesRequest = null;
  }
}

function renderFeedRules() {
  if (!config) return;
  const data = feedRulesData;
  const sourceEl = $("#feed-rule-source");
  const unsupportedEl = $("#feed-rule-unsupported");
  if (!data || data.source === "none") {
    sourceEl.textContent = "未关联订阅规则";
    unsupportedEl.hidden = true;
    $("#feed-rule-count").textContent = "0 条规则";
    $("#feed-rule-list").innerHTML = '<tr><td colspan="3" class="empty">拉取或导入订阅后，订阅中的分流规则将自动显示在此处。</td></tr>';
    return;
  }
  const sourceText = data.source === "runtime"
    ? `${data.feed_name ? `${data.feed_name} · ` : ""}${engines[config.engine]} 实时生效`
    : `${data.feed_name || "订阅"} · ${clashEngine() ? "订阅预览（启动后生效）" : "自动同步生效"}`;
  sourceEl.textContent = sourceText;
  unsupportedEl.hidden = !data.unsupported;
  if (data.unsupported) {
    unsupportedEl.textContent = `其中 ${data.unsupported} 条高级规则仅 Mihomo / sing-box 生效`;
  }
  const query = $("#feed-rule-search").value.trim();
  const filter = query.toLowerCase();
  const matcher = query ? searchMatcher(query) : null;
  const format = (value) => matcher ? highlightMatch(value || "—", matcher) : escape(value || "—");
  const rules = data.rules || [];
  const matches = rules.filter(({ type, payload, target, action }) =>
    (ruleFilter === "all" || action === ruleFilter) &&
    `${type} ${payload} ${target}`.toLowerCase().includes(filter));
  const ruleLimit = 300;
  $("#feed-rule-count").textContent = `${matches.length} / ${rules.length} 条规则${matches.length > ruleLimit ? ` · 显示前 ${ruleLimit} 条` : ""}`;
  const colors = { direct: "good-chip", reject: "danger-chip", proxy: "active" };
  $("#feed-rule-list").innerHTML = matches.slice(0, ruleLimit).map(({ type, payload, target, action, supported }) => `
    <tr class="${supported === false ? "rule-unsupported" : ""}">
      <td><span class="badge">${format(type)}</span>${supported === false ? '<span class="badge warning-chip rule-unsupported-tag">仅 Mihomo / sing-box</span>' : ""}</td>
      <td><code>${format(payload)}</code></td>
      <td><span class="badge ${colors[action] || "active"}">${format(target)}</span></td>
    </tr>`).join("") || '<tr><td colspan="3" class="empty">暂无匹配的订阅规则。</td></tr>';
}

bindFilters("#rule-filter", (filter) => { ruleFilter = filter; renderFeedRules(); });
$("#feed-rule-search").oninput = renderFeedRules;
const sitePresets = [
  ["google", "Google", "www.google.com"],
  ["chatgpt", "ChatGPT", "chatgpt.com"],
  ["openai", "OpenAI API", "api.openai.com"],
  ["gemini", "Gemini", "gemini.google.com"],
  ["claude", "Claude", "claude.ai"],
  ["github", "GitHub", "github.com"],
  ["youtube", "YouTube", "www.youtube.com"],
].map(([id, name, host]) => ({ id, name, host }));
const siteRouteActions = new Set([
  "engine", "fallback", "run", "mode", "select", "xray-select", "mihomo-select", "mihomo-feed", "singbox-feed",
  "subscribe", "sync", "import-flyx", "import-mihomo", "import-singbox", "import-xray", "delete-feed",
  "save-profile", "delete-profile", "rules", "recommend", "import-feed-rules", "quit",
  "custom-rules", "rule-fallback", "custom-rules-import",
]);
const siteResults = new Map();
let siteScope;
let siteVisible = false;
let siteMutating = false;
let siteRequest;
let siteRegion = "";
let siteError = "";
let siteGridMarkup;
let liveRequest;
let liveData;
let liveError = "";
let livePaused = false;
let liveRowsMarkup;

function isSiteSwitching() {
  return siteMutating || (!!status && (isSwitching() || status.site_changing));
}

function canProbeSites() {
  return !!status?.running && !isSiteSwitching() && !exiting;
}

function syncSitePage() {
  const visible = tab === "site-probes" && !document.hidden && !exiting;
  const switching = !!isSiteSwitching();
  const scope = JSON.stringify([config?.engine, config?.mode, config?.active, xrayActive,
    config?.mihomo_feed, config?.singbox_feed, status?.site_revision, status?.running, switching]);
  const changed = scope !== siteScope;
  if (changed || !visible) {
    siteRequest?.controller.abort();
    liveRequest?.abort();
    siteRequest = liveRequest = undefined;
  }
  if (changed) {
    siteScope = scope;
    siteResults.clear();
    siteRegion = siteError = liveError = "";
    liveData = undefined;
  }
  const opened = visible && !siteVisible;
  siteVisible = visible;
  if (!visible) return;
  renderSiteProbes();
  if (changed || opened) {
    renderSiteConnections();
    void pollSiteConnections();
  }
}

function renderSiteProbes() {
  const canProbe = canProbeSites();
  const buttonsDisabled = !canProbe || !!siteRequest;
  $("#probe-context").innerHTML = config
    ? badge(engines[config.engine], "active") + badge(modes[config.mode])
      + (siteRegion ? badge("出口地区 · " + siteRegion) : "")
    : "";
  const hint = $("#probe-hint");
  hint.hidden = canProbe;
  const message = isSiteSwitching()
    ? "代理配置切换中，请稍候。" : "请先启动代理后再进行连通检测。";
  if (hint.textContent !== message) hint.textContent = message;
  const allButton = $("#probe-all");
  allButton.disabled = buttonsDisabled;
  allButton.querySelector("span").textContent = siteRequest?.all ? "检测中…" : "一键检测全部";
  const customButton = $("#probe-submit");
  customButton.disabled = buttonsDisabled;
  customButton.textContent = siteRequest?.ids.has("custom") ? "检测中…" : "检测站点";
  $("#probe-grid").setAttribute("aria-busy", String(!!siteRequest));
  $("#probe-error").hidden = !siteError;
  $("#probe-error").textContent = siteError;

  const custom = siteResults.get("custom");
  const targets = custom ? [custom, ...sitePresets] : sitePresets;
  const markup = targets.map((target) => {
    const isCustom = target.id === "custom";
    const result = siteResults.get(target.id);
    const busy = siteRequest?.ids.has(target.id);
    const state = busy ? "idle" : ["ok", "restricted", "error"].includes(result?.state) ? result.state : "idle";
    const detail = busy ? "检测中…" : result?.reason || "未检测";
    const latency = latencyDisplay(result && { ...result, error: result.state === "error" && !result.status_code ? result.reason : "" }, busy);
    const latencyValue = latency.speed === "timeout" && result.reason !== "超时" ? "--" : latency.value;
    const routeText = siteRouteText(result);
    const routeMode = siteRouteMode(result);
    const routeDetail = result?.attribution === "inferred" ? "规则推断" : result?.attribution === "local" ? "本地规则" : "";
    return `<article class="surface probe-card" data-custom="${isCustom}">
      <header><div><h2>${isCustom ? "自定义站点" : escape(target.name)}</h2><p class="small">${escape(result?.host || target.host)}</p></div>
        <span class="badge probe-state" data-state="${state}">${escape(detail)}</span></header>
      <div class="probe-route">
        <div><span class="small">出口节点</span><strong class="route-exit" data-route="${routeMode}">${escape(result?.exit_node || "—")}</strong></div>
        ${routeText || routeDetail ? `<p class="small">${escape([routeDetail, routeText].filter(Boolean).join(" · "))}</p>` : ""}
        ${result?.source ? `<p class="small">${escape(result.source)}</p>` : ""}
      </div>
      <footer><div class="label-line"><span class="badge latency" data-speed="${latency.speed}" title="${escape(latency.title)}">${escape(latencyValue)}</span>
        ${result?.status_code ? badge("HTTP " + result.status_code) : ""}</div>
        <div class="actions">
          ${isCustom ? '<button type="button" class="quiet" data-action="probe-remove">移除</button>' : ""}
          <button type="button" class="quiet" data-action="probe-one" data-id="${target.id}"
            aria-label="${escape((result ? "重测 " : "检测 ") + target.name)}" ${buttonsDisabled ? "disabled" : ""}>${result ? "重测" : "检测"}</button>
        </div>
      </footer>
    </article>`;
  }).join("");
  if (markup !== siteGridMarkup) {
    siteGridMarkup = markup;
    replaceMarkup($("#probe-grid"), markup);
  }
}

function siteRouteMode(row) {
  return ["proxy", "direct", "reject"].includes(row?.route_mode) ? row.route_mode : "";
}

function siteRouteText(row) {
  const chain = row?.chain?.length > 1 ? row.chain.join(" → ") : "";
  return [chain, row?.rule].filter(Boolean).join(" · ");
}

async function runSiteProbe(data, ids, allSites = false) {
  if (!siteVisible || !canProbeSites() || siteRequest) return;
  const controller = new AbortController();
  const request = { controller, ids: new Set(ids), all: allSites };
  siteRequest = request;
  siteError = "";
  renderSiteProbes();
  try {
    const result = await api("site-probe", data, controller.signal);
    if (siteRequest !== request || !canProbeSites() || result.engine !== config.engine || result.mode !== config.mode) return;
    for (const row of result.results) siteResults.set(row.id, row);
    if (allSites) siteRegion = result.region || "";
    if (data.custom_url && siteResults.has("custom")) $("#probe-url").value = "";
    void pollSiteConnections();
  } catch (err) {
    if (siteRequest === request) siteError = err.message || "站点检测失败";
  } finally {
    if (siteRequest === request) {
      siteRequest = undefined;
      renderSiteProbes();
    }
  }
}

function renderSiteConnections() {
  const canProbe = canProbeSites();
  const recent = config?.engine === "https";
  const live = canProbe && clashEngine();
  const data = liveData;
  const rows = live ? data?.connections || [] : recent ? data?.recent || [] : [];
  const summary = $("#live-summary");
  if (live) {
    summary.textContent = livePaused ? "自动刷新已暂停" : "每 2 秒刷新 · 最多 100 条活跃连接";
  } else if (canProbe) {
    const context = [modes[config.mode], data?.active_node && ("当前出口 · " + data.active_node), data?.source];
    summary.textContent = context.filter(Boolean).join(" · ");
  } else {
    summary.textContent = isSiteSwitching() ? "代理配置切换中" : "代理未启动";
  }
  $("#live-pause").disabled = !live && !recent;
  $("#live-pause").setAttribute("aria-pressed", String(livePaused));
  $("#live-pause").textContent = livePaused ? "继续刷新" : "暂停刷新";
  $("#live-refresh").disabled = !config || !!liveRequest || isSiteSwitching();
  const note = $("#live-note");
  note.textContent = liveError || (recent ? "显示内置 HTTPS 最近记录的代理和直连域名。" :
    !live && canProbe ? "Xray 使用单节点作为代理出口，规则命中的直连请求仍走本地网络。" : "");
  note.hidden = !note.textContent;
  const showTable = live || recent;
  $("#live-table").hidden = !showTable;
  $("#live-search").disabled = !showTable;
  const query = $("#live-search").value.trim().toLowerCase();
  const matches = rows.filter((row) => [row.host, row.rule, row.exit_node, ...(row.chain || [])]
    .some((part) => part?.toLowerCase().includes(query)));
  const markup = matches.map((row) => `<tr>
    <td><strong>${escape(row.host || "—")}</strong>
      ${row.destination_port || row.network ? `<p class="small">${escape([row.network, row.destination_port].filter(Boolean).join(" · "))}</p>` : ""}</td>
    <td>${escape(row.rule || "—")}</td>
    <td><strong class="route-exit" data-route="${siteRouteMode(row)}">${escape(row.exit_node || "—")}</strong></td>
    <td>${escape(row.chain?.join(" → ") || "—")}</td>
  </tr>`).join("") || `<tr><td colspan="4" class="empty">${query ? "暂无匹配的连接。" : liveRequest && !data ? "正在读取连接…" : "暂无连接记录。"}</td></tr>`;
  if (markup !== liveRowsMarkup) {
    liveRowsMarkup = markup;
    $("#live-rows").innerHTML = markup;
  }
}

async function pollSiteConnections(force = false) {
  if (!siteVisible || !config || liveRequest || isSiteSwitching() || (!force && livePaused)) return;
  if (!force && liveData && config.engine === "xray") return;
  const controller = new AbortController();
  liveRequest = controller;
  renderSiteConnections();
  try {
    const result = await api("connections", undefined, controller.signal);
    if (liveRequest !== controller || result.engine !== config.engine || result.mode !== config.mode) return;
    liveData = result;
    liveError = "";
  } catch (err) {
    if (liveRequest === controller) liveError = err.message || "读取连接失败";
  } finally {
    if (liveRequest === controller) {
      liveRequest = undefined;
      renderSiteConnections();
    }
  }
}

$("#probe-all").onclick = () => runSiteProbe({}, sitePresets.map(({ id }) => id), true);
$("#probe-custom").onsubmit = (event) => {
  event.preventDefault();
  const value = $("#probe-url").value.trim();
  if (value) void runSiteProbe({ custom_url: value }, ["custom"]);
};
$("#probe-grid").onclick = (event) => {
  const control = event.target.closest("button[data-action]");
  if (!control) return;
  // This grid owns its actions; the app's generic click handler handles node and feed operations.
  event.stopPropagation();
  if (control.dataset.action === "probe-remove") {
    if (siteRequest?.ids.has("custom")) {
      siteRequest.controller.abort();
      siteRequest = undefined;
    }
    siteResults.delete("custom");
    renderSiteProbes();
    $("#probe-url").focus();
  } else if (control.dataset.id === "custom") {
    const custom = siteResults.get("custom");
    if (custom) void runSiteProbe({ custom_url: custom.url }, ["custom"]);
  } else {
    const id = control.dataset.id;
    void runSiteProbe({ targets: [id] }, [id]);
  }
};
$("#live-search").oninput = renderSiteConnections;
$("#live-refresh").onclick = () => pollSiteConnections(true);
$("#live-pause").onclick = () => {
  livePaused = !livePaused;
  if (livePaused) {
    liveRequest?.abort();
    liveRequest = undefined;
  }
  renderSiteConnections();
  if (!livePaused) void pollSiteConnections();
};
document.addEventListener("visibilitychange", syncSitePage);

activate("overview");
refresh().catch((err) => {
  $("#fault-box").hidden = false;
  $("#fault").textContent = err.message;
});
let polling = false;
const refreshTimer = setInterval(async () => {
  if (!config || pending || polling || document.hidden) return;
  polling = true;
  const version = actionVersion;
  try {
    const next = await api("status");
    if (version !== actionVersion || exiting) return;
    if (next.revision !== status.revision) await refresh();
    else {
      status = next;
      renderStatus();
      void pollClash();
    }
    if (tab === "logs") await pollLogs();
    if (tab === "site-probes") void pollSiteConnections();
  } catch {
    if (version !== actionVersion || exiting) return;
    $("#fault-box").hidden = false;
    $("#fault").textContent = "本地控制服务已断开。请重新打开 FlyxMesh。";
  } finally {
    polling = false;
  }
}, 2000);
