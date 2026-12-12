"use strict";

import { countryFlag, delayFailureState, flaggedName, unflaggedName } from "./popover.js";

const $ = (selector) => document.querySelector(selector);
const all = (selector) => [...document.querySelectorAll(selector)];
const root = document.documentElement;
const desktop = window.chrome?.webview;
root.toggleAttribute("data-desktop", Boolean(desktop));
function revealPage() {
  root.dataset.themeReady = "1";
  document.body.classList.remove("is-booting");
}
const bootTimeout = setTimeout(revealPage, 800);
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
function setTheme(theme) {
  const color = theme === "dark" || theme === "light" ? theme : (systemTheme.matches ? "dark" : "light");
  if (root.dataset.theme === color) return;
  root.dataset.theme = color;
  $("#theme").setAttribute("aria-pressed", String(color === "dark"));
  $("#theme span").textContent = color === "dark" ? "浅色主题" : "深色主题";
  desktop?.postMessage(color);
}
// Apply the system theme now, then reveal the configured theme on the first state response.
setTheme();

const token = location.hash.slice(1) || sessionStorage.getItem("pxlocal-token");
if (location.hash) {
  sessionStorage.setItem("pxlocal-token", token);
  history.replaceState(null, "", "/");
}
$("#theme").onclick = (e) => perform(async () => {
  const theme = root.dataset.theme === "dark" ? "light" : "dark";
  await command("theme", { theme }, "");
}, e.currentTarget);
systemTheme.addEventListener("change", () => { if (!config?.theme) setTheme(); });

document.addEventListener("contextmenu", (e) => {
  if (!e.target.closest("input, textarea, code, .logs")) e.preventDefault();
});

let config, status, isWindows, isMacOS, systemProxySupported, appVersion = "", appVariant = "";
let filteredNodes = {};
let lanIPs = [];
let tab = "overview";
let portsDirty = false;
let bypassDirty = false;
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
const statuses = { running: "本地代理运行中", stopped: "本地代理已停止", error: "代理异常", switching: "切换中…" };
const proxyToggles = all("[data-proxy-toggle]");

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

function notify(text, failure = false, duration = failure ? 8000 : 3000) {
  clearTimeout(noticeTimer);
  all("#notice, .dialog-notice").forEach((notice) => { notice.hidden = true; });
  const el = $("dialog[open] .dialog-notice") || $("#notice");
  (el.id === "notice" ? $("#notice-text") : el).textContent = text;
  el.dataset.error = String(failure);
  el.hidden = false;
  noticeTimer = setTimeout(() => { el.hidden = true; }, duration);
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
        const replacement = element.isConnected ? element : all("button, input, select").find((control) =>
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
  filteredNodes = data.filtered_nodes || {};
  xrayNodes = data.xray_nodes || [];
  xrayNodeIDs = new Set(xrayNodes.map(({ id }) => id));
  xrayActive = data.xray_active;
  xrayProxies = Object.assign(Object.create(null), data.xray_proxies);
  xrayMainGroup = data.xray_main_group || "";
  xrayGeoAssets = data.xray_geo_assets || {};
  clashPreview = Object.assign(Object.create(null), data.clash_proxies);
  status = data.status;
  lanIPs = data.lan_ips || [];
  isWindows = data.windows;
  isMacOS = data.platform === "darwin";
  appVersion = data.app_version || "";
  appVariant = data.app_variant || "";
  systemProxySupported = data.system_proxy_supported ?? isWindows;
  const versionLabel = $("#app-version-label");
  if (versionLabel) {
    const variantText = appVariant === "https-only" ? "轻量 HTTPS 版" : "全内核版";
    versionLabel.textContent = appVersion ? `当前版本 ${appVersion} · ${variantText}` : variantText;
  }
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
  if (tab === "settings" && token) void loadCoreVersions();
  if (tab === "rules" && config) {
    renderCustomRules();
    renderFeedRules();
    void pollFeedRules();
  }
  if (config) pollClash();
  syncSitePage();
}

const tabs = ["overview", "profiles", "site-probes", "subscriptions", "rules", "logs", "settings"];
window.__flyxActivateTab = (name) => { if (tabs.includes(name)) activate(name); };
window.__flyxApplyTheme = setTheme;

function sameControl(from, to) {
  const keys = ["action", "id", "group", "member", "feedAuto", "setting", "ruleToggle", "ruleAction", "ruleTarget", "ruleMove", "ruleDelete", "feedRuleToggle", "feedRuleOverride",
    "ruleHost", "closeConnection", "matrixNode"];
  return (from.id && from.id === to.id) || keys.some((key) => from.dataset[key] !== undefined)
    && keys.every((key) => from.dataset[key] === to.dataset[key]);
}

function replaceMarkup(container, markup) {
  const focused = document.activeElement;
  container.innerHTML = markup;
  if (focused && !focused.isConnected) {
    [...container.querySelectorAll("button, input, select")].find((control) => sameControl(focused, control))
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
  if (altKey && !ctrlKey && !metaKey && !shiftKey && /^Digit[1-7]$/.test(event.code)) {
    event.preventDefault();
    const control = all("nav [role=tab]")[Number(event.code.at(-1)) - 1];
    activate(control.dataset.tab);
    control.focus();
    return;
  }
  if (!config || altKey || shiftKey) return;
  const key = event.key.toLowerCase();
  const editable = event.target.closest?.("input, textarea, select, [contenteditable]");
  if (((ctrlKey || metaKey) && key === "k") || (!ctrlKey && !metaKey && key === "/" && !editable)) {
    const search = $(`#${tab} input[type=search]:not(:disabled, [hidden] input)`);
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
  if (switching || (clashEngine() && !status.running && testing.size)) cancelCoreRequests();
  const state = switching ? "switching" : status.state;
  for (const label of all("[data-feed-application]")) {
    const text = feedApplicationStatus(label.dataset.feedApplication);
    if (label.textContent !== text) label.textContent = text;
  }
  for (const el of [$("#status"), $("#overview-state")]) {
    el.dataset.state = state;
    const statusText = el.querySelector("span");
    if (statusText.textContent !== statuses[state]) statusText.textContent = statuses[state];
  }
  const meta = $("#sidebar-meta");
  if (meta) {
    const modeShort = { rule: "规则", global: "全局", direct: "直连" }[config.mode] || config.mode;
    const summary = [engines[config.engine], modeShort, status.tun_active ? "TUN" : ""].filter(Boolean).join(" · ");
    if (meta.textContent !== summary) meta.textContent = summary;
  }
  $("#fault-box").hidden = !status.fault;
  $("#fallback").hidden = switching || config.engine === "https" || status.running || status.port_conflict;
  $("#retry-proxy").hidden = switching || status.running || !status.port_conflict;
  $("#reset-ports").disabled = switching || status.running;
  const proxyHint = $("#proxy-hint");
  proxyHint.hidden = !systemProxySupported || switching;
  const proxyNote = status.tun_active ? "TUN 已接管流量"
    : status.system_proxy_active ? "系统代理已接入 FlyxMesh"
      : status.running ? "系统代理未接入 FlyxMesh。可通过下方的 HTTP 或 SOCKS5 地址手动接入。"
        : config.settings.system_proxy ? "启动本地代理后，系统代理设置生效。"
          : "系统代理未接入 FlyxMesh。";
  if (proxyHint.textContent !== proxyNote) proxyHint.textContent = proxyNote;
  const systemProxy = $("#overview-system-proxy");
  systemProxy.hidden = !systemProxySupported;
  systemProxy.dataset.active = String(!switching && status.system_proxy_active);
  systemProxy.textContent = `系统代理 · ${switching ? "切换中" : status.system_proxy_active ? "已接入" :
    config.settings.system_proxy && !status.running ? "启动后生效" : "未接入"}`;
  const tun = $("#overview-tun");
  tun.hidden = !systemProxySupported;
  tun.dataset.active = String(!switching && status.tun_active);
  tun.textContent = `TUN · ${switching ? "切换中" : status.tun_active ? "已接管" :
    config.settings.tun && clashEngine() && status.elevated && !status.running ? "启动后生效" : "未接管"}`;
  $("#allow-lan").checked = Boolean(config.allow_lan);
  $("#allow-lan").disabled = switching;
  $("#lan-sharing").hidden = !config.allow_lan;
  if (config.allow_lan) {
    const addresses = $("#lan-addresses");
    const markup = lanIPs.map((host) => addressRows(host, "局域网")).join("");
    if (addresses.innerHTML !== markup) replaceMarkup(addresses, markup);
    $("#lan-unavailable").hidden = lanIPs.length > 0;
  }
  $("#fault").textContent = status.fault || "";
  for (const control of proxyToggles) {
    control.disabled = switching;
    control.dataset.running = String(status.running);
    control.querySelector("span").textContent = status.running ? "停止代理" : "启动代理";
  }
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

const byteUnits = ["B", "KB", "MB", "GB", "TB", "PB", "EB"];
function bytes(value) {
  if (value == null) return "未知";
  const unit = Math.min(byteUnits.length - 1, Math.floor(Math.log2(Math.max(1, value)) / 10));
  return `${(value / (1024 ** unit)).toLocaleString(undefined, { maximumFractionDigits: 1 })} ${byteUnits[unit]}`;
}

function dateTime(value) {
  return !value || value.startsWith("0001-") ? "尚未同步" : new Date(value).toLocaleString();
}

function feedApplicationStatus(id) {
  if (id !== activeNodeFeedId()) return "订阅未启用";
  if (isSwitching() || status.site_changing) return "等待内核确认";
  if (status.state === "error") return "内核运行异常";
  if (!status.running) return "启动代理后应用";
  if (config.mode === "direct") return "当前为直连模式";
  const requiredFormat = { mihomo: "yaml", singbox: "singbox" }[config.engine];
  if (requiredFormat && !config.feeds.find((feed) => feed.id === id)?.[requiredFormat]) return "当前内核没有此订阅配置";
  return "已应用到运行中的内核";
}

function feedMetrics(feed, showSyncResult = false) {
  const sub = feed.subscription || {};
  const used = (sub.upload_bytes || 0) + (sub.download_bytes || 0);
  const quota = sub.total_bytes === 0 ? "不限流量" : sub.total_bytes > 0 ? `总配额 ${bytes(sub.total_bytes)}` : "未提供流量配额";
  const percent = sub.total_bytes > 0 ? 100 * used / sub.total_bytes : null;
  const usage = sub.upload_bytes != null || sub.download_bytes != null
    ? `已用 ${bytes(used)}${percent == null ? "" : ` · ${percent.toLocaleString(undefined, { maximumFractionDigits: 1 })}%`}` : "";
  const tier = percent >= 95 ? "danger" : percent >= 80 ? "warn" : "normal";
  const progress = percent == null ? "" : `<progress aria-label="流量使用量" data-usage="${tier}" value="${Math.min(used, sub.total_bytes)}" max="${sub.total_bytes}"></progress>`;
  const changes = showSyncResult && feed.sync_node_changes;
  const added = changes?.added ?? [];
  const removed = changes?.removed ?? [];
  const nodeList = (title, names) => names.length
    ? `<small>${title}</small><ul>${names.map((name) => `<li>${flagMarkup(name)}</li>`).join("")}</ul>` : "";
  return `<div class="feed-metrics">
    <div class="quota-usage"><span>${escape(usage || quota)}</span>${usage ? `<small>${escape(quota)}</small>` : ""}</div>
    ${progress}
    ${usage ? `<div class="quota-detail"><small>上传 ${bytes(sub.upload_bytes)}</small><small>下载 ${bytes(sub.download_bytes)}</small></div>` : ""}
    <small>上次同步 · ${escape(dateTime(feed.synced_at))}${feed.url ? ` · 每 ${escape(sub.update_interval_hours || 12)} 小时` : ""}</small>
    ${showSyncResult && feed.sync_summary ? `<small>上次保存 · ${escape(feed.sync_summary)}</small>
      <small>运行状态 · <span data-feed-application="${escape(feed.id)}">${feedApplicationStatus(feed.id)}</span></small>` : ""}
    ${added.length || removed.length ? `<details class="feed-node-changes"><summary>查看节点变化（+${added.length} / -${removed.length}）</summary>
      ${nodeList("新增", added)}${nodeList("移除", removed)}</details>` : ""}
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

function renderInterruptSwitches() {
  for (const control of all("[data-interrupt-switch]")) {
    control.checked = !!config?.interrupt_on_switch;
  }
}

for (const control of all("[data-interrupt-switch]")) {
  control.onchange = () => {
    const enabled = control.checked;
    renderInterruptSwitches();
    void perform(() => command("interrupt-on-switch", { enabled }), control);
  };
}

function filteredNodeLabel(id) {
  return filteredNodes[id] > 0 ? `已过滤 ${filteredNodes[id]} 个节点` : "";
}

function addressRows(host, scope) {
  return [["HTTP", config.http_port], ["SOCKS5", config.socks_port]].map(([kind, port]) => {
    const address = escape(`${host}:${port}`);
    return `<div><span class="badge">${kind}</span><code>${address}</code><button type="button" class="quiet" data-action="copy-address" data-id="${address}" aria-label="复制${scope} ${kind} 地址"><span>复制</span></button></div>`;
  }).join("");
}

function render() {
  setTheme(config.theme);
  renderInterruptSwitches();
  const isClash = clashEngine();
  const activeFeed = config.feeds.find((feed) => feed.id === activeNodeFeedId());
  $("#https-protection").hidden = isClash;
  $("#rule-fallback-bar").hidden = isClash;
  $("#feed-dns-bar").hidden = !isClash || !activeFeed?.[config.engine === "mihomo" ? "yaml" : "singbox"];
  $("#feed-dns").checked = !!activeFeed?.use_subscription_dns;
  $("#overview-feed").innerHTML = activeFeed
    ? `<div class="feed-heading"><strong>${escape(activeFeed.name)}</strong><div class="label-line">${feedHealth(activeFeed)}</div></div>${feedMetrics(activeFeed)}`
    : config.feeds.length ? '<p class="empty">当前使用手动节点。</p>'
    : '<p class="empty">导入订阅后可查看流量和到期时间。</p>';
  $("#add-profile").hidden = config.engine !== "https";
  replaceMarkup($("#addresses"), addressRows("127.0.0.1", "本机"));
  if (!portsDirty) {
    $("#ports").elements.http_port.value = config.http_port;
    $("#ports").elements.socks_port.value = config.socks_port;
  }
  if (!bypassDirty) $("#proxy-bypass-value").value = (config.settings.proxy_bypass || "").replaceAll(";", "\n");
  $("#integration-title").textContent = isMacOS ? "macOS 系统集成" : "Windows 系统集成";
  $("#proxy-bypass-loopback").textContent = isMacOS ? "localhost;127.0.0.1;[::1]" : "localhost;127.*;[::1]";
  $("#global-hotkeys").hidden = !isWindows;
  if (!hotkeysDirty) {
    for (const input of hotkeyInputs) input.value = config.settings.hotkeys?.[input.name] || "";
  }
  const tunNote = [
    !isClash ? "仅 Mihomo / sing-box 支持，切换内核后可开启" : "",
    !status.elevated ? "需要管理员权限" : "",
    status.tun_active ? (isMacOS ? "已接管终端与桌面应用流量" : "已接管终端、WSL 与桌面应用流量") : "",
    isClash && status.elevated && config.settings.tun && !status.tun_active ? "启动代理后生效" : "",
  ].filter(Boolean).join(" · ");
  replaceMarkup($("#integration"), [
    ["system_proxy", "系统代理", "monitor"],
    ["tun", "TUN 透明代理", "monitor", tunNote],
    ["env_vars", "用户环境变量", "terminal", "HTTP_PROXY / HTTPS_PROXY"],
    ["auto_start", "开机自启", "startup"],
  ].filter(([key]) => !isMacOS || key === "system_proxy" || key === "tun").map(([key, title, glyph, note]) => {
    const tun = key === "tun";
    const available = tun ? isClash && status.elevated : key === "system_proxy" ? systemProxySupported : isWindows;
    return `
    <label class="setting">${icon(glyph)}<span>${title}${note ? `<small>${note}</small>` : ""}</span>
    <input type="checkbox" role="switch" data-setting="${key}" ${config.settings[key] ? "checked" : ""} ${available ? "" : "disabled"}>
    </label>${tun && isWindows && !status.elevated ? '<button type="button" class="quiet admin-restart" id="relaunch-admin">以管理员身份重启</button>' : ""}`;
  }).join("") + (isWindows
    ? '<p class="small">停止或退出时恢复系统代理和环境变量。</p>'
    : isMacOS ? '<p class="small">停止或退出时恢复各网络服务的系统代理。</p>'
      : '<p class="small">系统代理、用户环境变量与开机自启仅支持 Windows。</p>'));

  $("#nav-feeds").textContent = config.feeds.length;
  const feeds = config.feeds.map((f) => `
    <article class="surface feed">
      <header class="feed-heading"><h2>${escape(f.name)}</h2><div class="label-line">${feedHealth(f)}</div></header>
      <div class="label-line">
        ${f.kind === "flyx" ? badge("FLYX", "core-badge") : ""}
        ${f.yaml ? badge("Mihomo", "core-badge") : ""}
        ${f.singbox ? badge("sing-box", "core-badge") : ""}
        ${f.base64 ? badge("Xray", "core-badge") : ""}
        ${f.id === activeFeed?.id ? badge("使用中", "feed-state good-chip") : ""}
        ${filteredNodeLabel(f.id) ? badge(filteredNodeLabel(f.id)) : ""}
      </div>
      ${feedMetrics(f, true)}
      <footer class="feed-actions">
        ${autoToggle(f)}
        <div class="actions">
          ${f.id !== activeFeed?.id ? button("启用", "active-feed", f.id) : button("查看节点", "view-feed", f.id)}
          ${button("节点过滤", "edit-feed-filter", f.id, "quiet")}
          ${f.url ? button("立即同步", "sync", f.id) : ""}
          ${button("移除", "delete-feed", f.id, "quiet destructive")}
        </div>
      </footer>
    </article>`).join("");
  const manual = `<article class="surface feed"><div class="manual-feed">
    <h2>手动节点</h2>
    ${activeFeed ? button("启用", "active-feed") : badge("使用中", "feed-state good-chip")}
  </div></article>`;
  replaceMarkup($("#feeds"), feeds ? manual + feeds : '<p class="surface empty">还没有订阅。可拉取在线链接，或离线导入配置。</p>');
  renderRuleFallback();
  renderDelaySettings();
  renderStatus();
  renderCustomRules();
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
for (const control of proxyToggles) {
  control.onclick = () => perform(() => command("run", { running: !status.running }, ""), control);
}
$("#retry-proxy").onclick = (e) => perform(() => command("run", { running: true }, ""), e.currentTarget);
all("[data-mode]").forEach((el) => {
  el.onclick = () => perform(() => command("mode", { mode: el.dataset.mode }, "已切换分流模式"), el);
});
$("#ports").oninput = () => { portsDirty = true; };
function savePorts(data, control) {
  return perform(async () => {
    await api("ports", data);
    portsDirty = false;
    await refresh();
    notify("监听端口已保存");
  }, control);
}
$("#reset-ports").onclick = (e) => savePorts({ default_ports: true }, e.currentTarget);
$("#ports").onsubmit = (e) => {
  e.preventDefault();
  const data = Object.fromEntries(new FormData(e.target));
  void savePorts({ http_port: Number(data.http_port), socks_port: Number(data.socks_port) }, e.submitter);
};
$("#integration").onchange = (e) => {
  if (!e.target.dataset.setting) return;
  const key = e.target.dataset.setting;
  const settings = { ...config.settings, [key]: e.target.checked };
  e.target.checked = !e.target.checked;
  perform(async () => {
    const systemProxyWasOn = key === "tun" && settings.tun && config.settings.system_proxy;
    await command("settings", { settings }, "");
    notify(systemProxyWasOn && !config.settings.system_proxy ? "已开启 TUN，系统代理已自动关闭" : "已保存");
  }, e.target);
};
$("#integration").onclick = (e) => {
  const control = e.target.closest("#relaunch-admin");
  if (!control) return;
  perform(async () => {
    notify("请在系统弹窗确认管理员权限");
    await api("relaunch-admin", {});
    exiting = true;
    cancelCoreRequests();
    syncSitePage();
    clearInterval(refreshTimer);
    notify("正在以管理员身份重启 FlyxMesh");
  }, control);
};
$("#allow-lan").onchange = (e) => {
  const enabled = e.target.checked;
  e.target.checked = !enabled;
  perform(() => command("allow-lan", { enabled }, enabled ? "已开启局域网共享" : "已关闭局域网共享"), e.target);
};
$("#proxy-bypass-value").oninput = () => { bypassDirty = true; };

function saveProxyBypass(text, button) {
  return perform(async () => {
    await api("proxy-bypass", { text });
    bypassDirty = false;
    await refresh();
    notify(text ? "绕过名单已保存" : "已恢复默认绕过名单");
  }, button);
}

$("#proxy-bypass-form").onsubmit = (event) => {
  event.preventDefault();
  return saveProxyBypass($("#proxy-bypass-value").value, event.submitter);
};
$("#proxy-bypass-reset").onclick = (event) => saveProxyBypass("", event.currentTarget);

const hotkeyForm = $("#hotkey-form");
const hotkeyInputs = [...hotkeyForm.querySelectorAll("input")];
let hotkeysDirty = false;
function hotkeyMessage(message = "") {
  const el = $("#hotkey-error");
  el.textContent = message;
  el.hidden = !message;
}
function editHotkey(input, value) {
  input.value = value;
  hotkeysDirty = true;
  hotkeyMessage();
}
hotkeyForm.onkeydown = (event) => {
  const input = event.target;
  if (!hotkeyInputs.includes(input) || event.key === "Tab") return;
  event.preventDefault();
  event.stopPropagation();
  if (event.key === "Backspace" || event.key === "Escape") {
    editHotkey(input, "");
    return;
  }
  // The physical key remains available when Shift or Alt produces a symbol.
  const key = /^(Key[A-Z]|Digit[0-9])$/.test(event.code) ? event.code.slice(-1) : event.key.toUpperCase();
  const mods = [event.ctrlKey && "Ctrl", event.altKey && "Alt", event.shiftKey && "Shift", event.metaKey && "Win"].filter(Boolean);
  if (mods.length && /^(?:[A-Z0-9]|F(?:[1-9]|1[0-2]))$/.test(key)) editHotkey(input, [...mods, key].join("+"));
};
hotkeyForm.onclick = (event) => {
  const clear = event.target.closest("[data-clear-hotkey]");
  if (clear) editHotkey(hotkeyForm.elements[clear.dataset.clearHotkey], "");
};
$("#hotkey-clear-all").onclick = () => hotkeyInputs.forEach((input) => editHotkey(input, ""));
hotkeyForm.onsubmit = (event) => {
  event.preventDefault();
  const bindings = Object.fromEntries(hotkeyInputs.map(({ name, value }) => [name, value]));
  perform(async () => {
    hotkeyMessage();
    try {
      await api("hotkeys", bindings);
    } catch (err) {
      hotkeyMessage(err.message || "保存快捷键失败");
      return;
    }
    hotkeysDirty = hotkeyInputs.some(({ name, value }) => value !== bindings[name]);
    await refresh();
    notify("已保存快捷键");
  }, event.submitter);
};

$("#terminal-proxy").onclick = (event) => {
  const button = event.target.closest("button[data-shell]");
  if (!button) return;
  return perform(async () => {
    const proxy = `http://${local(config.http_port)}`;
    const commands = {
      powershell: `$env:HTTP_PROXY="${proxy}"; $env:HTTPS_PROXY="${proxy}"`,
      cmd: `set HTTP_PROXY=${proxy}&& set HTTPS_PROXY=${proxy}`,
      git: `git config --global http.proxy ${proxy}`,
      bash: `export HTTP_PROXY=${proxy} HTTPS_PROXY=${proxy}`,
    };
    await navigator.clipboard.writeText(commands[button.dataset.shell]);
    showCopied(button);
    notify("终端代理命令已复制");
  }, button);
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

let loadingCoreVersions = false;
async function loadCoreVersions() {
  if (loadingCoreVersions) return;
  loadingCoreVersions = true;
  const display = (versions, missing) => {
    $("#core-versions").innerHTML = Object.entries(engines).map(([key, name]) =>
      badge(name + " · " + (versions[key] || missing))).join("");
  };
  try {
    display(await api("core-versions"), appVariant === "https-only" ? "精简版未内置" : "未检测到版本");
  } catch {
    display({ https: "内置" }, "检测失败");
  } finally {
    loadingCoreVersions = false;
  }
}

function updateBadge(item) {
  if (item.error) return badge("检查失败", "danger-chip");
  if (!item.current) return badge("未安装");
  if (item.current === "dev") return badge("开发版");
  if (item.has_update) return badge(`有新版本 ${item.latest}`, "active");
  return badge("已是最新", "good-chip");
}

let updatePollTimer;
let latestAppUpdate = null;

function renderUpdateBanner(item, progress) {
  const banner = $("#update-banner");
  if (!banner) return;
  const activePhase = progress && progress.phase && progress.phase !== "idle";
  if (!item?.has_update && !activePhase) {
    banner.hidden = true;
    return;
  }
  const version = progress?.version || item?.latest || "";
  const title = $("#update-banner-title");
  const desc = $("#update-banner-desc");
  const barBox = $("#update-banner-progress");
  const bar = barBox.querySelector("progress");
  const barText = $("#update-banner-progress-text");
  const installBtn = $("#update-banner-install");
  const dismissBtn = $("#update-banner-dismiss");

  if (activePhase) {
    const phaseMap = {
      downloading: "正在下载更新包…",
      verifying: "正在校验 SHA-256…",
      extracting: "正在解压更新包…",
      installing: "正在准备替换程序…",
      restarting: "校验通过，正在重启应用完成更新…",
      error: "自动更新失败",
    };
    title.textContent = version ? `FlyxMesh ${version} · ${phaseMap[progress.phase] || progress.phase}` : (phaseMap[progress.phase] || "正在更新");
    desc.textContent = progress.phase === "error" ? (progress.error || "请稍后重试或前往发布页下载") : "更新期间将自动保留订阅与配置。";
    const showBar = ["downloading", "verifying", "extracting", "installing", "restarting"].includes(progress.phase);
    barBox.hidden = !showBar;
    if (showBar) {
      if (progress.phase === "downloading" && progress.total > 0) {
        bar.max = progress.total;
        bar.value = Math.min(progress.downloaded || 0, progress.total);
        barText.textContent = `${bytes(progress.downloaded || 0)} / ${bytes(progress.total)}`;
      } else {
        bar.removeAttribute("value");
        barText.textContent = phaseMap[progress.phase] || "";
      }
    }
    installBtn.hidden = progress.phase !== "error" || !item?.can_install;
    installBtn.disabled = false;
    dismissBtn.hidden = progress.phase !== "error";
    banner.hidden = false;
    return;
  }

  title.textContent = `发现新版本 FlyxMesh ${version}`;
  desc.textContent = item.size ? `当前 ${item.current} · 安装包约 ${bytes(item.size)} · 支持 SHA-256 校验与无损覆盖升级` : `当前 ${item.current} · 可升级至 ${version}`;
  barBox.hidden = true;
  installBtn.hidden = !item.can_install;
  installBtn.disabled = false;
  dismissBtn.hidden = false;
  banner.hidden = false;
}

async function pollSelfUpdate() {
  try {
    const progress = await api("update-progress");
    renderUpdateBanner(latestAppUpdate, progress);
    if (progress.phase === "restarting") {
      exiting = true;
      clearInterval(updatePollTimer);
      updatePollTimer = undefined;
      return;
    }
    if (progress.phase === "idle" || progress.phase === "error") {
      clearInterval(updatePollTimer);
      updatePollTimer = undefined;
      if (progress.phase === "error") notify(progress.error || "自动更新失败", true);
    }
  } catch {
    if (exiting) {
      clearInterval(updatePollTimer);
      updatePollTimer = undefined;
    }
  }
}

async function startSelfUpdate(buttonEl) {
  if (buttonEl) buttonEl.disabled = true;
  try {
    const progress = await api("install-update", {});
    renderUpdateBanner(latestAppUpdate, progress);
    clearInterval(updatePollTimer);
    updatePollTimer = setInterval(pollSelfUpdate, 400);
  } catch (err) {
    notify(err.message || "无法启动自动更新", true);
    if (buttonEl) buttonEl.disabled = false;
  }
}

function renderUpdateItems(items) {
  const appBox = $("#app-update-result");
  const navBadge = $("#nav-update-badge");
  const list = $("#update-results");
  const appItem = items.find((item) => item.id === "flyxmesh");
  const coreItems = items.filter((item) => item.id !== "flyxmesh");
  if (navBadge) navBadge.hidden = !appItem?.has_update;
  if (appItem) {
    if (appItem.has_update) {
      latestAppUpdate = appItem;
      renderUpdateBanner(appItem, null);
    }
    if (appBox) {
      replaceMarkup(appBox, `
        <div class="app-update-row">
          <div class="update-detail">
            <strong>FlyxMesh 客户端</strong>
            <span class="small">当前 ${escape(appItem.current || appVersion || "—")} · 最新 ${escape(appItem.latest || "—")}${appItem.size ? ` · ${escape(bytes(appItem.size))}` : ""}</span>
            ${appItem.error ? `<span class="small">${escape(appItem.error)}</span>` : ""}
          </div>
          <div class="update-actions">
            ${updateBadge(appItem)}
            ${appItem.can_install ? button("一键更新并重启", "install-update", appItem.id, "primary") : ""}
            ${appItem.has_update || appItem.error ? button("打开发布页", "open-release", appItem.id, "quiet") : ""}
          </div>
        </div>
        ${appItem.has_update && appItem.notes ? `<div class="update-notes">${escape(appItem.notes.slice(0, 600))}</div>` : ""}`);
      appBox.hidden = false;
    }
  }
  replaceMarkup(list, coreItems.map((item) => `
    <li>
      <div class="update-detail">
        <strong>${escape(item.name)}</strong>
        <span class="small">当前 ${escape(item.current || "—")} · 最新 ${escape(item.latest || "—")}</span>
        ${item.error ? `<span class="small">${escape(item.error)}</span>` : ""}
      </div>
      <div class="update-actions">
        ${updateBadge(item)}
        ${item.has_update || !item.current || item.error ? button("打开发布页", "open-release", item.id, "quiet") : ""}
      </div>
    </li>`).join(""));
  list.hidden = !coreItems.length;
}

$("#update-banner-dismiss").onclick = () => { $("#update-banner").hidden = true; };

$("#check-updates").onclick = async (event) => {
  const control = event.currentTarget;
  const state = $("#update-status");
  control.disabled = true;
  control.textContent = "检查中…";
  state.hidden = false;
  state.textContent = "正在检查客户端和内核版本…";
  try {
    const { items } = await api("check-updates", {});
    renderUpdateItems(items);
    state.textContent = "版本检查完成";
  } catch (err) {
    state.textContent = err.message || "版本检查失败";
  } finally {
    control.disabled = false;
    control.textContent = "检查更新";
  }
};

async function silentStartupUpdateCheck() {
  try {
    const { items } = await api("check-updates", {});
    const appItem = items?.find((item) => item.id === "flyxmesh");
    if (appItem?.has_update) {
      latestAppUpdate = appItem;
      renderUpdateItems(items);
    }
  } catch {
    // Silent background check never disturbs the user on offline startup.
  }
}

const backupSecrets = $("#backup-secrets");
backupSecrets.checked = false;
backupSecrets.onchange = () => { $("#backup-warning").hidden = !backupSecrets.checked; };

$("#backup-export").onclick = (e) => perform(async () => {
  const backup = await api("backup-export", { include_secrets: backupSecrets.checked });
  const blob = new Blob([JSON.stringify(backup, null, 2) + "\n"], { type: "application/json" });
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = "flyxmesh-backup-" + backup.exported_at.slice(0, 10).replaceAll("-", "") + ".json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  notify("配置备份已导出");
}, e.currentTarget);

const backupFile = $("#backup-file");
const backupImport = $("#backup-import");
backupImport.onclick = () => { if (config && !pending && !exiting) backupFile.click(); };
backupFile.onchange = async () => {
  const file = backupFile.files[0];
  backupFile.value = "";
  if (!file) return;
  if (file.size > 2 * 1024 * 1024) {
    notify("备份文件不能超过 2 MiB", true);
    return;
  }
  if (!await askConfirm({
    title: "导入配置备份？",
    message: "将恢复代理设置和自定义规则，并合并备份中的手动节点和在线订阅。运行中的代理可能需要重载。",
    confirmLabel: "确认导入",
  })) return;
  await perform(async () => {
    let backup;
    try {
      backup = JSON.parse(await file.text());
    } catch {
      throw new Error("备份文件不是有效的 JSON");
    }
    const result = await api("backup-import", backup);
    await refresh();
    const summary = [
      "已恢复 " + result.custom_rules + " 条规则、" + result.profiles + " 个手动节点",
      "新增 " + result.feeds_added + " 条订阅、更新 " + result.feeds_existing + " 条订阅",
    ];
    if (result.ports_kept_running) summary.push("已保留运行中的端口");
    if (result.feeds_added) summary.push("可点击订阅上的「同步」拉取节点");
    notify(summary.join("。") + "。", false, 8000);
  }, backupImport);
};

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
    proxyToggles.forEach((button) => { button.disabled = true; });
    $("#test-current").disabled = true;
    for (const el of [$("#status"), $("#overview-state")]) {
      el.dataset.state = "stopped";
      el.querySelector("span").textContent = "已退出";
    }
    $("#overview-system-proxy").hidden = true;
    $("#overview-tun").hidden = true;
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
    if (!profile.id && !config.active_feed_id) resetNodeFilters();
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
  const { action, group, id } = el.dataset;
  if (action === "profiles") {
    activate("profiles");
    $("#node-search").focus();
    return;
  }
  if (action === "edit-feed-filter") {
    openFeedFilter(id);
    return;
  }
  if (action === "active-feed" || action === "view-feed") {
    perform(async () => {
      if (action === "active-feed" && id !== activeNodeFeedId()) {
        await api("active-feed", { id });
        resetNodeFilters();
        await refresh();
        notify("已切换启用订阅");
      }
      if (action === "view-feed" && id === activeNodeFeedId()) {
        resetNodeFilters();
        activate("profiles");
        $("#node-search").focus();
      }
    }, el);
    return;
  }
  if (action === "node-test") { testNodes([id]); return; }
  if (action === "node-speed") { void testBandwidth(id); return; }
  if (action === "install-update") {
    void startSelfUpdate(el);
    return;
  }
  if (action === "open-release") {
    el.disabled = true;
    try {
      await api("open-release", { id });
    } catch (err) {
      notify(err.message || "无法打开发布页", true);
    } finally {
      el.disabled = false;
    }
    return;
  }
  if (action === "group-test") { testNodes(policyDelayIDs(group), { group }); return; }
  if (action === "policy-toggle") {
    setPolicyExpanded(group, el.getAttribute("aria-expanded") !== "true");
    renderNodes();
    return;
  }
  if (action === "node-select") {
    perform(async () => {
      if (clashEngine()) {
        const scope = nodeScope();
        await api("mihomo-select", { group, name: id, feed_id: activeNodeFeedId() });
        if (scope !== nodeScope()) return;
        clashRequest?.controller.abort();
        clashRequest = null;
        if (clashProxies[group]) clashProxies[group].now = id;
        await refresh();
        notify(status.running ? "已切换节点" : "已保存节点选择");
      } else if (config.engine === "xray" && group) {
        await api("xray-group-select", { group, name: el.dataset.member, feed_id: activeNodeFeedId() });
        await refresh();
        notify(status.running ? "已切换节点" : "已保存节点选择");
      } else {
        await command(config.engine === "xray" ? "xray-select" : "select", { id, feed_id: activeNodeFeedId() }, "已切换节点");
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
        notify(({ sync: "订阅已同步", "delete-feed": "订阅已移除" })[action] || "节点配置已更新");
      } catch (err) {
        if (action === "sync") await refresh();
        throw err;
      }
    }
  }, el);
});

const feedFilterDialog = $("#feed-filter-dialog");
const feedFilterForm = $("#feed-filter-form");

function openFeedFilter(id) {
  const feed = config.feeds.find((item) => item.id === id);
  if (!feed) return;
  feedFilterForm.dataset.id = id;
  $("#feed-filter-title").textContent = `节点过滤 · ${feed.name}`;
  feedFilterForm.elements.keywords.value = (feed.exclude_keywords || []).join("\n");
  showDialog(feedFilterDialog);
  feedFilterForm.elements.keywords.focus();
}

$("#close-feed-filter").onclick = () => feedFilterDialog.close();
$("#feed-filter-presets").onclick = (event) => {
  const keyword = event.target.closest("[data-keyword]")?.dataset.keyword;
  if (!keyword) return;
  const field = feedFilterForm.elements.keywords;
  const keywords = field.value.split(/\r?\n/).map((item) => item.trim());
  if (!keywords.includes(keyword)) field.value = [field.value.trim(), keyword].filter(Boolean).join("\n");
  field.focus();
};
feedFilterForm.onsubmit = (event) => {
  event.preventDefault();
  void perform(async () => {
    await command("feed-filter", { id: feedFilterForm.dataset.id, text: feedFilterForm.elements.keywords.value }, "");
    feedFilterDialog.close();
    notify("节点过滤已保存");
  }, event.submitter);
};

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
  process_name: "PROCESS-NAME",
};
const ruleTypePlaceholders = {
  domain_suffix: "输入域名或粘贴网址，如 openai.com",
  domain: "输入完整域名，如 api.github.com",
  domain_keyword: "输入域名关键词，如 google",
  ip_cidr: "输入 IP 或 CIDR，如 1.1.1.1 或 203.0.113.0/24",
  process_name: "输入进程名，如 cursor.exe、WeChat.exe",
};

function customRules() {
  return Array.isArray(config?.custom_rules) ? config.custom_rules : [];
}

function ruleTargetOptions(selected = "") {
  const targets = config.engine === "https"
    ? config.profiles.filter((profile) => (profile.feed || "") === activeNodeFeedId()).map((profile) => profile.name)
    : [...groupEntries().filter(([name]) => name !== "GLOBAL").map(([name]) => name),
      ...(config.engine === "xray" ? xrayNodes.map((node) => node.name)
        : Object.keys(policyProxies()).filter((name) => !policyProxies()[name].all?.length && !builtInProxy(name)))];
  const names = [...new Set(targets)];
  if (selected && !names.includes(selected)) names.unshift(selected);
  return '<option value="">默认主代理</option>' + names.map((name) =>
    `<option value="${escape(name)}"${selected === name ? " selected" : ""}>${escape(name)}</option>`).join("");
}

function renderRuleTarget() {
  const field = $("#custom-rule-target");
  $("#custom-rule-target-field").hidden = $("#custom-rule-action").value !== "proxy";
  const options = ruleTargetOptions(field.value);
  if (field.dataset.options !== options) {
    field.innerHTML = options;
    field.dataset.options = options;
  }
}

async function saveCustomRules(next, message) {
  await api("custom-rules", { custom_rules: next });
  await refresh();
  if (message) notify(message);
}

function renderCustomRules() {
  renderRuleTarget();
  const list = customRules();
  $("#custom-rule-count").textContent = list.length;
  $("#clear-custom-rules").hidden = !list.length;
  const container = $("#custom-rule-list");
  if (!list.length) {
    container.innerHTML = '<p class="empty">暂无自定义规则。在上方填写匹配内容即可快速添加，支持回车提交。</p>';
    return;
  }
  replaceMarkup(container, list.map((rule, index) => `
    <div class="custom-rule-row" data-enabled="${rule.enabled}" data-custom-rule-id="${escape(rule.id)}">
      <input type="checkbox" role="switch" data-rule-toggle="${escape(rule.id)}" aria-label="启用规则 ${escape(rule.value)}" ${rule.enabled ? "checked" : ""}>
      <div class="custom-rule-type">
        <span class="badge">${escape(ruleTypeLabels[rule.type] || rule.type)}</span>
        ${rule.type === "process_name" && !clashEngine() ? badge("仅 Mihomo / sing-box", "warning-chip") : ""}
      </div>
      <code>${escape(rule.value)}</code>
      <div class="rule-row-routing">
        <select class="rule-action-select" data-rule-action="${escape(rule.id)}" data-action-kind="${escape(rule.action)}" aria-label="规则动作 ${escape(rule.value)}">
          <option value="proxy"${rule.action === "proxy" ? " selected" : ""}>走代理</option>
          <option value="direct"${rule.action === "direct" ? " selected" : ""}>直连</option>
          <option value="reject"${rule.action === "reject" ? " selected" : ""}>拒绝</option>
        </select>
        ${rule.action === "proxy" ? `<select class="rule-action-select" data-rule-target="${escape(rule.id)}" aria-label="指定策略组或出口 ${escape(rule.value)}">
          ${ruleTargetOptions(rule.target)}
        </select>` : ""}
      </div>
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
  $("#fallback-auto-label").textContent = subDefault === "proxy" ? "跟随订阅（默认代理）"
    : subDefault === "reject" ? "跟随订阅（默认拒绝）" : "跟随订阅（默认直连）";
}

const cloudflareDelayURL = "https://cp.cloudflare.com/generate_204";
let editingDelayURL = false;

function renderDelaySettings() {
  const saved = config.delay_test_url || "";
  const preset = editingDelayURL ? "custom" : saved === cloudflareDelayURL ? "cloudflare"
    : !saved || saved === "https://www.gstatic.com/generate_204" ? "default" : "custom";
  $("#delay-test-preset").value = preset;
  $("#delay-test-custom").hidden = preset !== "custom";
  if (!editingDelayURL) $("#delay-test-url").value = preset === "custom" ? saved : "";
}

$("#delay-test-preset").onchange = (event) => {
  const select = event.currentTarget;
  editingDelayURL = select.value === "custom";
  if (editingDelayURL) {
    renderDelaySettings();
    $("#delay-test-url").focus();
    return;
  }
  const url = select.value === "cloudflare" ? cloudflareDelayURL : "";
  void perform(() => command("delay-test-url", { url }, "延迟测速地址已保存"), select).finally(renderDelaySettings);
};

$("#delay-test-url").oninput = () => { editingDelayURL = true; };
$("#delay-test-form").onsubmit = (event) => {
  event.preventDefault();
  if ($("#delay-test-preset").value !== "custom") return;
  const input = $("#delay-test-url");
  const url = input.value.trim();
  if (!url) {
    notify("请输入自定义测速地址", true);
    input.focus();
    return;
  }
  void perform(async () => {
    await command("delay-test-url", { url }, "延迟测速地址已保存");
    editingDelayURL = false;
    renderDelaySettings();
  }, event.submitter);
};

$("#custom-rule-type").onchange = (e) => {
  $("#custom-rule-value").placeholder = ruleTypePlaceholders[e.target.value] || "";
};
$("#custom-rule-action").onchange = () => renderRuleTarget();

$("#custom-rule-form").onsubmit = (e) => {
  e.preventDefault();
  const form = e.target;
  const value = form.elements.value.value.trim();
  if (!value) return;
  const entry = {
    type: form.elements.type.value,
    value,
    action: form.elements.action.value,
    target: form.elements.action.value === "proxy" ? form.elements.target.value : "",
    enabled: true,
  };
  perform(async () => {
    await saveCustomRules([entry, ...customRules()], "已添加自定义规则并生效");
    form.elements.value.value = "";
    form.elements.target.value = "";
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
    return;
  }
  const targetId = e.target.dataset.ruleTarget;
  if (targetId) {
    const target = e.target.value;
    const next = customRules().map((rule) => rule.id === targetId ? { ...rule, target } : rule);
    perform(() => saveCustomRules(next, "规则策略组/出口已更新"), e.target);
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

$("#feed-dns").onchange = (e) => {
  const enabled = e.target.checked;
  e.target.checked = !enabled;
  void perform(() => command("feed-dns", { id: activeNodeFeedId(), enabled }), e.target);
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

let clashProxies = Object.create(null);
let clashPreview = Object.create(null);
let expandedPolicies;
const filterExpansion = new Map();
let filterExpansionKey;
const policyCards = new Map();
let policyCardId = 0;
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
let xrayNodeIDs = new Set();
let xrayActive = "";
let xrayProxies = Object.create(null);
let xrayMainGroup = "";
let xrayGeoAssets = {};
let byDelay = false;
let nodeFilter = "all";
let ruleFilter = "all";
let nodeMarkup = "";
const latencies = new Map();
const bandwidths = new Map();
let bandwidthRequest;
const testing = new Set();
const batches = new Map();
const groupTests = new Set();
let nodeTestPool = { queue: [], active: 0 };
let nodeTestController = new AbortController();
const testKey = (scope, id) => `${scope}\n${id}`;

function clashEngine() {
  return ["mihomo", "singbox"].includes(config?.engine);
}

function activeNodeFeedId() {
  return config.active_feed_id;
}

function nodeScope() {
  const id = activeNodeFeedId();
  const feed = config.feeds.find((item) => item.id === id);
  return JSON.stringify([config.engine, id, feed?.yaml, feed?.singbox, feed?.base64, feed?.exclude_keywords]);
}

function policyProxies() {
  return config?.engine === "xray" ? xrayProxies : clashProxies;
}

function policyMemberId(name) {
  return config.engine === "xray" ? xrayProxies[name]?.node_id : name;
}

function policyDelayIDs(name) {
  if (clashEngine()) return clashProxies[name]?.all || [];
  const ids = new Set();
  const seen = new Set();
  const pending = [name];
  while (pending.length) {
    const member = pending.pop();
    if (seen.has(member)) continue;
    seen.add(member);
    const proxy = xrayProxies[member];
    if (proxy?.node_id) ids.add(proxy.node_id);
    for (const child of proxy?.all || []) pending.push(child);
  }
  return [...ids];
}

const primaryPolicyNames = ["节点选择", "代理", "proxy", "select", "代理选择"];

function groupPriority(name, group) {
  const label = name.toLowerCase().replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, "");
  const rank = isSelector(group) ? primaryPolicyNames.indexOf(label) : -1;
  if (rank >= 0) return rank;
  if (["global", "direct", "全球直连", "漏网之鱼", "兜底", "final", "fallback"].includes(label)) return primaryPolicyNames.length + 2;
  if (/^(ai\b|openai\b|chatgpt\b|claude\b|人工智能|流媒体|telegram\b|netflix\b|youtube\b)/.test(label)) return primaryPolicyNames.length;
  return primaryPolicyNames.length + 1;
}

function groupEntries() {
  return Object.entries(policyProxies()).filter(([, value]) => value.all?.length).sort(([a, left], [b, right]) =>
    (config.mode === "global" ? Number(b === "GLOBAL") - Number(a === "GLOBAL") : 0) ||
    groupPriority(a, left) - groupPriority(b, right) ||
    Number(isSelector(right)) - Number(isSelector(left)) || a.localeCompare(b));
}

function mainPolicyGroup(groups) {
  if (config.engine === "xray" && xrayMainGroup) return xrayMainGroup;
  if (config.mode === "global" && clashEngine() && clashProxies.GLOBAL?.all?.length) return "GLOBAL";
  return groups.find(([, group]) => isSelector(group))?.[0] || groups[0]?.[0] || "";
}

function resolvePolicy(name) {
  const path = [name];
  const visited = new Set(path);
  const proxies = policyProxies();
  while (proxies[name]?.all?.length) {
    const next = proxies[name].now;
    if (!next) return { path };
    path.push(next);
    if (visited.has(next)) return { path, cycle: true };
    visited.add(next);
    name = next;
  }
  return { path, target: name };
}

function isSelector(group) {
  return group?.type?.toLowerCase() === "selector";
}

function nodeRows() {
  if (config.engine === "xray") return xrayNodes;
  if (config.engine === "https") return config.profiles.filter((p) => (p.feed || "") === activeNodeFeedId())
    .map((p) => ({ ...p, protocol: p.protocol || "https" }));
  const groups = Object.values(clashProxies).filter((proxy) => proxy.all?.length);
  const names = groups.length ? [...new Set(groups.flatMap((group) => group.all))] : Object.keys(clashProxies);
  return clashRows(names);
}

function clashRows(names) {
  return names.map((name) => ({ id: name, name, protocol: clashProxies[name]?.type }));
}

function activeNodeSourceName() {
  return config.feeds.find((feed) => feed.id === activeNodeFeedId())?.name ?? "手动节点";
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
  const live = config.engine === "https" ? status.probes?.[id] : undefined;
  if (live && (!cached || Date.parse(live.at) > Date.parse(cached.at))) return live;
  if (cached) return cached;
  if (!clashEngine()) return undefined;
  const delay = clashProxies[id]?.history?.at(-1)?.delay;
  if (Number.isFinite(delay) && delay > 0) return { latency_ms: delay };
  if (clashProxies[id]?.all?.length) {
    const target = resolvePolicy(id).target;
    if (target && target !== id && canTestNode(target)) return latencyFor(scope, target);
  }
}

function protocolName(type = "") {
  return ({ https: "HTTPS", http: "HTTP", socks: "SOCKS5", socks5: "SOCKS5", shadowsocks: "SS",
    hysteria2: "Hysteria2", anytls: "AnyTLS", selector: "Selector", urltest: "URLTest",
    direct: "直连", reject: "拒绝", fallback: "Fallback", "load-balance": "Load Balance", loadbalance: "Load Balance" })[type.toLowerCase()] || type.toUpperCase();
}

function latencyDisplay(result, busy = false) {
  if (busy) return { speed: "testing", value: "测速中", title: "正在测速" };
  if (!result) return { speed: "idle", value: "未测速", title: "未测速" };
  if (result.error) {
    const speed = delayFailureState(result.error);
    return { speed, value: speed === "timeout" ? "超时" : "失败", title: result.error };
  }
  const speed = result.latency_ms < 300 ? "fast" : result.latency_ms <= 1000 ? "medium" : "slow";
  return { speed, value: `${result.latency_ms} ms`, title: `延迟 ${result.latency_ms} 毫秒` };
}

function builtInProxy(id) {
  const type = clashProxies[id]?.type?.toLowerCase();
  if (["direct", "reject", "reject-drop", "block", "compatible", "pass", "dns"].includes(type)) return true;
  return !clashProxies[id]?.all?.length &&
    ["DIRECT", "REJECT", "REJECT-DROP", "BLOCK", "COMPATIBLE", "PASS", "DNS"].includes(id);
}

function canTestNode(id) {
  if (config.engine === "xray") return xrayNodeIDs.has(id);
  return !clashEngine() || !builtInProxy(id);
}

function latencyMarkup(scope, id) {
  const { speed, value, title } = latencyDisplay(latencyFor(scope, id), testing.has(testKey(scope, id)));
  return `<span class="latency" data-speed="${speed}" title="${escape(title)}">${escape(value)}</span>`;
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

function xrayPolicyActive() {
  return config?.engine === "xray" && config.mode === "rule" && Object.values(xrayProxies).some((proxy) => proxy.all?.length);
}

function currentNodeId(policy = mainPolicyGroup(groupEntries())) {
  if (config.mode === "direct") return undefined;
  if (clashEngine() || xrayPolicyActive()) return policyMemberId(resolvePolicy(policy).target);
  return config.engine === "xray" ? xrayActive : config.active;
}

function renderConnection(selected, node, scope, policy) {
  const isClash = clashEngine();
  const traffic = status.running && !isSwitching() ? (isClash ? clashTraffic?.traffic : status.traffic) : null;
  const result = selected && canTestNode(selected) ? latencyFor(scope, selected) : null;
  const busy = Boolean(selected && testing.has(testKey(scope, selected)));
  const latency = latencyDisplay(result, busy);
  const testable = Boolean(node && canTestNode(selected));
  const test = $("#test-current");
  test.hidden = !testable;
  test.disabled = isSwitching() || busy || isClash && !status.running;
  test.title = isClash && !status.running ? "启动代理后可测速" : "测试当前节点延迟";
  const detail = $("#active-detail");
  $("#active-engine").textContent = engines[config.engine];
  $("#active-mode").textContent = modes[config.mode];
  const exit = policy ? resolvePolicy(policy).target : node?.name;
  const nodeName = config.mode === "direct" || exit === "DIRECT" ? "直连"
    : exit === "REJECT" ? "拒绝"
      : exit ? flaggedName(exit) : policy ? (status.running ? "等待策略组选择节点" : "连接后查看策略组节点") : "尚未配置节点";
  $("#active-node").textContent = nodeName;
  $("#active-node").title = $("#active-node").textContent;
  const source = $("#active-feed");
  source.textContent = activeNodeSourceName();
  source.title = source.textContent;
  if (policy && config.mode !== "direct") {
    detail.textContent = `策略组 · ${policy}`;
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
  $("#core-traffic").hidden = !isClash || !status.running;
  const connections = clashTraffic?.connections;
  $("#connection-count").textContent = Array.isArray(connections) ? connections.length
    : Number.isFinite(connections) ? connections : "—";
  for (const [id, rate] of [["#speed-up", traffic?.up], ["#speed-down", traffic?.down]]) {
    $(id).textContent = rate == null ? "—" : `${bytes(rate)}/s`;
    $(id).title = rate == null ? "暂无实时速率" : $(id).textContent;
  }
  $("#current-latency").dataset.speed = latency.speed;
  $("#current-latency").textContent = latency.value;
  $("#current-latency").title = latency.title;
  $("#current-latency").hidden = !testable;
}

const policyTypes = new Map([
  ["selector", "手动选择"], ["urltest", "自动测速"], ["fallback", "故障转移"],
  ["loadbalance", "负载均衡"], ["load-balance", "负载均衡"], ["relay", "链式代理"],
]);
const policyNotices = {
  xray: "当前 Xray 订阅未包含策略组，导入含 Clash 规则的 FLYX 订阅可启用多出口策略组",
  https: "当前内核（内置 HTTPS）不支持策略组，仅支持单个上游 HTTPS 节点出口。如需策略组与高级分流，请切换至 Mihomo 或 sing-box 内核。",
};

function bandwidthButton(scope, id, group, name = id) {
  const running = bandwidthRequest?.key === testKey(scope, id);
  const disabled = !running && (bandwidthRequest || isSwitching() || exiting);
  return `<button type="button" class="quiet" data-action="node-speed" data-id="${escape(id)}"
    ${group == null ? "" : `data-group="${escape(group)}"`}
    aria-label="${running ? "取消带宽测速" : "测带宽"} ${escape(name)}"
    ${running ? 'title="点击取消"' : ""} ${disabled ? "disabled" : ""}>${running ? "测速中…" : "测带宽"}</button>`;
}

function bandwidthMarkup(scope, id) {
  const result = bandwidths.get(scope)?.get(id);
  if (!result) return "";
  const rate = `${result.mbps.toFixed(1)} Mbps`;
  const size = `${(result.bytes / (1 << 20)).toFixed(1)} MiB`;
  const duration = `${(result.duration_ms / 1000).toFixed(2)} s`;
  const title = `${rate} (${(result.bytes_per_sec / 1e6).toFixed(1)} MB/s · 已下载 ${size} / ${duration})`;
  return `<span class="badge active bandwidth" title="${escape(title)}">${rate}</span>`;
}

async function testBandwidth(id) {
  const scope = nodeScope();
  const key = testKey(scope, id);
  if (bandwidthRequest) {
    if (bandwidthRequest.key === key) bandwidthRequest.controller.abort();
    return;
  }
  if (exiting || isSwitching() || !canMeasureBandwidth(id)) return;

  const controller = new AbortController();
  bandwidthRequest = { key, controller };
  const renderBandwidth = () => {
    renderNodes();
    if (tab === "site-probes" && matrixView) renderMatrixResults();
  };
  renderBandwidth();
  try {
    const result = await api("speedtest", { id }, controller.signal);
    if (result.error) throw new Error(result.error);
    if (!bandwidths.has(scope)) bandwidths.set(scope, new Map());
    bandwidths.get(scope).set(id, result);
  } catch (err) {
    if (!controller.signal.aborted) notify(err.message || "带宽测速失败", true);
  } finally {
    bandwidthRequest = undefined;
    renderBandwidth();
  }
}

function flagMarkup(name, { code = false } = {}) {
  const symbol = countryFlag(name, code);
  return `<span class="country-flag" aria-hidden="true">${symbol}</span> ${escape(unflaggedName(name))}`;
}

function nodeCard(node, scope, selected, canSelect, canTest, group) {
  const id = escape(node.id);
  const name = escape(node.name);
  const current = (node.member ?? node.id) === selected;
  const testable = canTestNode(node.id);
  const speedable = canMeasureBandwidth(node.id);
  const busy = testing.has(testKey(scope, node.id));
  return `<article class="node-card${current ? " selected" : ""}">
    <button type="button" class="node-choice" data-action="node-select" data-id="${id}" ${group == null ? "" : `data-group="${escape(group)}"`}
      ${node.member == null ? "" : `data-member="${escape(node.member)}"`}
      aria-pressed="${current}" ${canSelect ? "" : "disabled"}>
      <strong class="node-name" title="${name}">${flagMarkup(node.name)}</strong>
      <span class="node-badges">${node.protocol ? badge(protocolName(node.protocol)) : ""}${node.line_type ? badge(node.line_type) : ""}
        ${current ? badge("✓ 当前", "active") : ""}</span>
    </button>
    <div class="node-card-footer">
      <div class="node-measurements">
        ${testable ? latencyMarkup(scope, node.id) : ""}${speedable ? bandwidthMarkup(scope, node.id) : ""}
      </div>
      <div class="node-card-actions">
        ${testable ? `<button type="button" class="quiet" data-action="node-test" data-id="${id}" ${group == null ? "" : `data-group="${escape(group)}"`}
          aria-label="测速 ${name}" ${canTest && !busy ? "" : "disabled"}>测速</button>` : ""}
        ${speedable ? bandwidthButton(scope, node.id, group, node.name) : ""}
        ${config.engine === "https" ? `<button type="button" class="quiet" data-action="edit" data-id="${id}" aria-label="编辑 ${name}">编辑</button>` : ""}
      </div>
    </div>
  </article>`;
}

function nodeSearch() {
  return $("#node-search").value.trim().toLocaleLowerCase();
}

function filteringNodes() {
  return Boolean(nodeSearch() || nodeFilter !== "all");
}

function setPolicyExpanded(name, expanded) {
  if (filteringNodes()) {
    filterExpansion.set(name, expanded);
    return;
  }
  expandedPolicies ??= new Set([mainPolicyGroup(groupEntries())]);
  if (expanded) expandedPolicies.add(name);
  else expandedPolicies.delete(name);
}

function newPolicyCard(name) {
  const card = document.createElement("article");
  const id = `policy-body-${++policyCardId}`;
  card.className = "policy-group";
  card.innerHTML = `
    <header class="policy-group-head">
      <button type="button" class="policy-toggle quiet" data-action="policy-toggle" data-group="${escape(name)}" id="${id}-toggle" aria-controls="${id}">
        <svg class="icon policy-arrow" viewBox="0 0 24 24" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg>
        <span class="policy-meta"><strong class="node-name" title="${escape(name)}">${escape(name)}</strong><span class="policy-type"></span></span>
        <span class="policy-summary"></span>
      </button>
      <button type="button" class="quiet policy-test" data-action="group-test" data-group="${escape(name)}" aria-label="测速 ${escape(name)}">测速</button>
    </header>
    <div class="policy-group-body" id="${id}" role="group" aria-labelledby="${id}-toggle" hidden></div>`;
  return {
    card,
    toggle: card.querySelector(".policy-toggle"),
    type: card.querySelector(".policy-type"),
    summary: card.querySelector(".policy-summary"),
    test: card.querySelector(".policy-test"),
    body: card.querySelector(".policy-group-body"),
  };
}

function renderPolicyGroups(groups, scope, mainGroup, canTest) {
  const container = $("#policy-groups");
  const filtering = filteringNodes();
  const expansionKey = JSON.stringify([scope, nodeSearch(), nodeFilter]);
  if (filterExpansionKey !== expansionKey) {
    filterExpansionKey = expansionKey;
    filterExpansion.clear();
  }
  const visible = [];
  const names = new Set(groups.map(({ name }) => name));
  for (const [name, view] of policyCards) {
    if (names.has(name)) continue;
    view.card.remove();
    policyCards.delete(name);
  }
  let position = container.firstElementChild;
  for (const { name, group, nodes } of groups) {
    if (!policyCards.has(name)) policyCards.set(name, newPolicyCard(name));
    const view = policyCards.get(name);
    if (view.card !== position) container.insertBefore(view.card, position);
    position = view.card.nextElementSibling;
    view.card.hidden = filtering && !nodes.length;
    if (view.card.hidden) continue;
    const expanded = filtering ? filterExpansion.get(name) ?? true : expandedPolicies?.has(name) ?? name === mainGroup;
    visible.push({ name, expanded });
    if (view.toggle.getAttribute("aria-expanded") !== String(expanded)) {
      view.toggle.setAttribute("aria-expanded", String(expanded));
    }
    view.body.hidden = !expanded;
    const rawType = group.type?.toLowerCase();
    const typeLabel = rawType === "selector" || rawType === "select" ? "" : (policyTypes.get(rawType) ?? protocolName(group.type));
    const metadata = `${typeLabel ? `<span>${escape(typeLabel)}</span>` : ""}<span>${group.all.length} 个成员</span>`;
    if (view.metadata !== metadata) {
      replaceMarkup(view.type, metadata);
      view.metadata = metadata;
    }
    const { path, target, cycle } = resolvePolicy(name);
    const targetID = policyMemberId(target);
    const current = target || (cycle ? "循环引用" : "等待选择");
    const summary = `<span class="policy-route"${path.length > 1 ? ` title="${escape(path.join(" → "))}"` : ""}>
      <span class="policy-route-target">${target === "DIRECT" ? "直连" : target === "REJECT" ? "拒绝" : target ? flagMarkup(target) : current}</span></span>
      ${targetID && canTestNode(targetID) ? latencyMarkup(scope, targetID) : ""}`;
    if (view.summaryMarkup !== summary) {
      replaceMarkup(view.summary, summary);
      view.summaryMarkup = summary;
    }
    const busy = groupTests.has(name);
    view.test.disabled = !canTest || busy || !policyDelayIDs(name).some((id) => canTestNode(id) && !testing.has(testKey(scope, id)));
    const label = busy ? "测速中" : "测速";
    if (view.test.textContent !== label) view.test.textContent = label;
    if (!expanded) {
      if (view.bodyMarkup) {
        view.body.replaceChildren();
        view.bodyMarkup = "";
      }
      continue;
    }
    const selectable = isSelector(group);
    const body = `${selectable ? "" : '<p class="policy-auto-hint">此策略组自动选择节点。</p>'}
      <div class="node-grid">${nodes.map((node) =>
        nodeCard(node, scope, group.now, selectable && !isSwitching(), canTest, name)).join("")}</div>`;
    if (view.bodyMarkup !== body) {
      replaceMarkup(view.body, body);
      view.bodyMarkup = body;
    }
  }
  const toggle = $("#toggle-policy-groups");
  toggle.hidden = groups.length < 2;
  toggle.disabled = !visible.length;
  const allExpanded = visible.length > 0 && visible.every(({ expanded }) => expanded);
  const label = allExpanded ? "全部收起" : "展开全部";
  if (toggle.textContent !== label) toggle.textContent = label;
  toggle.onclick = () => {
    for (const { name } of visible) setPolicyExpanded(name, !allExpanded);
    renderNodes();
  };
  container.hidden = !visible.length;
  return !container.hidden;
}

function renderNodes() {
  const scope = nodeScope();
  const isClash = clashEngine();
  if (clashKey !== scope) {
    cancelCoreRequests();
    latencies.delete(clashKey);
    clashKey = scope;
    clashProxies = Object.create(null);
    expandedPolicies = undefined;
    clearTraffic();
    clashProxyRevision = -1;
  }
  if (isClash && !status.running) clashProxies = clashPreview;
  const groups = groupEntries();
  const mainGroup = mainPolicyGroup(groups);
  const active = currentNodeId(mainGroup);
  const rows = nodeRows();
  const source = $("#node-source");
  const sourceLabel = `当前来源 · ${activeNodeSourceName()}`;
  if (source.textContent !== sourceLabel) source.textContent = sourceLabel;
  const feedFilter = $("#node-feed-filter");
  const filteredCount = $("#node-filtered-count");
  feedFilter.dataset.id = activeNodeFeedId();
  feedFilter.hidden = !activeNodeFeedId();
  filteredCount.textContent = filteredNodeLabel(activeNodeFeedId());
  filteredCount.hidden = !filteredCount.textContent;
  const search = nodeSearch();
  const visibleGroups = groups.map(([name, group]) => ({
    name, group, nodes: matchingNodes(config.engine === "xray" ? group.all.map((member) => ({
      id: policyMemberId(member) || "", member, name: member, protocol: xrayProxies[member]?.type,
    })) : clashRows(group.all), search, scope, name),
  }));
  const filtered = visibleGroups.length
    ? [...new Map(visibleGroups.flatMap(({ nodes }) => nodes.map((node) => [node.member ?? node.id, node]))).values()]
    : matchingNodes(rows, search, scope);
  const counts = { available: 0, timeout: 0, failed: 0 };
  for (const node of rows) {
    const state = nodeTestState(scope, node.id);
    if (state !== "idle") counts[state]++;
  }
  for (const control of all("#node-filter button")) {
    const state = control.dataset.filter;
    const label = { all: "全部", available: "可用", timeout: "超时", failed: "失败" }[state];
    const text = state !== "all" && (counts.available || counts.timeout || counts.failed) ? `${label} ${counts[state]}` : label;
    if (state === "failed") control.hidden = counts.failed === 0 && nodeFilter !== "failed";
    if (control.textContent !== text) control.textContent = text;
  }
  const canTest = !isSwitching() && (!isClash || status.running);
  const notice = $("#policy-group-notice");
  const description = groups.length ? "" : policyNotices[config.engine];
  notice.hidden = !description;
  if (description && notice.lastElementChild.textContent !== description) notice.lastElementChild.textContent = description;
  $("#auto-failover-setting").hidden = !description;
  const failover = $("#auto-failover");
  failover.checked = !!config.auto_failover;
  failover.disabled = isSwitching();

  renderConnection(active, rows.find((node) => node.id === active), scope, isClash || xrayPolicyActive() ? mainGroup : "");
  $("#nav-nodes").textContent = rows.length;
  const hasVisibleGroups = renderPolicyGroups(visibleGroups, scope, mainGroup, canTest);
  const runningTests = rows.filter((node) => testing.has(testKey(scope, node.id))).length;
  const summary = [
    `${filtered.length} 个节点`,
    runningTests ? `正在测速 ${runningTests} 个` : "",
    isClash && groups.length && !status.running ? "已停止 · 可预选节点，启动后生效" : "",
  ].filter(Boolean).join(" · ");
  if ($("#node-summary").textContent !== summary) $("#node-summary").textContent = summary;
  const batch = batches.get(scope);
  const progress = $("#test-progress");
  progress.hidden = !batch;
  if (batch) {
    const bar = progress.querySelector("progress");
    bar.max = batch.total;
    bar.value = batch.done;
    $("#test-progress-label").textContent = `测速中 ${batch.done} / ${batch.total}`;
  }
  const testAll = $("#test-all");
  const targets = filtered.map(({ id }) => id).filter(canTestNode);
  testAll.disabled = !canTest || !targets.length || runningTests > 0 || Boolean(batch);
  testAll.onclick = () => testNodes(targets, { bulk: true });
  $("#sort-nodes").setAttribute("aria-pressed", String(byDelay));
  const empty = nodeFilter !== "all" ? "当前节点列表没有符合此状态的节点，可切回「全部」。"
    : search ? "没有匹配的节点。"
    : isClash ? "当前配置没有可显示的节点。"
    : config.engine === "xray" ? "导入 Xray 分享链接或同步含兼容节点的 FLYX 订阅。"
    : "添加节点或导入订阅配置。";
  const policyEmpty = $("#policy-group-empty");
  policyEmpty.hidden = !visibleGroups.length || hasVisibleGroups;
  if (!policyEmpty.hidden && policyEmpty.textContent !== empty) policyEmpty.textContent = empty;
  const list = $("#profile-list");
  list.hidden = Boolean(visibleGroups.length);
  const selected = config.engine === "xray" ? xrayActive : config.active;
  const markup = list.hidden ? "" : filtered.map((node) =>
    nodeCard(node, scope, selected, !isClash && !isSwitching(), canTest)).join("") || `<p class="empty">${empty}</p>`;
  if (markup !== nodeMarkup) {
    replaceMarkup(list, markup);
    nodeMarkup = markup;
  }
}

function testNodes(ids, { bulk = false, group } = {}) {
  const scope = nodeScope();
  const clash = clashEngine();
  if (exiting || isSwitching() || (clash && !status.running)) return;
  const queue = [...new Set(ids)].filter((id) => canTestNode(id) && !testing.has(testKey(scope, id)));
  if (!queue.length) return;
  const batchKey = scope;
  const batch = bulk ? { total: queue.length, done: 0 } : null;
  if (batch) batches.set(batchKey, batch);
  if (group !== undefined) groupTests.add(group);
  if (!latencies.has(scope)) latencies.set(scope, new Map());
  const results = latencies.get(scope);
  const { signal } = nodeTestController;
  const action = clash ? "mihomo-delay" : config.engine === "xray" ? "xray-test" : "test";
  let remaining = queue.length;
  for (const id of queue) {
    testing.add(testKey(scope, id));
    nodeTestPool.queue.push(async () => {
      try {
        const result = await api(action, clash ? { name: id } : { id }, signal);
        if (signal.aborted) return;
        results.set(id, !clash ? result : Number.isFinite(result.delay) && result.delay > 0
          ? { latency_ms: result.delay } : { error: "测速未返回有效延迟" });
      } catch (err) {
        if (!signal.aborted) results.set(id, { error: err.message, at: new Date().toISOString() });
      } finally {
        if (!signal.aborted) {
          testing.delete(testKey(scope, id));
          if (--remaining === 0 && group !== undefined) groupTests.delete(group);
          if (batch && ++batch.done === batch.total) batches.delete(batchKey);
          renderNodes();
        }
      }
    });
  }
  renderNodes();
  drainNodeTests(nodeTestPool);
}

function drainNodeTests(pool) {
  while (pool.active < 4 && pool.queue.length) {
    pool.active++;
    pool.queue.shift()().finally(() => {
      pool.active--;
      drainNodeTests(pool);
    });
  }
}

function nodeTestState(scope, id) {
  const result = canTestNode(id) ? latencyFor(scope, id) : undefined;
  return !result ? "idle" : result.error ? delayFailureState(result.error) : "available";
}

function matchingNodes(rows, query, scope, group = "") {
  const groupMatch = group.toLocaleLowerCase().includes(query);
  const filtered = rows.filter((node) =>
    (nodeFilter === "all" || nodeTestState(scope, node.id) === nodeFilter) &&
    (groupMatch || `${node.name} ${protocolName(node.protocol)} ${node.line_type || ""}`.toLocaleLowerCase().includes(query)));
  if (byDelay) {
    const score = (id) => {
      const result = canTestNode(id) ? latencyFor(scope, id) : undefined;
      return result?.error ? Infinity : result?.latency_ms ?? Number.MAX_SAFE_INTEGER;
    };
    filtered.sort((a, b) => score(a.id) - score(b.id));
  }
  return filtered;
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
$("#test-current").onclick = () => {
  const current = currentNodeId();
  const target = clashEngine() && current ? resolvePolicy(current).target : current;
  if (target) testNodes([target]);
};

function cancelCoreRequests() {
  clashRequest?.controller.abort();
  clashRequest = null;
  nodeTestController.abort();
  nodeTestController = new AbortController();
  nodeTestPool.queue.length = 0;
  nodeTestPool = { queue: [], active: 0 };
  testing.clear();
  groupTests.clear();
  batches.clear();
}

async function pollClash() {
  if (exiting || !clashEngine() || isSwitching() || !status.running) return;
  const scope = nodeScope();
  const revision = status.revision;
  const version = actionVersion;
  const running = status.running;
  const view = tab;
  const showNodes = view === "overview" || view === "profiles";
  const loadProxies = showNodes || view === "site-probes" && matrixView || clashProxyRevision !== revision;
  const key = JSON.stringify([scope, revision, running, view]);
  if (clashRequest?.key === key) return;
  clashRequest?.controller.abort();
  clashRequest = null;
  if (!loadProxies) return;
  const controller = new AbortController();
  const request = { key, controller };
  clashRequest = request;
  const { signal } = controller;
  const current = () => !signal.aborted && version === actionVersion && scope === nodeScope() &&
    revision === status.revision && running === status.running && view === tab;
  try {
    const proxiesRequest = api("mihomo/proxies", undefined, signal);
    const [proxies, overview] = await Promise.all([
      proxiesRequest,
      view === "overview" && running ? api("mihomo/overview", undefined, signal) : null,
    ]);
    if (!current()) return;
    clashProxies = Object.assign(Object.create(null), proxies);
    clashProxyRevision = revision;
    if (overview && (overview.traffic || !Array.isArray(overview.connections))) {
      clashTraffic = overview;
      recordTraffic(overview.traffic);
    }
    renderNodes();
    if (view === "rules") renderCustomRules();
    syncMatrixPage();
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
  const key = JSON.stringify([config.engine, status.running, status.revision, activeNodeFeedId(), xrayGeoAssets]);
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
  const missing = config.engine === "xray" && groupEntries().length ? [
    !xrayGeoAssets.geosite && "cores/geosite.dat", !xrayGeoAssets.geoip && "cores/geoip.dat",
  ].filter(Boolean) : [];
  const assetNotice = $("#xray-geo-notice");
  assetNotice.hidden = missing.length === 0;
  assetNotice.textContent = missing.length ? `未检测到 ${missing.join("、")}，高级规则集已跳过` : "";
  const sourceEl = $("#feed-rule-source");
  const unsupportedEl = $("#feed-rule-unsupported");
  if (!data || data.source === "none") {
    sourceEl.textContent = "未关联订阅规则";
    unsupportedEl.hidden = true;
    $("#feed-rule-count").textContent = "0 条规则";
    $("#feed-rule-list").innerHTML = '<tr><td colspan="4" class="empty">拉取或导入订阅后，订阅中的分流规则将自动显示在此处。</td></tr>';
    return;
  }
  const sourceText = data.source === "runtime"
    ? `${data.feed_name ? `${data.feed_name} · ` : ""}${engines[config.engine]} 实时生效`
    : `${data.feed_name || "订阅"}${clashEngine() && !status.running ? " · 订阅预览" : ""}`;
  sourceEl.textContent = sourceText;
  unsupportedEl.hidden = !data.unsupported;
  if (data.unsupported) {
    unsupportedEl.textContent = config.engine === "xray" ? `其中 ${data.unsupported} 条规则已跳过`
      : `其中 ${data.unsupported} 条高级规则仅 Mihomo / sing-box 生效`;
  }
  const query = $("#feed-rule-search").value.trim();
  const filter = query.toLowerCase();
  const matcher = query ? searchMatcher(query) : null;
  const format = (value) => matcher ? highlightMatch(value || "—", matcher) : escape(value || "—");
  const rules = data.rules || [];
  const exactKind = $("#feed-rule-search").dataset.exactKind;
  const matches = rules.filter(({ type, payload, target, action }) =>
    (ruleFilter === "all" || action === ruleFilter) &&
    (exactKind ? ruleTypeKey(type) === ruleTypeKey(exactKind) && (payload || "").toLowerCase() === filter
      : `${type} ${payload} ${target}`.toLowerCase().includes(filter)));
  const ruleLimit = 300;
  $("#feed-rule-count").textContent = `${matches.length} / ${rules.length} 条规则${matches.length > ruleLimit ? ` · 显示前 ${ruleLimit} 条` : ""}`;
  const colors = { direct: "good-chip", reject: "danger-chip", proxy: "active" };
  replaceMarkup($("#feed-rule-list"), matches.slice(0, ruleLimit).map(({ key, type, payload, target, action, supported, disabled, overridden }) => `
    <tr class="${supported === false ? "rule-unsupported" : ""}" data-rule-disabled="${!!disabled}">
      <td><span class="badge">${format(type)}</span>${supported === false ? `<span class="badge warning-chip rule-unsupported-tag">${config.engine === "xray" ? "已跳过" : "仅 Mihomo / sing-box"}</span>` : ""}</td>
      <td><code>${format(payload)}</code>${disabled ? badge("已停用", "feed-rule-status") : ""}${overridden ? badge("已被自定义规则覆写", "feed-rule-status warning-chip") : ""}</td>
      <td><span class="badge ${colors[action] || "active"}">${format(target)}</span></td>
      <td><div class="actions feed-rule-actions">
        <button type="button" class="quiet" data-feed-rule-toggle="${escape(key)}" data-enable="${!!disabled}">${disabled ? "恢复" : "停用"}</button>
        <button type="button" class="quiet" data-feed-rule-override="${escape(key)}" ${customTypeFromFeedRule(type) ? "" : "disabled"}>覆写</button>
      </div></td>
    </tr>`).join("") || '<tr><td colspan="4" class="empty">暂无匹配的订阅规则。</td></tr>');
}

function customTypeFromFeedRule(kind) {
  switch (ruleTypeKey(kind)) {
    case "domain": return "domain";
    case "domainsuffix": return "domain_suffix";
    case "domainkeyword": return "domain_keyword";
    case "ipcidr": return "ip_cidr";
    case "processname": return "process_name";
    default: return "";
  }
}

$("#feed-rule-list").onclick = (event) => {
  const toggle = event.target.closest("[data-feed-rule-toggle]");
  if (toggle) {
    const enabled = toggle.dataset.enable === "true";
    void perform(() => command("toggle-feed-rule", { id: toggle.dataset.feedRuleToggle, enabled }, enabled ? "订阅规则已恢复" : "订阅规则已停用"), toggle);
    return;
  }
  const override = event.target.closest("[data-feed-rule-override]");
  const row = feedRulesData?.rules?.find((rule) => rule.key === override?.dataset.feedRuleOverride);
  if (!row) return;
  const type = customTypeFromFeedRule(row.type);
  if (!type) return;
  const form = $("#custom-rule-form");
  form.elements.type.value = type;
  form.elements.type.dispatchEvent(new Event("change"));
  form.elements.value.value = row.key.slice(row.key.indexOf(",") + 1);
  form.elements.action.value = row.action;
  form.elements.target.value = form.elements.action.value === "proxy" ? row.target : "";
  renderRuleTarget();
  form.scrollIntoView({ block: "center" });
  form.elements.action.focus({ preventScroll: true });
};

bindFilters("#rule-filter", (filter) => { ruleFilter = filter; renderFeedRules(); });
$("#feed-rule-search").oninput = (event) => {
  delete event.target.dataset.exactKind;
  renderFeedRules();
};
const sitePresets = [
  ["google", "Google", "www.google.com"],
  ["chatgpt", "ChatGPT", "chatgpt.com"],
  ["openai", "OpenAI API", "api.openai.com"],
  ["gemini", "Gemini", "gemini.google.com"],
  ["claude", "Claude", "claude.ai"],
  ["github", "GitHub", "github.com"],
  ["youtube", "YouTube", "www.youtube.com"],
  ["netflix", "Netflix", "www.netflix.com"],
  ["disney", "Disney+", "www.disneyplus.com"],
].map(([id, name, host]) => ({ id, name, host }));
let siteIconSeq = 0;

function siteBrandGlyph(id) {
  switch (id) {
    case "google":
      return `<g fill="none" stroke-width="3.2">
        <path stroke="#34A853" d="M14.201 13.063 A6.6 6.6 0 0 1 4.333 13.667"/>
        <path stroke="#FBBC05" d="M4.333 13.667 A6.6 6.6 0 0 1 3.119 6.004"/>
        <path stroke="#EA4335" d="M3.119 6.004 A6.6 6.6 0 0 1 13.748 4.415"/>
        <path stroke="currentColor" d="M15.6 9 A6.6 6.6 0 0 1 13.905 13.416"/>
      </g><rect x="9" y="7.6" width="8.2" height="3.1"/>`;
    case "chatgpt":
      return `<g transform="translate(9 9)" fill="none" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round">
        ${[0, 60, 120, 180, 240, 300].map((angle) => `<path transform="rotate(${angle})"
          d="M0.3 -3.1 L-2.7 -1.5 V-4.8 Q-1.5 -10.3 4.1 -6.9 Q5.1 -6.2 5.3 -4.4"/>`).join("")}
      </g>`;
    case "openai":
      return `<g fill="none" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round">
        <polygon points="9,0.9 16.3,5.1 16.3,12.9 9,17.1 1.7,12.9 1.7,5.1"/>
        <path d="M5.3 6.4 L8 9 L5.3 11.6 M9.7 11.6 H12.8"/>
      </g>`;
    case "gemini": {
      const gradientId = `site-gemini-grad-${++siteIconSeq}`;
      return `<defs><linearGradient id="${gradientId}" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="18" y2="18">
        <stop offset="0" stop-color="currentColor"/>
        <stop offset="1" stop-color="#9B72CB"/>
      </linearGradient></defs>
      <path fill="url(#${gradientId})" d="M9 0.2 Q10.6 7.4 17.8 9 Q10.6 10.6 9 17.8 Q7.4 10.6 0.2 9 Q7.4 7.4 9 0.2 Z"/>`;
    }
    case "claude":
      return `<g transform="translate(9 9)" fill="none" stroke="currentColor" stroke-linecap="round">
        ${[8, 6.7, 8.2, 7.4, 8.1, 7, 8, 7.6, 6.7, 8.2].map((length, index) => `<path
          transform="rotate(${index * 36 - 14})" stroke-width="${index % 3 === 0 ? 1.9 : 1.45}"
          d="M-0.7 0.2 L${length} 0"/>`).join("")}
      </g>`;
    case "github":
      return `<path d="M2.9 6.4 Q2.1 4.4 2.9 2 Q4.4 1.8 6.5 3.4 Q9 2.8 11.5 3.4 Q13.9 1.8 15.1 2 Q15.9 4.5 15.1 6.4
        C18.1 10.1 15 12.4 11.5 12.6 Q12.6 13.5 12.6 15.1 V17 H5.9 V15.7 C3.4 16.7 2.6 15.3 1.8 13.9
        Q1.3 13 0.6 12.7 C1.7 11.9 2.7 13.4 4 14 Q4.7 14.5 6 14.2 Q6.2 13.3 6.5 12.6 C2.6 12.3 0.4 9.5 2.9 6.4 Z"/>`;
    case "youtube":
      return `<rect x="0" y="3" width="18" height="12" rx="3.2"/>
        <polygon points="7,6 12.8,9 7,12" fill="white"/>`;
    case "netflix":
      return `<g fill="#B20710">
        <rect x="4.2" y="0.8" width="3.4" height="16.4"/>
        <rect x="10.4" y="0.8" width="3.4" height="16.4"/>
      </g><polygon points="4.2,0.8 7.8,0.8 13.8,17.2 10.1,16.8"/>`;
    case "disney":
      return `<g fill="none" stroke="currentColor" stroke-width="1.35" stroke-linecap="round" stroke-linejoin="round">
        <path stroke-opacity="0.8" d="M1.2 9 C4.9 2.5 12.6 1.6 16.1 8.5"/>
        <path d="M10.1 12.1 H17.1 M13.6 8.6 V15.6 M1.6 13 Q5.9 9.3 7.1 11.7 Q9.1 14.4 3.4 16.1 M3.6 11.4 L3.2 16.5"/>
      </g>`;
    default:
      return `<g fill="none" stroke="currentColor" stroke-width="1.35" stroke-linecap="round">
        <circle cx="9" cy="9" r="7.2"/>
        <ellipse cx="9" cy="9" rx="3.3" ry="7.2"/>
        <path d="M1.8 9 H16.2"/>
      </g>`;
  }
}

function siteBrandIcon(id, size) {
  return `<span class="site-icon${size === "sm" ? " site-icon-sm" : ""}" data-site="${escape(id)}" aria-hidden="true">
    <svg class="site-glyph" viewBox="0 0 18 18" fill="currentColor">${siteBrandGlyph(id)}</svg>
  </span>`;
}

// Keep icon markup stable across probe renders so unchanged cards retain their controls.
const siteProbeIcons = new Map(sitePresets.map(({ id }) => [id, siteBrandIcon(id)]));
const siteRouteActions = new Set([
  "engine", "fallback", "run", "mode", "select", "xray-select", "xray-group-select", "mihomo-select", "active-feed",
  "subscribe", "sync", "import-flyx", "import-mihomo", "import-singbox", "import-xray", "delete-feed",
  "save-profile", "delete-profile", "rules", "recommend", "import-feed-rules", "quit",
  "custom-rules", "rule-fallback", "custom-rules-import", "allow-lan", "relaunch-admin", "backup-import",
  "feed-filter", "toggle-feed-rule", "interrupt-on-switch", "feed-dns",
]);
const siteResults = new Map();
let siteScope;
let siteVisible = false;
let siteMutating = false;
let siteRequest;
let siteExit;
let siteIPVisible = false;
let siteError = "";
let siteGridMarkup;
let domainTraceRequest;
let domainTraceResult;
let domainTraceError = "";
let liveRequest;
let liveData;
let liveError = "";
let livePaused = false;
let livePointerInspecting = false;
let liveDisplayedData;
let liveFilter = "all";
let liveRowsMarkup;
const liveTable = $("#live-table");

const matrixSites = all("#matrix-table [data-site-header]").map((header) => {
  const id = header.dataset.siteHeader;
  const label = escape(header.textContent);
  header.innerHTML = `<span class="matrix-site-head">${siteBrandIcon(id, "sm")}<span>${label}</span></span>`;
  return id;
});
const matrixLimit = 8;
const matrixExcludedTypes = new Set(["", "direct", "reject", "reject-drop", "block", "dns", "pass", "compatible",
  "selector", "urltest", "url-test", "load-balance", "loadbalance", "fallback", "relay"]);
let matrixView = false;
let matrixScope;
let matrixSelection;
let matrixRequest;
let matrixResult;
let matrixError = "";
let matrixNodeMarkup;
let matrixResultMarkup;

function canMeasureBandwidth(id) {
  if (config.engine === "xray") return canTestNode(id);
  if (!clashEngine()) return true;
  const proxy = clashProxies[id];
  return !!proxy && !proxy.all?.length && !/^(DIRECT$|REJECT|BLOCK$|直连$|全球直连$|拒绝$|广告拦截$)/i.test(id.trim()) &&
    !matrixExcludedTypes.has((proxy.type || "").toLowerCase());
}

function matrixNodes() {
  if (!config) return [];
  if (!clashEngine()) return nodeRows();
  return Object.entries(clashProxies)
    .filter(([id]) => canMeasureBandwidth(id))
    .map(([id, proxy]) => ({ id, name: id, protocol: proxy.type }));
}

function stopMatrix() {
  matrixRequest?.abort();
  matrixRequest = undefined;
}

function syncMatrixPage() {
  const scope = config && JSON.stringify([nodeScope(), config.engine === "https" ? nodeRows() : undefined]);
  if (matrixScope !== scope) {
    stopMatrix();
    matrixScope = scope;
    matrixSelection = matrixResult = undefined;
    matrixError = "";
  }
  if (tab !== "site-probes" || document.hidden || exiting || !matrixView) {
    stopMatrix();
    return;
  }
  renderMatrix();
}

function renderMatrix() {
  const nodes = matrixNodes();
  if (!matrixSelection && nodes.length) matrixSelection = new Set(nodes.slice(0, 5).map(({ id }) => id));
  const chosen = matrixSelection || new Set();
  const validIDs = new Set(nodes.map(({ id }) => id));
  for (const id of chosen) {
    if (!validIDs.has(id)) chosen.delete(id);
  }
  const running = Boolean(matrixRequest);
  $("#matrix-run").textContent = running ? "停止对比" : "开始横向对比";
  $("#matrix-run").disabled = !running && (!chosen.size || isSwitching());
  $("#matrix-first").disabled = !nodes.length || running;
  $("#matrix-clear").disabled = !chosen.size || running;
  $("#matrix-count").textContent = running ? `正在对比 ${chosen.size} 个节点…` : `已选 ${chosen.size} / ${matrixLimit}`;
  $("#matrix-error").textContent = matrixError;
  $("#matrix-error").hidden = !matrixError;
  const markup = nodes.map(({ id, name, protocol }) => {
    const title = [name, protocol].filter(Boolean).join(" · ");
    return `<label title="${escape(title)}">
      <input type="checkbox" data-matrix-node="${escape(id)}" value="${escape(id)}">
      <span>${flagMarkup(name)}</span>
    </label>`;
  }).join("") || '<p class="small">暂无可对比的真实节点。</p>';
  if (matrixNodeMarkup !== markup) {
    replaceMarkup($("#matrix-nodes"), markup);
    matrixNodeMarkup = markup;
  }
  for (const control of all("#matrix-nodes input")) {
    control.checked = chosen.has(control.value);
    control.disabled = running || chosen.size >= matrixLimit && !control.checked;
  }
  renderMatrixResults();
}

function matrixSiteCell(site) {
  if (!site) return "<td>—</td>";
  const state = ["ok", "restricted", "error"].includes(site.state) ? site.state : "error";
  const label = state === "error" ? "失败" : site.reason;
  const details = [site.reason, site.status_code && `HTTP ${site.status_code}`].filter(Boolean).join(" · ");
  return `<td title="${escape(details)}"><span class="badge probe-state" data-state="${state}">${escape(label)}</span>
    ${site.latency_ms ? `<small>${escape(site.latency_ms)} ms</small>` : ""}</td>`;
}

function matrixPolicy() {
  if (xrayPolicyActive()) return mainPolicyGroup(groupEntries());
  if (!clashEngine() || !matrixResult) return "";
  if (config.engine === "mihomo" && config.mode === "global" && isSelector(clashProxies.GLOBAL)) return "GLOBAL";
  return matrixResult.group === "GLOBAL" ? "" : matrixResult.group || "";
}

function renderMatrixResults() {
  const rows = matrixResult?.results || [];
  const scope = config && nodeScope();
  const group = matrixPolicy();
  const policy = policyProxies()[group];
  const current = group ? policyMemberId(resolvePolicy(group).target) : (config ? currentNodeId() : "");
  $("#matrix-table").hidden = !rows.length;
  const markup = rows.map((row) => {
    const subtitle = [row.protocol, row.delay_ms && `${row.delay_ms} ms`, row.error].filter(Boolean).join(" · ");
    let action = "—";
    if (row.id && row.id === current) {
      action = badge("✓ 当前", "active");
    } else if (row.id) {
      const member = isSelector(policy) && policy.all.some((name) => policyMemberId(name) === row.id);
      const available = !isSwitching() && (clashEngine() ? member : !group || member);
      action = available ? button("设为当前", "matrix-select", row.id, "quiet")
        : '<span class="small" title="可切换主策略组中的真实节点">不可切换</span>';
    }
    const speedable = row.id && canMeasureBandwidth(row.id);
    return `<tr><th scope="row">${flagMarkup(row.name)}${subtitle ? `<small>${escape(subtitle)}</small>` : ""}
      ${speedable ? bandwidthMarkup(scope, row.id) : ""}</th>
      <td>${row.region ? flagMarkup(row.region, { code: true }) : "—"}</td>${matrixSites.map((id) => matrixSiteCell(row.sites?.[id])).join("")}
      <td><div class="matrix-row-actions">${action}${speedable ? bandwidthButton(scope, row.id, undefined, row.name) : ""}</div></td></tr>`;
  }).join("");
  if (markup !== matrixResultMarkup) {
    replaceMarkup($("#matrix-results"), markup);
    matrixResultMarkup = markup;
  }
}

$("#probe-views").onclick = (event) => {
  const control = event.target.closest("button[aria-controls]");
  if (!control) return;
  matrixView = control.getAttribute("aria-controls") === "node-matrix-view";
  $("#current-probe-view").hidden = matrixView;
  $("#node-matrix-view").hidden = !matrixView;
  all("#probe-views button").forEach((button) => button.setAttribute("aria-pressed", String(button === control)));
  syncSitePage();
};
$("#matrix-nodes").onchange = (event) => {
  const control = event.target;
  if (!matrixSelection || control.type !== "checkbox") return;
  if (control.checked && matrixSelection.size < matrixLimit) matrixSelection.add(control.value);
  else matrixSelection.delete(control.value);
  renderMatrix();
};
$("#matrix-first").onclick = () => {
  matrixSelection = new Set(matrixNodes().slice(0, matrixLimit).map(({ id }) => id));
  renderMatrix();
};
$("#matrix-clear").onclick = () => {
  matrixSelection = new Set();
  renderMatrix();
};
$("#matrix-run").onclick = async () => {
  if (matrixRequest) {
    stopMatrix();
    renderMatrix();
    return;
  }
  if (!matrixSelection?.size) return;
  const request = new AbortController();
  matrixRequest = request;
  matrixResult = undefined;
  matrixError = "";
  renderMatrix();
  try {
    const result = await api("node-matrix", { nodes: [...matrixSelection] }, request.signal);
    if (matrixRequest === request) matrixResult = result;
  } catch (err) {
    if (matrixRequest === request) matrixError = err.message || "对比失败";
  } finally {
    if (matrixRequest === request) {
      matrixRequest = undefined;
      renderMatrix();
    }
  }
};
$("#matrix-results").onclick = (event) => {
  const control = event.target.closest("button[data-action='matrix-select']");
  const id = control?.dataset.id;
  if (!id || matrixResult?.engine !== config.engine) return;
  if (clashEngine()) {
    const group = matrixPolicy();
    if (!clashProxies[group]?.all?.includes(id)) return;
    perform(async () => {
      await api("mihomo-select", { group, name: id, feed_id: activeNodeFeedId() });
      if (clashProxies[group]) clashProxies[group].now = id;
      clashProxyRevision = -1;
      await refresh();
      notify("已切换节点");
    }, control);
  } else if (xrayPolicyActive()) {
    const group = matrixPolicy();
    const name = xrayProxies[group]?.all.find((member) => policyMemberId(member) === id);
    if (name) perform(() => command("xray-group-select", { group, name, feed_id: activeNodeFeedId() }, "已切换节点"), control);
  } else {
    const action = config.engine === "xray" ? "xray-select" : "select";
    perform(() => command(action, { id, feed_id: activeNodeFeedId() }, "已切换节点"), control);
  }
};

function isSiteSwitching() {
  return siteMutating || (!!status && (isSwitching() || status.site_changing));
}

function canProbeSites() {
  return !!status?.running && !isSiteSwitching() && !exiting;
}

function syncSitePage() {
  syncMatrixPage();
  const visible = tab === "site-probes" && !matrixView && !document.hidden && !exiting;
  const switching = !!isSiteSwitching();
  const scope = JSON.stringify([config?.engine, config?.mode, config?.active, xrayActive,
    config?.active_feed_id, status?.site_revision, status?.running, switching]);
  const changed = scope !== siteScope;
  if (changed || !visible) {
    domainTraceRequest?.abort();
    domainTraceRequest = undefined;
    siteRequest?.controller.abort();
    liveRequest?.abort();
    siteRequest = liveRequest = undefined;
    livePointerInspecting = false;
    liveDisplayedData = undefined;
    if (siteIPVisible) {
      siteIPVisible = false;
      renderSiteExit();
    }
  }
  if (changed) {
    siteScope = scope;
    siteResults.clear();
    siteExit = undefined;
    siteError = liveError = "";
    liveData = undefined;
    domainTraceResult = undefined;
    domainTraceError = "";
    if (config?.engine !== "https") liveFilter = "all";
  }
  const opened = visible && !siteVisible;
  siteVisible = visible;
  if (!visible) return;
  renderSiteProbes();
  renderDomainTrace();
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
    : "";
  renderSiteExit();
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
    const label = busy ? "检测中" : { ok: "可用", restricted: "受限", error: "失败", idle: "未检测" }[state];
    const reason = !busy && (state === "error" || state === "restricted") ? result?.reason : "";
    const latency = latencyDisplay(result && { ...result, error: result.state === "error" && !result.status_code ? result.reason : "" }, busy);
    const showLatency = !busy && !!result && !["timeout", "failed"].includes(latency.speed);
    const routeText = siteRouteText(result);
    const routeMode = siteRouteMode(result);
    const routeDetail = result?.attribution === "inferred" ? "规则推断" : result?.attribution === "local" ? "本地规则" : "";
    return `<article class="surface probe-card" data-custom="${isCustom}">
      <header>
        <div class="probe-site">
          ${siteProbeIcons.get(target.id) ?? siteBrandIcon(target.id)}
          <div class="probe-site-meta">
            <h2>${isCustom ? "自定义站点" : escape(target.name)}</h2>
            <p class="small">${escape(result?.host || target.host)}</p>
          </div>
        </div>
        <span class="badge probe-state" data-state="${state}">${label}</span>
      </header>
      <div class="probe-route">
        ${reason ? `<p class="small request-reason" title="${escape(reason)}">${escape(reason)}</p>` : ""}
        <div><span class="small">出口节点</span><strong class="route-exit" data-route="${routeMode}">${escape(result?.exit_node || "—")}</strong></div>
        ${routeText || routeDetail ? `<p class="small">${escape([routeDetail, routeText].filter(Boolean).join(" · "))}</p>` : ""}
        ${result?.source ? `<p class="small">${escape(result.source)}</p>` : ""}
      </div>
      <footer><div class="label-line">
        ${showLatency ? `<span class="badge latency" data-speed="${latency.speed}" title="${escape(latency.title)}">${escape(latency.value)}</span>` : ""}
        ${result?.status_code ? badge("HTTP " + result.status_code) : ""}</div>
        <div class="actions">
          ${quickRouteSelect(result?.host || target.host, target.id)}
          <button type="button" class="quiet" data-action="probe-trace" data-id="${escape(result?.host || target.host)}" ${isSiteSwitching() ? "disabled" : ""}>链路追踪</button>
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

function renderSiteExit() {
  const ip = siteExit?.ip || "";
  $("#probe-exit").hidden = !siteExit;
  const region = siteExit?.region ? flaggedName(siteExit.region, true) : "";
  $("#probe-exit-details").textContent = [region, siteExit?.city, siteExit?.isp, siteExit?.asn].filter(Boolean).join(" · ");
  $("#probe-exit-controls").hidden = !ip;
  const parts = ip.split(ip.includes(":") ? ":" : ".");
  const masked = ip.includes(":") ? parts.slice(0, 2).filter(Boolean).concat("••••").join(":")
    : parts.slice(0, 2).concat("•••", "•••").join(".");
  $("#probe-exit-ip").textContent = ip ? (siteIPVisible ? ip : masked) : "";
  $("#probe-exit-toggle").textContent = siteIPVisible ? "隐藏 IP" : "显示 IP";
}

function quickRuleForHost(host) {
  const value = host?.trim().toLowerCase().replace(/\.$/, "");
  if (!value) return;
  if (value.includes(":")) {
    const address = value.replace(/^\[(.*)\]$/, "$1");
    if (!/^[0-9a-f:.]+$/.test(address)) return;
    try {
      const ip = new URL(`http://[${address}]`).hostname;
      return { type: "ip_cidr", value: ip.slice(1, -1) + "/128" };
    } catch {
      return;
    }
  }
  if (/^(?:0|[1-9]\d{0,2})(?:\.(?:0|[1-9]\d{0,2})){3}$/.test(value) &&
      value.split(".").every((part) => Number(part) <= 255)) {
    return { type: "ip_cidr", value: value + "/32" };
  }
  if (value.length <= 253 && value.split(".").every((part) =>
    /^[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?$/.test(part))) {
    return { type: "domain_suffix", value };
  }
}

$("#auto-failover").onchange = (event) => {
  const control = event.currentTarget;
  const enabled = control.checked;
  control.checked = !!config.auto_failover;
  void perform(() => command("auto-failover", { enabled }, enabled ? "已开启断线自动切换" : "已关闭断线自动切换"), control);
};

function quickRouteSelect(host, id, process) {
  const byHost = quickRuleForHost(host);
  if (!byHost && !process) return "";
  const hostOptions = byHost ? `
    <option value="proxy">改走代理</option>
    <option value="direct">改直连</option>
    <option value="reject">拒绝</option>` : "";
  return `<select class="quick-route" data-rule-host="${escape(host)}" data-id="${escape(id)}"
      data-rule-process="${escape(process)}" aria-label="${escape(host || process)} 的快速分流"${isSiteSwitching() ? " disabled" : ""}>
    <option value="">快速分流</option>
    ${process ? `${hostOptions ? `<optgroup label="按域名">${hostOptions}</optgroup>` : ""}
      <optgroup label="按进程 · ${escape(process)}">
        <option value="process-proxy">进程走代理</option>
        <option value="process-direct">进程直连</option>
        <option value="process-reject">进程拒绝</option>
      </optgroup>` : hostOptions}
  </select>`;
}

async function closeMatchingConnections(ids) {
  if (!ids.size || !status.running || !clashEngine() || isSwitching()) return true;
  try {
    const { connections } = await api("connections", undefined, AbortSignal.timeout(1500));
    const results = await Promise.allSettled((connections || []).filter((row) => ids.has(row.id))
      .map(({ id }) => api("connections-close", { id })));
    return results.every(({ status }) => status === "fulfilled");
  } catch {
    return false;
  }
}

async function changeQuickRule(event) {
  const control = event.target;
  const host = control.dataset.ruleHost;
  const process = control.dataset.ruleProcess;
  const byProcess = control.value.startsWith("process-");
  const action = byProcess ? control.value.slice("process-".length) : control.value;
  if (!["proxy", "direct", "reject"].includes(action)) return;
  control.value = "";
  if (byProcess && (!process || !clashEngine())) return;
  const rule = byProcess ? { type: "process_name", value: process } : quickRuleForHost(host);
  if (!rule || pending || isSiteSwitching()) return;
  await perform(async () => {
    const ids = new Set();
    if (canProbeSites() && clashEngine()) {
      // Capture old connections before the update so new connections keep their fresh routing.
      const before = await api("connections", undefined, AbortSignal.timeout(1500)).catch(() => liveData);
      for (const row of before?.connections || []) {
        if (row.id && (byProcess ? row.process === process : quickRuleForHost(row.host)?.value === rule.value)) ids.add(row.id);
      }
    }
    const matches = (entry) => {
      if (entry.type !== rule.type) return false;
      if (entry.value === rule.value) return true;
      if (rule.type !== "ip_cidr") return false;
      const [address, prefix] = entry.value.split("/");
      const normalized = quickRuleForHost(address);
      return normalized?.type === "ip_cidr" && prefix === normalized.value.split("/")[1] && normalized.value === rule.value;
    };
    const current = customRules();
    const existing = current.find(matches);
    await saveCustomRules([{ ...existing, ...rule, action, enabled: true }, ...current.filter((entry) => !matches(entry))]);
    const closed = await closeMatchingConnections(ids);
    const applied = config.mode === "rule" ? "分流规则已生效" : "已保存，切换至规则分流后生效";
    notify(closed ? applied : applied + "，部分旧连接未能断开", !closed);
  }, control);
  if (livePaused) void pollSiteConnections(true);
}

function siteRouteMode(row) {
  return ["proxy", "direct", "reject"].includes(row?.route_mode) ? row.route_mode : "";
}

function siteRouteText(row) {
  const chain = row?.chain?.length > 1 ? row.chain.join(" → ") : "";
  return [chain, row?.rule].filter(Boolean).join(" · ");
}

function ruleTypeKey(type) {
  return (type || "").toLowerCase().replace(/[^a-z]/g, "");
}

function connectionRuleMarkup(row) {
  const label = escape(row.rule || "—");
  const source = row.attribution === "inferred" ? "规则推断" : row.attribution === "live" || row.attribution === "local" ? "已命中" : "";
  const provenance = source ? `<small class="small">${source}</small>` : "";
  const customExists = row.rule_id && customRules().some((rule) => rule.enabled && rule.id === row.rule_id &&
    ruleTypeKey(rule.type) === ruleTypeKey(row.rule_type) && rule.value === row.rule_value);
  const feedAvailable = row.rule_feed_id && row.rule_feed_id === activeNodeFeedId();
  const canLocate = row.rule_type && row.rule_value && (row.rule_layer === "custom" ? customExists : feedAvailable);
  const rule = canLocate
    ? `<button type="button" class="quiet" data-locate-rule data-kind="${escape(row.rule_type)}"
        data-value="${escape(row.rule_value)}" data-id="${escape(row.rule_id)}" title="定位规则">${label}</button>`
    : `<span class="live-rule-text">${label}</span>`;
  return `<div class="live-rule">${rule}${provenance}</div>`;
}

function locateConnectionRule(button) {
  const { kind, value, id } = button.dataset;
  activate("rules");
  const row = id && $(`[data-custom-rule-id="${CSS.escape(id)}"]`);
  if (row) {
    row.tabIndex = -1;
    row.focus({ preventScroll: true });
    row.scrollIntoView({ block: "center" });
    return;
  }
  const search = $("#feed-rule-search");
  ruleFilter = "all";
  for (const control of all("#rule-filter button")) {
    control.setAttribute("aria-pressed", String(control.dataset.filter === "all"));
  }
  search.value = value;
  search.dataset.exactKind = kind;
  renderFeedRules();
  search.focus({ preventScroll: true });
  search.scrollIntoView({ block: "center" });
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
    if (allSites) {
      siteIPVisible = false;
      siteExit = result.exit || (result.region ? { region: result.region } : undefined);
    }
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

const traceStages = [
  ["dns", "① DNS 解析"],
  ["rule", "② 规则匹配"],
  ["route", "③ 策略链"],
  ["handshake", "④ 握手状态"],
];
const traceStatuses = { ok: "成功", warn: "有警告", error: "失败", reject: "已拦截", restricted: "访问受限", skipped: "已跳过" };
const traceLayers = { custom: "自定义规则", feed: "订阅规则", bypass: "绕过", fallback: "兜底", mode: "分流模式" };

function renderDomainTrace() {
  const result = domainTraceResult;
  const busy = !!domainTraceRequest;
  const submit = $("#domain-trace-submit");
  submit.disabled = !config || isSiteSwitching() || busy;
  submit.textContent = busy ? "诊断中…" : "开始诊断";
  const summary = $("#domain-trace-summary");
  $("#domain-trace-copy").hidden = busy || !["direct", "reject", "proxy"].includes(result?.rule?.action);
  const failure = traceStages.find(([key]) => key === result?.failed_stage)?.[1];
  summary.textContent = busy ? "正在检查链路…" : result
    ? [result.domain, engines[result.engine], modes[result.mode], `${result.total_ms} ms`, failure && `停在${failure.slice(2)}`].filter(Boolean).join(" · ")
    : "";
  const error = $("#domain-trace-error");
  error.textContent = domainTraceError;
  error.hidden = !domainTraceError;
  const pipeline = $("#domain-trace-pipeline");
  pipeline.hidden = !result;
  if (!result) {
    pipeline.innerHTML = "";
    return;
  }
  const chain = (result.route.chain || []).map((name) => badge(name)).join('<span class="trace-arrow" aria-hidden="true">→</span>');
  const details = {
    dns: `<div class="label-line">${(result.dns.ips || []).map((ip) => badge(ip)).join("")}</div>`,
    rule: `<p>${escape(result.rule.rule)}</p><div class="label-line">${[
      traceLayers[result.rule.layer], { proxy: "代理", direct: "直连", reject: "拒绝" }[result.rule.action],
      result.rule.estimated && "依据配置推算",
    ].filter(Boolean).map((label) => badge(label)).join("")}</div>${result.rule.target ? `<p class="small">目标 ${escape(result.rule.target)}</p>` : ""}`,
    route: `<div class="label-line">${chain}</div>${result.route.protocol ? `<p class="small">出口协议 ${escape(result.route.protocol)}</p>` : ""}${result.route.estimated ? '<p class="small">依据配置和可用策略组状态推算</p>' : ""}`,
    handshake: `${result.handshake.http_status ? badge(`HTTP ${result.handshake.http_status}`) : ""}${
      result.handshake.stage_detail ? `<p>${escape(result.handshake.stage_detail)}</p>` : ""}`,
  };
  pipeline.innerHTML = traceStages.map(([key, title]) => {
    const stage = result[key];
    const state = stage.status || "skipped";
    const timing = ["dns", "handshake"].includes(key) && state !== "skipped" ? `${stage.latency_ms} ms` : "";
    return `<li data-trace-state="${escape(state)}">
      <div class="trace-stage-heading"><strong>${title}</strong><span class="trace-stage-status">${traceStatuses[state] || "已跳过"}</span></div>
      ${timing ? `<small class="trace-time">${timing}</small>` : ""}
      ${details[key]}
      ${stage.warning || stage.error ? `<p class="trace-reason">${escape(stage.warning || stage.error)}</p>` : ""}
    </li>`;
  }).join("");
}

async function traceDomain(target, scroll = false) {
  if (!target || !config || isSiteSwitching() || exiting) return;
  domainTraceRequest?.abort();
  const request = new AbortController();
  domainTraceRequest = request;
  domainTraceResult = undefined;
  domainTraceError = "";
  $("#domain-trace-target").value = target;
  if (scroll) $("#domain-trace").scrollIntoView({ block: "nearest" });
  renderDomainTrace();
  try {
    const result = await api("domain-trace", { target }, request.signal);
    if (domainTraceRequest === request) domainTraceResult = result;
  } catch (err) {
    if (domainTraceRequest === request) domainTraceError = err.message || "域名诊断失败";
  } finally {
    if (domainTraceRequest === request) {
      domainTraceRequest = undefined;
      renderDomainTrace();
    }
  }
}

$("#domain-trace-copy").onclick = (event) => {
  const result = domainTraceResult;
  if (!result?.rule?.action || domainTraceRequest) return;
  void perform(async () => {
    const { domain, engine, mode, rule } = result;
    await navigator.clipboard.writeText(JSON.stringify({
      type: "flyx-routing-v1", domain, engine, mode, action: rule.action, estimated: !!rule.estimated,
    }));
    notify("已复制分流摘要，可粘贴到面板的分流预演");
  }, event.currentTarget);
};
$("#domain-trace-form").onsubmit = (event) => {
  event.preventDefault();
  void traceDomain($("#domain-trace-target").value.trim());
};
$("#domain-trace-presets").onclick = (event) => {
  const preset = event.target.closest("[data-domain]");
  if (preset) void traceDomain(preset.dataset.domain);
};

function renderSiteConnections(force = false) {
  const canProbe = canProbeSites();
  const recent = config?.engine === "https";
  const live = canProbe && clashEngine();
  const focused = document.activeElement;
  const inspecting = livePointerInspecting || liveTable.contains(focused) && focused.matches("select, :focus-visible");
  if (!inspecting || !liveDisplayedData || force) liveDisplayedData = liveData;
  const data = liveDisplayedData;
  const rows = live ? data?.connections || [] : recent ? data?.recent || [] : [];
  const summary = $("#live-summary");
  const refreshState = livePaused ? "刷新已暂停" : inspecting ? "查看时固定列表" : "自动刷新";
  if (live) {
    summary.textContent = `${rows.length < 100 ? `${rows.length} 条` : "最新 100 条"}活跃连接 · ${refreshState}`;
  } else if (recent) {
    summary.textContent = `${rows.length} 条近期请求 · ${refreshState}`;
  } else if (canProbe) {
    const context = [modes[config.mode], data?.active_node && ("当前出口 · " + flaggedName(data.active_node)), data?.source];
    summary.textContent = context.filter(Boolean).join(" · ");
  } else {
    summary.textContent = isSiteSwitching() ? "代理配置切换中" : "代理未启动";
  }
  $("#live-pause").disabled = !live && !recent;
  $("#live-pause").setAttribute("aria-pressed", String(livePaused));
  $("#live-pause").textContent = livePaused ? "继续刷新" : "暂停刷新";
  $("#live-refresh").disabled = !config || !!liveRequest || isSiteSwitching();
  $("#live-close-all").hidden = !live;
  $("#live-close-all").disabled = !live;
  $("#flush-dns").hidden = !live;
  const note = $("#live-note");
  note.textContent = liveError || (!recent && !live && canProbe ? "当前内核暂未提供逐条连接记录。" : "");
  note.hidden = !note.textContent;
  const showTable = live || recent;
  liveTable.hidden = !showTable;
  $("#live-search").disabled = !showTable;
  $("#live-filter").hidden = !recent;
  const failed = recent ? rows.filter((row) => row.error).length : 0;
  const counts = { all: rows.length, connected: rows.length - failed, failed };
  const labels = { all: "全部", connected: "已建立", failed: "失败" };
  for (const button of all("#live-filter button")) {
    const filter = button.dataset.filter;
    button.setAttribute("aria-pressed", String(filter === liveFilter));
    button.textContent = `${labels[filter]} ${counts[filter]}`;
  }
  const query = $("#live-search").value.trim().toLowerCase();
  const matches = rows.filter((row) =>
    (!recent || liveFilter === "all" || (liveFilter === "failed") === Boolean(row.error)) &&
    [row.host, row.process, row.rule, row.exit_node, row.error, ...(row.chain || [])].some((part) => part?.toLowerCase().includes(query)));
  const markup = matches.map((row) => `<tr>
    <td><strong>${escape(row.host || "—")}</strong>
      ${row.error ? `<p class="small request-reason" title="${escape(row.error)}">${escape(row.error)}</p>` : ""}
      ${row.process || row.destination_port || row.network ? `<p class="small">${escape([row.process, row.network, row.destination_port].filter(Boolean).join(" · "))}</p>` : ""}</td>
    <td>${connectionRuleMarkup(row)}</td>
    <td><strong class="route-exit" data-route="${siteRouteMode(row)}">${row.exit_node ? flagMarkup(row.exit_node) : "—"}</strong></td>
    <td>${escape(row.chain?.join(" → ") || "—")}</td>
    <td><div class="live-row-actions">${quickRouteSelect(row.host, row.id, live ? row.process : "")}
      ${live && row.id ? `<button type="button" class="quiet destructive" data-close-connection="${escape(row.id)}">断开</button>` : ""}
    </div><small class="compact-chain">${escape(row.chain?.join(" → ") || "—")}</small></td>
  </tr>`).join("") || `<tr><td colspan="5" class="empty">${query || recent && liveFilter !== "all" ? "暂无匹配的连接。" : liveRequest && !data ? "正在读取连接…" : "暂无连接记录。"}</td></tr>`;
  if (markup !== liveRowsMarkup) {
    liveRowsMarkup = markup;
    replaceMarkup($("#live-rows"), markup);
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
      renderSiteConnections(force);
    }
  }
}

$("#probe-all").onclick = () => runSiteProbe({}, sitePresets.map(({ id }) => id), true);
$("#probe-exit-toggle").onclick = () => {
  siteIPVisible = !siteIPVisible;
  renderSiteExit();
};
$("#probe-exit-copy").onclick = (event) => {
  const button = event.currentTarget;
  if (!siteExit?.ip) return;
  return perform(async () => {
    await navigator.clipboard.writeText(siteExit.ip);
    showCopied(button);
    notify("出口 IP 已复制");
  }, button);
};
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
  if (control.dataset.action === "probe-trace") {
    void traceDomain(control.dataset.id, true);
    return;
  }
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
$("#probe-grid").onchange = $("#live-rows").onchange = changeQuickRule;

function disconnectLive(id, button) {
  if (!canProbeSites() || !clashEngine()) return;
  return perform(async () => {
    try {
      await api("connections-close", { id });
      notify(id ? "连接已断开" : "全部连接已断开");
    } finally {
      liveRequest?.abort();
      liveRequest = undefined;
      await pollSiteConnections(true);
    }
  }, button);
}

$("#live-close-all").onclick = async (event) => {
  const button = event.currentTarget;
  if (await askConfirm({ title: "断开全部连接？", message: "当前连接将中断，应用可能会自动重新连接。", confirmLabel: "断开全部", danger: true })) {
    await disconnectLive("", button);
  }
};
$("#live-rows").onclick = (event) => {
  const rule = event.target.closest("[data-locate-rule]");
  if (rule) return locateConnectionRule(rule);
  const button = event.target.closest("[data-close-connection]");
  if (button) return disconnectLive(button.dataset.closeConnection, button);
};
$("#live-search").oninput = () => renderSiteConnections();
bindFilters("#live-filter", (filter) => {
  liveFilter = filter;
  renderSiteConnections();
});
liveTable.addEventListener("pointermove", (event) => {
  if (livePointerInspecting || !event.isTrusted || event.pointerType !== "mouse") return;
  livePointerInspecting = true;
  renderSiteConnections();
});
liveTable.addEventListener("pointerleave", () => {
  if (!livePointerInspecting) return;
  livePointerInspecting = false;
  renderSiteConnections();
});
liveTable.addEventListener("focusin", () => renderSiteConnections());
liveTable.addEventListener("focusout", () => queueMicrotask(() => {
  if (siteVisible) renderSiteConnections();
}));
$("#flush-dns").onclick = (event) => {
  if (!canProbeSites() || !clashEngine()) return;
  void perform(async () => notify(await api("flush-dns", {})), event.currentTarget);
};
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
refresh().then(() => {
  setTimeout(() => { if (!exiting) void silentStartupUpdateCheck(); }, 3000);
}).catch((err) => {
  $("#fault-box").hidden = false;
  $("#fault").textContent = err.message;
}).finally(() => {
  clearTimeout(bootTimeout);
  revealPage();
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
      lanIPs = next.lan_ips || [];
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
