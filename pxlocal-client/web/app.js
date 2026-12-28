"use strict";

import { chooseRuleTarget, ruleTargetDirectory } from "./rule-targets.js";
import { chooseNodeGroup, moveNodeFocus, nodePage, samePolicyLayout } from "./node-list.js";
import { bindLocalSettings } from "./local-settings.js";
import { bindSettingsSearch } from "./settings-search.js";
import { bindUpdates } from "./update-center.js";
import { bindHotkeys } from "./hotkeys.js";
import { bindLocalImport } from "./local-import.js";
import { downloadSubscription, subscriptionNotice } from "./subscription-transfer.js";
import { bindDiagnosticAddress, siteTraceOrigin } from "./diagnostic-address.js";
import { bindProfileEditor } from "./profile-editor.js";
import { bindDelaySettings } from "./delay-settings.js";
import { LatencyBatch } from "./latency-batch.js";
import {
  delayFailureState, delayMethod, duplicateNodeNumbers, escapeHTML as escape, flaggedName, formatDuration, flagLabelHTML,
  groupLabelHTML, mergeProbeUpdates, numberedName, sameNodeSource, statusPath,
} from "./popover.js";

const $ = (selector) => document.querySelector(selector);
const all = (selector) => [...document.querySelectorAll(selector)];
function setText(element, text) {
  if (element.textContent !== text) element.textContent = text;
}

function setPressed(control, pressed) {
  if (control.getAttribute("aria-pressed") !== String(pressed)) control.setAttribute("aria-pressed", String(pressed));
}

function setDisabled(control, disabled) {
  if (control.disabled !== disabled) control.disabled = disabled;
}

function setHidden(element, hidden) {
  if (element.hidden !== hidden) element.hidden = hidden;
}
const root = document.documentElement;
const desktop = window.chrome?.webview;
root.toggleAttribute("data-desktop", Boolean(desktop));
function revealPage() {
  root.dataset.themeReady = "1";
  document.body.classList.remove("is-booting");
}
const bootTimeout = setTimeout(revealPage, 800);
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
const appearanceChoices = all("#appearance-choices input");
let appearance = "system";
function setTheme(theme) {
  appearance = theme === "dark" || theme === "light" ? theme : "system";
  const color = appearance === "system" ? (systemTheme.matches ? "dark" : "light") : appearance;
  for (const option of appearanceChoices) option.checked = option.value === appearance;
  const name = color === "dark" ? "深色" : "浅色";
  setText($("#appearance-state"), appearance === "system" ? `跟随系统 · 当前为${name}` : `始终使用${name}主题`);
  if (root.dataset.theme === color) return;
  root.dataset.theme = color;
  $("#theme").setAttribute("aria-pressed", String(color === "dark"));
  $("#theme span").textContent = color === "dark" ? "浅色主题" : "深色主题";
  desktop?.postMessage(color);
}
// Apply the system theme now, then reveal the configured theme on the first state response.
setTheme();

let pendingNodeSearch = new URLSearchParams(location.search).get("view") === "nodes";
const token = location.hash.slice(1) || sessionStorage.getItem("pxlocal-token");
if (location.hash) {
  sessionStorage.setItem("pxlocal-token", token);
  history.replaceState(null, "", "/");
}
function chooseAppearance(theme, trigger) {
  if (pending || exiting || !config) {
    setTheme(appearance);
    return;
  }
  perform(async () => {
    try {
      await api("theme", { theme });
      config.theme = theme === "system" ? "" : theme;
      setTheme(config.theme);
    } catch (error) {
      setTheme(appearance);
      throw error;
    }
  }, trigger);
}
$("#theme").onclick = (e) => chooseAppearance(root.dataset.theme === "dark" ? "light" : "dark", e.currentTarget);
for (const option of appearanceChoices) option.onchange = () => {
  if (option.checked) chooseAppearance(option.value);
};
systemTheme.addEventListener("change", () => { if (appearance === "system") setTheme(); });

document.addEventListener("contextmenu", (e) => {
  if (!e.target.closest("input, textarea, code, .logs, #report-content")) e.preventDefault();
});

let config, status, isWindows, isMacOS, systemProxySupported, appVersion = "", appVariant = "";
let filteredNodes = {};
let engineOptions = {};
let lanIPs = [];
let tab = "overview";
const tabScroll = new Map();
let pending = false;
let actionVersion = 0;
let changingEngine = false;
let exiting = false;
let noticeTimer;
let logs = [];
const local = (port) => `127.0.0.1:${port}`;
const iconPaths = {
  alert: "m10.3 4.8-7.2 13A2 2 0 0 0 4.9 21h14.2a2 2 0 0 0 1.8-3.2l-7.2-13a2 2 0 0 0-3.4 0ZM12 9v4m0 4h.01",
  monitor: "M3 4h18v13H3zM8 21h8m-4-4v4",
  terminal: "M3 5h18v14H3z m4 4 3 3-3 3m6 0h4",
  startup: "M12 3v9m-5-6a8 8 0 1 0 10 0",
  search: "M17 10.5a6.5 6.5 0 1 1-13 0 6.5 6.5 0 1 1 13 0ZM16 16l5 5",
  edit: "M12 20h9M4 16 16 4a2.83 2.83 0 0 1 4 4L8 20l-5 1 1-5ZM14 6l4 4",
  toTop: "M5 4h14M12 20V8m-5 5 5-5 5 5",
  up: "M12 20V4m-6 6 6-6 6 6",
  down: "M12 4v16m-6-6 6 6 6-6",
  trash: "M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15M10 10v7m4-7v7",
};
const icon = (name) => `<svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="${iconPaths[name]}"/></svg>`;
const button = (label, action, id = "", css = "") =>
  `<button type="button" class="${css}" data-action="${action}" data-id="${escape(id)}">${label}</button>`;
const badge = (label, css = "") => `<span class="badge ${css}">${escape(label)}</span>`;
const engines = { https: "内置 HTTPS", mihomo: "Mihomo", singbox: "sing-box", xray: "Xray" };
const modes = { rule: "规则分流", global: "全局代理", direct: "全局直连" };
const statuses = { running: "本地代理运行中", stopped: "本地代理已停止", error: "代理异常", switching: "切换中…" };
const proxyToggles = all("[data-proxy-toggle]");

async function api(path, payload, signal, extraHeaders) {
  if (pending && siteRouteActions.has(path)) {
    siteMutating = true;
    syncSitePage();
  }
  const headers = { ...extraHeaders, "X-PxLocal-Token": token || "" };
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
  if (config && (config.engine !== data.config.engine || config.active_feed_id !== data.config.active_feed_id)) {
    resetNodeFilters();
    byNode = false;
    feedRulesRequest?.controller.abort();
    feedRulesRequest = null;
    feedRulesData = null;
    feedRulesKey = "";
    feedBrowser.reset();
  }
  if (config) {
    const known = new Set(config.feeds.map(({ id }) => id));
    if (!data.config.feeds.length || data.config.feeds.some(({ id }) => !known.has(id))) {
      $("#feed-search").value = "";
      $("#feed-order").value = "default";
      sourceFilter = "all";
      tabScroll.delete("subscriptions");
    }
    if (config.engine !== "https" && config.delay_test_url !== data.config.delay_test_url) {
      cancelNodeTests();
      latencies.delete(nodeScope);
    }
  }
  const sourceChanged = !config || !sameNodeSource(config, data.config);
  if (sourceChanged) {
    nodeScope++;
    tabScroll.delete("profiles");
    tabScroll.delete("site-probes");
    if ($("#node-groups-dialog").open) $("#node-groups-dialog").close();
  }
  config = data.config;
  const states = config.source_states || {};
  const source = Object.hasOwn(states, config.active_feed_id) ? states[config.active_feed_id] : null;
  favorites = new Set(source?.favorites?.[config.engine] || []);
  filteredNodes = data.filtered_nodes || {};
  engineOptions = data.engine_options || {};
  xrayNodes = data.xray_nodes || [];
  if (sourceChanged) {
    httpsNodes = config.engine === "https" ? (config.profiles || [])
      .filter(node => (node.feed || "") === activeNodeFeedId())
      .map(node => ({ ...node, protocol: node.protocol || "https" })) : [];
    nodeNumbers = duplicateNodeNumbers(config.engine === "xray" ? xrayNodes : httpsNodes);
  }
  xrayNodeIDs = new Set(xrayNodes.map(({ id }) => id));
  xrayActive = data.xray_active;
  xrayProxies = Object.assign(Object.create(null), data.xray_proxies);
  xrayMainGroup = data.xray_main_group || "";
  xrayGeoAssets = data.xray_geo_assets || {};
  clashPreview = Object.assign(Object.create(null), data.clash_proxies);
  status = data.status;
  profileEditor.render();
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
  settingsSearch.sync(isMacOS);
  void pollClash();
  if (tab === "rules") void pollFeedRules();
}

function setNodeSettings(open) {
  $("#node-settings").hidden = !open;
  $("#node-settings-toggle").setAttribute("aria-expanded", String(open));
}

const settingsSearch = bindSettingsSearch({
  available: () => ({
    windows: isWindows, desktop: isWindows || isMacOS, system: systemProxySupported, feed: !!config?.active_feed_id,
  }),
  conceal() {
    delaySettings.hide();
    resetBackupOption();
  },
  reveal(pane, selector) {
    if (pane === "sidebar") {
      if (usesCompactOptions()) setCompactOptions(true);
      return;
    }
    if (tab !== pane) activate(pane);
    if (pane === "profiles" && $(selector)?.closest("#node-settings")) setNodeSettings(true);
  },
});

// Only tab-to-tab navigation resumes a reading position. Deep links and
// recovery actions need to put their own controls in view.
function activate(name, fromTabs = false) {
  const main = $("main");
  const switching = tab !== name;
  if (switching) {
    const searching = tab === "settings" && !$("#settings-matches").hidden;
    tabScroll.set(tab, searching ? 0 : main.scrollTop);
  }
  if (usesCompactOptions()) setCompactOptions(false);
  if (tab === "overview" && name !== tab) {
    releaseTraffic();
    if (quickNodesDialog.open) quickNodesDialog.close();
  }
  if (tab === "subscriptions" && name !== tab) showSubscriptionLink(false);
  if (tab === "settings" && name !== tab) {
    settingsSearch.reset();
    delaySettings.hide();
    resetBackupOption();
  }
  if (tab === "rules" && name !== tab) {
    if (ruleCheckDialog.open) ruleCheckDialog.close();
    if ($("#rule-target-dialog").open) $("#rule-target-dialog").close();
  }
  tab = name;
  updates.setTab(name);
  all("main > section").forEach((pane) => { pane.hidden = pane.id !== tab; });
  all("nav [role=tab]").forEach((control) => {
    control.setAttribute("aria-selected", String(control.dataset.tab === tab));
    control.tabIndex = control.dataset.tab === tab ? 0 : -1;
  });
  if (tab === "profiles" && config) renderNodes();
  if (tab === "logs" && config) pollLogs()?.catch(() => {});
  if (tab === "settings" && token) void loadCoreVersions();
  if (tab === "rules" && config) {
    renderCustomRules();
    renderFeedRules();
    void pollFeedRules();
  }
  if (config) pollClash();
  syncSitePage();
  if (switching || fromTabs) main.scrollTop = fromTabs && switching ? tabScroll.get(tab) ?? 0 : 0;
}

const tabs = ["overview", "profiles", "site-probes", "subscriptions", "rules", "logs", "settings"];
window.__flyxActivateTab = (name) => { if (tabs.includes(name)) activate(name); };
window.__flyxApplyTheme = (theme) => {
  if (config) config.theme = theme;
  setTheme(theme);
};

function focusNodeSearch() {
  if (!config || !root.dataset.themeReady || document.hidden) {
    pendingNodeSearch = true;
    return;
  }
  pendingNodeSearch = false;
  if (document.querySelector("dialog[open]:not(#quick-nodes-dialog)")) {
    notify("请先完成或取消当前操作，再搜索节点。");
    return;
  }
  resetNodeFilters();
  activate("profiles");
  $("main").scrollTop = 0;
  $("#node-search").focus();
}

desktop?.addEventListener?.("message", (event) => {
  if (event.data === "search-nodes") focusNodeSearch();
});
document.addEventListener("visibilitychange", () => {
  if (pendingNodeSearch && !document.hidden) focusNodeSearch();
});

function sameControl(from, to) {
  const keys = ["action", "id", "group", "member", "feedAuto", "setting", "ruleToggle", "ruleAction", "ruleTarget", "ruleMove", "ruleEdit", "ruleDelete", "feedRuleToggle", "feedRuleOverride",
    "ruleHost", "ruleProcess", "closeConnection", "matrixNode", "traceOrigin"];
  return (from.id && from.id === to.id) || keys.some((key) => from.dataset[key] !== undefined)
    && keys.every((key) => from.dataset[key] === to.dataset[key]);
}

function replaceMarkup(container, markup) {
  const focused = document.activeElement;
  container.innerHTML = markup;
  restoreFocus(container, focused);
}

function restoreFocus(container, focused) {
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
    activate(control.dataset.tab, control.matches("nav [role=tab]"));
    if (control.tagName === "A") $("#tab-overview").focus();
  };
});
const compactWindow = matchMedia("(max-width: 639px), (max-height: 459px)");
const narrowWindow = matchMedia("(max-width: 879px)");
const optionsToggle = $("#compact-options");
const sidebarControls = $("#sidebar-controls");
const sidebarChoices = all("#sidebar-choices input");
function usesCompactOptions() {
  return compactWindow.matches || document.body.classList.contains("rail-window");
}
function setCompactOptions(open) {
  optionsToggle.setAttribute("aria-expanded", String(open));
}
function updateNavLayout() {
  const preference = ["full", "rail"].includes(config?.sidebar) ? config.sidebar : "auto";
  const compact = compactWindow.matches;
  const rail = !compact && (preference === "rail" || (preference === "auto" && narrowWindow.matches));
  const focused = document.activeElement;
  const power = focused === $("#toggle") || focused === $("#rail-toggle");
  const inControls = sidebarControls.contains(focused) && !power;
  const wasOpen = optionsToggle.getAttribute("aria-expanded") === "true";
  setCompactOptions((compact || rail) && (inControls || wasOpen || (power && compact)));
  document.body.classList.toggle("compact-window", compact);
  document.body.classList.toggle("rail-window", rail);
  $("nav").setAttribute("aria-orientation", compact ? "horizontal" : "vertical");
  if (power) $(rail ? "#rail-toggle" : "#toggle").focus({ preventScroll: true });
  if (!compact && !rail && focused === optionsToggle) $("nav [aria-selected=true]").focus({ preventScroll: true });
  for (const option of sidebarChoices) option.checked = option.value === preference;
  const summary = preference === "auto" ? `跟随窗口 · 当前${rail ? "精简" : "展开"}` : "仅在本机生效";
  setText($("#sidebar-state"), compact ? "窗口较小，暂用顶部导航" : summary);
}
for (const option of sidebarChoices) option.onchange = () => {
  if (!option.checked) return;
  if (pending || exiting || !config) return updateNavLayout();
  const sidebar = option.value;
  perform(async () => {
    try {
      await api("sidebar", { sidebar });
      config.sidebar = sidebar === "auto" ? "" : sidebar;
    } finally {
      updateNavLayout();
    }
  });
};
function dismissRailOptions(event) {
  if (!document.body.classList.contains("rail-window") || optionsToggle.getAttribute("aria-expanded") !== "true" ||
      optionsToggle.contains(event.target) || sidebarControls.contains(event.target) || $("dialog[open]")) return;
  setCompactOptions(false);
}
document.addEventListener("pointerdown", dismissRailOptions);
document.addEventListener("focusin", dismissRailOptions);
optionsToggle.onclick = () => setCompactOptions(optionsToggle.getAttribute("aria-expanded") !== "true");
compactWindow.addEventListener("change", updateNavLayout);
narrowWindow.addEventListener("change", updateNavLayout);
updateNavLayout();
$("nav").onkeydown = (event) => navigateTabs(event, all("nav [role=tab]"),
  $("nav").getAttribute("aria-orientation"), (control) => activate(control.dataset.tab, true));

document.addEventListener("keydown", (event) => {
  if (event.defaultPrevented || event.isComposing || $("dialog[open]")) return;
  if (event.key === "Escape" && usesCompactOptions() && optionsToggle.getAttribute("aria-expanded") === "true") {
    event.preventDefault();
    setCompactOptions(false);
    optionsToggle.focus({ preventScroll: true });
    return;
  }
  const { altKey, ctrlKey, metaKey, shiftKey } = event;
  if (altKey && !ctrlKey && !metaKey && !shiftKey && /^Digit[1-7]$/.test(event.code)) {
    event.preventDefault();
    const control = all("nav [role=tab]")[Number(event.code.at(-1)) - 1];
    activate(control.dataset.tab, true);
    control.focus();
    return;
  }
  if (!config || altKey || shiftKey) return;
  const key = event.key.toLowerCase();
  const editable = event.target.closest?.("input, textarea, select, [contenteditable]");
  if ((ctrlKey || metaKey) && key === "," && !editable) {
    event.preventDefault();
    if (tab !== "settings") activate("settings");
    settingsSearch.focus();
    return;
  }
  if (((ctrlKey || metaKey) && key === "k") || (!ctrlKey && !metaKey && key === "/" && !editable)) {
    if (tab === "settings") {
      event.preventDefault();
      settingsSearch.focus();
      return;
    }
    const search = $(`#${tab} input[type=search]:not(:disabled, [hidden] input)`);
    if (!search) return;
    event.preventDefault();
    search.focus();
  }
});

function isSwitching() {
  return changingEngine || status.state === "switching";
}

function renderDuration() {
  const label = $("#session-duration");
  label.hidden = !status?.running || isSwitching() || !status.started_at;
  if (label.hidden) return;
  const seconds = Math.max(0, Math.floor(Date.now() / 1000) - status.started_at);
  label.textContent = formatDuration(seconds);
}

const usageFreshness = 5500;

function validUsage(value) {
  return value && [value.up, value.down, value.seconds].every((n) => Number.isInteger(n) && n >= 0)
    && value.recorded_at > 0 && Number.isFinite(new Date(value.recorded_at).getTime());
}

function usageTime(value) {
  const measured = new Date(value.recorded_at);
  const earlier = measured.toDateString() !== new Date().toDateString();
  return measured.toLocaleString("zh-CN", {
    ...(earlier ? { month: "numeric", day: "numeric" } : {}),
    hourCycle: "h23", hour: "2-digit", minute: "2-digit", second: "2-digit",
  });
}

function renderSessionUsage() {
  const running = status.running && !isSwitching() && !exiting;
  const last = !status.running && !isSwitching() && !exiting && validUsage(status.last_usage) ? status.last_usage : null;
  setHidden($("#session-last"), !last);
  setHidden($("#traffic-panel"), !!last);
  for (const key of ["down", "up"]) setText($(`#usage-${key}`), last ? bytes(last[key]) : "");
  setText($("#usage-measured"), last ? `统计至 ${usageTime(last)}` : "");
  setText($("#usage-duration"), last ? formatDuration(last.seconds) : "");
  const [down, up] = all(".usage-track rect");
  const total = last && last.down + last.up;
  const split = total ? last.down / total * 100 : 0;
  down.setAttribute("width", split + "%");
  up.setAttribute("x", split + "%");
  up.setAttribute("width", (total ? 100 - split : 0) + "%");

  const live = running && validUsage(status.usage) ? status.usage : null;
  const missing = running && status.started_at && Date.now() - status.started_at * 1000 > usageFreshness;
  setHidden($("#session-current"), !live && !missing);
  setText($("#session-note"), live ? (Date.now() - live.recorded_at > usageFreshness
    ? `截至 ${usageTime(live)}` : "本次用量") : "本次用量暂不可用");
  setText($("#session-down"), live ? `↓ 下载 ${bytes(live.down)}` : "");
  setText($("#session-up"), live ? `↑ 上传 ${bytes(live.up)}` : "");
}

$("#clear-session").onclick = (e) => {
  const revision = status.revision;
  const last = status.last_usage;
  perform(async () => {
    await api("clear-session-usage", { previous_revision: revision });
    if (status.revision === revision && status.last_usage === last) {
      status.last_usage = null;
      renderSessionUsage();
      $("#overview-toggle").focus({ preventScroll: true });
    }
    notify("已清除上次连接用量");
  }, e.currentTarget);
};

setInterval(() => {
  if (tab !== "overview" || document.hidden || !status?.running || exiting) return;
  renderDuration();
  if (trafficSampleTime && Date.now() - trafficSampleTime > usageFreshness && !trafficReview) {
    status.traffic = null;
    clearTraffic();
    displayRates();
  }
  if (status.usage && Date.now() - status.usage.recorded_at > usageFreshness) renderSessionUsage();
}, 1000);

function renderStatus() {
  const switching = isSwitching();
  renderDuration();
  renderSessionUsage();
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
    const engineShort = config.engine === "https" ? "HTTPS" : engines[config.engine];
    const compact = [engineShort, modeShort].join(" · ");
    setText($(".rail-engine"), engineShort);
    setText($(".rail-mode"), modeShort);
    $(".sidebar-status-card").title = `返回概览 · ${statuses[state]} · ${summary}`;
    setText(optionsToggle.querySelector("span"), compact);
    optionsToggle.setAttribute("aria-label", `连接控制 · ${compact}`);
  }
  renderFault(switching);
  localSettings.setLocked(switching || status.running);
  const listener = $("#listener-state");
  setText(listener, switching ? "切换中" : status.running ? "监听中" : status.port_conflict ? "端口占用" : "未监听");
  listener.classList.toggle("good-chip", !switching && status.running);
  listener.classList.toggle("warning-chip", !switching && !status.running && !!status.port_conflict);
  const proxyHint = $("#proxy-hint");
  proxyHint.hidden = !systemProxySupported || switching || !status.running && !config.settings.system_proxy;
  proxyHint.dataset.active = String(status.tun_active || status.system_proxy_active);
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
  for (const control of proxyToggles) {
    control.disabled = switching;
    control.dataset.running = String(status.running);
    control.querySelector("span").textContent = status.running ? "停止代理" : "启动代理";
  }
  const statusTraffic = !clashEngine() ? status.traffic : null;
  if (switching || !status.running || trafficRevision !== status.site_revision ||
      (!clashEngine() && !statusTraffic)) clearTraffic();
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
  return !value || value.startsWith("0001-") || !Number.isFinite(Date.parse(value))
    ? "未记录" : new Date(value).toLocaleString("zh-CN", { hour12: false });
}

function feedSavedTime(feed) {
  const time = dateTime(feed.synced_at);
  if (time === "未记录") return feed.url ? "尚未成功同步" : "离线配置";
  return `${feed.url ? "上次成功" : "导入时间"} · ${time}`;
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

function feedQuota(feed) {
  const sub = feed.subscription || {};
  const used = Math.max(0, sub.upload_bytes || 0) + Math.max(0, sub.download_bytes || 0);
  const hasUsage = sub.upload_bytes != null || sub.download_bytes != null;
  const percent = hasUsage && sub.total_bytes > 0 ? 100 * used / sub.total_bytes : null;
  const remaining = percent == null ? null : Math.max(0, sub.total_bytes - used);
  return { sub, used, hasUsage, percent, remaining };
}

function feedMetrics(feed, showSyncResult = false) {
  const warning = subscriptionNotice(feed);
  const { sub, used, hasUsage, percent, remaining } = feedQuota(feed);
  const quota = sub.total_bytes === 0 ? "不限流量" : sub.total_bytes > 0 ? `总配额 ${bytes(sub.total_bytes)}` : "未提供流量配额";
  const usage = hasUsage
    ? `已用 ${bytes(used)}${percent == null ? "" : ` · ${percent.toLocaleString(undefined, { maximumFractionDigits: 1 })}%`}` : "";
  const tier = percent >= 100 ? "danger" : percent >= 90 ? "warn" : "normal";
  const balance = percent == null ? "" : `<div class="quota-balance">
    <strong data-usage="${tier}">${remaining > 0 ? `剩余 ${bytes(remaining)}` : "流量已用尽"}</strong>
    <small>${escape(quota)}</small></div>`;
  const progress = percent == null ? "" : `<progress aria-label="流量使用量" data-usage="${tier}" value="${Math.min(used, sub.total_bytes)}" max="${sub.total_bytes}"></progress>`;
  const interval = Math.min(8760, Math.max(1 / 60, sub.update_interval_hours > 0 ? sub.update_interval_hours : 12));
  const schedule = interval < 1 ? `${Math.round(60 * interval)} 分钟` : `${Number(interval.toFixed(2))} 小时`;
  const changes = showSyncResult && feed.sync_node_changes;
  const added = changes?.added ?? [];
  const removed = changes?.removed ?? [];
  const changeSummary = `新增 ${added.length} · 移除 ${removed.length}`;
  const syncDetail = changes && feed.sync_summary === changeSummary ? ""
    : changes && feed.sync_summary?.startsWith(changeSummary + " · ") ? feed.sync_summary.slice(changeSummary.length + 3)
    : feed.sync_summary;
  return `<div class="feed-metrics">
    ${balance}
    ${progress}
    <div class="quota-usage"><span>${escape(usage || quota)}</span>${usage && !balance ? `<small>${escape(quota)}</small>` : ""}</div>
    ${hasUsage ? `<div class="quota-detail"><small>下载 ${bytes(sub.download_bytes)}</small><small>上传 ${bytes(sub.upload_bytes)}</small></div>` : ""}
    <small>${escape(feedSavedTime(feed))}${feed.url && feed.auto_sync ? ` · 每 ${schedule}` : ""}</small>
    ${added.length || removed.length ? `<button type="button" class="feed-node-changes" data-action="feed-changes"
        data-id="${escape(feed.id)}" aria-haspopup="dialog">
        <span>节点变化</span><span class="change-add">新增 ${added.length}</span><span class="change-remove">移除 ${removed.length}</span>
        <svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg></button>` : ""}
    ${showSyncResult && syncDetail ? `<small>上次保存 · ${escape(syncDetail)}</small>` : ""}
    ${showSyncResult && feed.sync_summary ? `<small>运行状态 · <span data-feed-application="${escape(feed.id)}">${feedApplicationStatus(feed.id)}</span></small>` : ""}
    ${warning ? `<div class="feed-error warning" role="status" data-partial="${warning.partial}">${icon("alert")}
      <div><span class="feed-attempt"><strong>${warning.title}</strong>${warning.attempted ? `<time>${escape(warning.attempted)}</time>` : ""}</span>
        <span>${escape(warning.message)}</span></div></div>` : ""}
    ${(sub.notices || []).map((notice) => `<small>${escape(notice)}</small>`).join("")}
  </div>`;
}

function addedNodeIDs(feed, rows) {
  if (!feed?.sync_node_changes?.added?.length || feed.id !== activeNodeFeedId()) return new Set();
  const names = new Set(feed.sync_node_changes.added);
  return new Set((rows || nodeRows()).filter((node) => isNode(node.id) && names.has(node.name)).map((node) => node.id));
}

const changesDialog = $("#changes-dialog");
const changesSearch = $("#changes-search");
const changesList = $("#changes-list");
const changeLabels = { all: "全部", added: "新增", removed: "移除" };
const changesPageSize = 80;
let changesFeedID;
let changesRows = [];
let changesFilter = "all";
let changesPage = 0;

function openChanges(id) {
  changesFeedID = id;
  changesSearch.value = "";
  changesFilter = "all";
  changesPage = 0;
  if (refreshChanges()) showDialog(changesDialog);
}

function refreshChanges() {
  const feed = config.feeds.find((item) => item.id === changesFeedID);
  if (!feed) {
    changesDialog.close();
    return false;
  }
  const changes = feed.sync_node_changes;
  changesRows = ["added", "removed"].flatMap((kind) =>
    (changes?.[kind] || []).map((name) => ({ name, kind, text: name.toLowerCase() })));
  const count = addedNodeIDs(feed).size;
  setText($("#changes-name"), feed.name);
  setText($("#changes-time"), feedSavedTime(feed));
  const action = $("#changes-nodes");
  setHidden(action, !count);
  setText(action, `查看当前内核的新增节点 · ${count}`);
  const tip = !changes?.added?.length || count ? "" : feed.id === activeNodeFeedId()
    ? "当前内核或节点过滤条件下没有新增节点。" : "启用此订阅后，可在节点页筛选新增线路。";
  setText($("#changes-note"), "对比上次成功同步前后所有内核的节点名称。同名节点的配置更新不计入变化。" + tip);
  setHidden($("#changes-dialog .changes-tools"), !changesRows.length);
  renderChanges();
  return true;
}

function renderChanges() {
  const words = changesSearch.value.toLowerCase().split(/\s+/u).filter(Boolean);
  const counts = { all: 0, added: 0, removed: 0 };
  const matches = changesRows.filter((row) => {
    if (!words.every((word) => row.text.includes(word))) return false;
    counts.all++;
    counts[row.kind]++;
    return changesFilter === "all" || changesFilter === row.kind;
  });
  for (const control of all("#changes-filter [data-filter]")) {
    const kind = control.dataset.filter;
    setPressed(control, changesFilter === kind);
    setText(control, `${changeLabels[kind]} ${counts[kind]}`);
  }
  setHidden($("#changes-reset"), !words.length && changesFilter === "all");
  const pages = Math.max(1, Math.ceil(matches.length / changesPageSize));
  changesPage = Math.max(0, Math.min(changesPage, pages - 1));
  const start = changesPage * changesPageSize;
  const rows = matches.slice(start, start + changesPageSize);
  if (rows.length) {
    changesList.innerHTML = `<ul>${rows.map(({ name, kind }) => `<li>
      ${badge(changeLabels[kind], kind === "added" ? "good-chip" : "danger-chip")}
      <span class="change-name">${flagMarkup(name)}</span></li>`).join("")}</ul>`;
  } else {
    changesList.innerHTML = `<p class="empty">${changesRows.length ? "没有匹配的节点变化，试试减少关键词或清除筛选。" : "上次同步节点名单无变化。"}</p>`;
  }
  changesList.scrollTop = 0;
  const page = pages > 1 ? ` · 第 ${changesPage + 1} / ${pages} 页` : "";
  setText($("#changes-total"), `匹配 ${matches.length} / ${changesRows.length} 条${page}`);
  setHidden($("#changes-page"), pages === 1);
  setDisabled($('#changes-page [data-step="-1"]'), changesPage === 0);
  setDisabled($('#changes-page [data-step="1"]'), changesPage + 1 >= pages);
}

changesSearch.oninput = () => { changesPage = 0; renderChanges(); };
bindFilters("#changes-filter", (filter) => {
  changesFilter = filter === changesFilter ? "all" : filter;
  changesPage = 0;
  renderChanges();
});
$("#changes-reset").onclick = () => {
  changesSearch.value = "";
  changesFilter = "all";
  changesPage = 0;
  renderChanges();
  changesSearch.focus();
};
$("#changes-page").onclick = (event) => {
  const move = event.target.closest("button[data-step]");
  if (!move) return;
  changesPage += Number(move.dataset.step);
  renderChanges();
  if (move.disabled) $("#changes-page button:enabled")?.focus({ preventScroll: true });
};
$("#changes-nodes").onclick = () => {
  const feed = config.feeds.find((item) => item.id === changesFeedID);
  if (!addedNodeIDs(feed).size) return refreshChanges();
  changesDialog.close();
  resetNodeFilters();
  addedOnly = true;
  activate("profiles");
  $("#added-only").focus({ preventScroll: true });
};
$("#close-changes").onclick = () => changesDialog.close();
changesDialog.addEventListener("close", () => {
  if (changesDialog.open) return;
  changesFeedID = undefined;
  changesRows = [];
  changesSearch.value = "";
  changesList.replaceChildren();
  setText($("#changes-name"), "");
});

function feedHealth(feed) {
  const expiry = feed.subscription?.expire_time;
  if (expiry > 0 && expiry < 253402300800) {
    const date = new Date(expiry * 1000);
    const days = Math.ceil((date - Date.now()) / 86400000);
    const label = days <= 0 ? "已到期" : days === 1 ? "24 小时内到期" : `${days} 天后到期`;
    return `<span class="badge ${days <= 0 ? "danger-chip" : days <= 7 ? "warning-chip" : ""}" title="${escape(date.toLocaleString())}">${label}</span>`;
  }
  return badge(expiry === 0 ? "无到期限制" : feed.url ? "未提供到期时间" : "离线配置");
}

let sourceFilter = "all";
const sourceButtons = all("[data-source-filter]");
const sourceLabels = new Map(sourceButtons.map((button) => [button.dataset.sourceFilter, button.textContent]));
const sourceNames = new Intl.Collator("zh-CN", { numeric: true, sensitivity: "base" });

function feedSearchText(feed) {
  let host = "";
  if (feed.url) {
    try { host = new URL(feed.url).hostname; } catch { /* Imported feeds may have no usable URL. */ }
  }
  // Never index the subscription path, query, credentials or raw configuration.
  return [feed.name, host, feed.kind, feed.url ? "在线" : "离线", feed.kind === "flyx" && "pxlocal",
    feed.yaml && "clash mihomo yaml", feed.singbox && "sing-box singbox json", feed.base64 && "分享链接 base64 xray"]
    .filter(Boolean).join(" ").toLocaleLowerCase();
}

function filterFeeds() {
  const search = $("#feed-search");
  const terms = search.value.trim().toLocaleLowerCase().split(/\s+/u).filter(Boolean);
  const refine = config.feeds.length > 1 || sourceFilter !== "all";
  $("#feed-search-wrap").hidden = config.feeds.length < 4 && !search.value;
  $("#feed-refine").hidden = $("#feed-order").hidden = !refine;
  const counts = { all: 0, attention: 0, failed: 0, expiring: 0, low: 0, offline: 0 };
  const container = $("#feeds");
  const elements = new Map(all("#feeds [data-source-id]").map((card) => [card.dataset.sourceId, card]));
  const manual = sourceFilter === "all" && terms.every((term) => "手动节点".includes(term));
  if (elements.has("")) elements.get("").hidden = !manual;
  const deadline = Date.now() / 1000 + 7 * 86400;
  const rows = [];
  for (const feed of config.feeds) {
    const card = elements.get(feed.id);
    if (!card) continue;
    if (terms.length) {
      const text = feedSearchText(feed);
      if (!terms.every((term) => text.includes(term))) {
        card.hidden = true;
        continue;
      }
    }
    const { sub, remaining } = feedQuota(feed);
    const expiry = sub.expire_time > 0 && sub.expire_time < 253402300800 ? sub.expire_time : Infinity;
    const failed = !!feed.sync_error?.trim();
    const expiring = expiry <= deadline;
    const low = remaining != null && remaining <= sub.total_bytes / 10;
    const attention = failed || expiring || low;
    const matches = { all: true, attention, failed, expiring, low, offline: !feed.url };
    for (const key of Object.keys(counts)) if (matches[key]) counts[key]++;
    card.hidden = !matches[sourceFilter];
    if (!card.hidden) rows.push({ card, name: feed.name, current: feed.id === activeNodeFeedId(),
      expiry, remaining: remaining ?? Infinity, recent: Date.parse(feed.synced_at) || -Infinity });
  }
  const compare = {
    expiry: (a, b) => a.expiry - b.expiry,
    remaining: (a, b) => a.remaining - b.remaining,
    recent: (a, b) => b.recent - a.recent,
    name: (a, b) => sourceNames.compare(a.name, b.name),
    default: (a, b) => Number(b.current) - Number(a.current),
  };
  rows.sort(compare[$("#feed-order").value]);
  container.classList.toggle("multiple", rows.length > 1);
  // Move existing cards so open change lists and switches keep their state.
  let before = elements.get("")?.nextElementSibling ?? container.firstElementChild;
  for (const { card } of rows) {
    if (before !== card) container.insertBefore(card, before);
    before = card.nextElementSibling;
  }
  for (const control of sourceButtons) {
    const key = control.dataset.sourceFilter;
    control.hidden = key !== "all" && key !== sourceFilter && !counts[key];
    setPressed(control, key === sourceFilter);
    setText(control, `${sourceLabels.get(key)} ${counts[key]}`);
  }
  const note = sourceButtons.find((control) => control.dataset.sourceFilter === sourceFilter)?.title;
  $("#feed-filter-note").hidden = !note;
  setText($("#feed-filter-note"), note || "");
  $("#feed-no-match").hidden = rows.length > 0 || manual;
  setText($("#feed-count"), terms.length || sourceFilter !== "all"
    ? `匹配 ${rows.length} / ${config.feeds.length} 条订阅` : "同时仅启用一个来源");
}

$("#feed-search").oninput = $("#feed-order").onchange = () => { if (config) filterFeeds(); };
for (const control of sourceButtons) {
  control.onclick = () => {
    sourceFilter = sourceFilter === control.dataset.sourceFilter ? "all" : control.dataset.sourceFilter;
    filterFeeds();
    if (control.hidden) sourceButtons[0].focus();
  };
}
$("#feed-reset").onclick = () => {
  $("#feed-search").value = "";
  sourceFilter = "all";
  filterFeeds();
  ($("#feed-search-wrap").hidden ? $("#feed-url input") : $("#feed-search")).focus();
};

function refreshExpiry() {
  if (!config || document.hidden) return;
  const feeds = new Map(config.feeds.map((feed) => [feed.id, feed]));
  for (const area of all("[data-feed-health]")) {
    const feed = feeds.get(area.dataset.feedHealth);
    if (feed) {
      const health = feedHealth(feed);
      if (area.innerHTML !== health) area.innerHTML = health;
    }
  }
  if (config.feeds.length > 1 || sourceFilter !== "all") filterFeeds();
}
setInterval(refreshExpiry, 60_000);
document.addEventListener("visibilitychange", refreshExpiry);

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
  updateNavLayout();
  renderInterruptSwitches();
  const isClash = clashEngine();
  const activeFeed = config.feeds.find((feed) => feed.id === activeNodeFeedId());
  $("#https-protection").hidden = isClash;
  $("#rule-fallback-bar").hidden = isClash;
  $("#feed-dns-bar").hidden = !isClash || !activeFeed?.[config.engine === "mihomo" ? "yaml" : "singbox"];
  $("#feed-dns").checked = !!activeFeed?.use_subscription_dns;
  $("#overview-sync").hidden = !activeFeed?.url;
  $("#overview-sync").dataset.id = activeFeed?.id || "";
  setText($("#overview-sync"), activeFeed?.sync_error ? "重试同步" : "立即同步");
  $("#overview-feed").innerHTML = activeFeed
    ? `<div class="feed-heading"><strong>${escape(activeFeed.name)}</strong><div class="label-line" data-feed-health="${escape(activeFeed.id)}">${feedHealth(activeFeed)}</div></div>${feedMetrics(activeFeed)}`
    : config.feeds.length ? '<p class="small">正在使用手动节点。启用订阅后可查看剩余流量和到期时间。</p>'
    : '<p class="small">添加在线订阅或导入本地配置，集中管理节点和流量。</p>';
  $("#add-profile").hidden = config.engine !== "https";
  replaceMarkup($("#addresses"), addressRows("127.0.0.1", "本机"));
  localSettings.render(config);
  $("#integration-title").textContent = isMacOS ? "macOS 系统集成" : "Windows 系统集成";
  $("#proxy-bypass-loopback").textContent = isMacOS ? "localhost;127.0.0.1;[::1]" : "localhost;127.*;[::1]";
  $("#global-hotkeys").hidden = !isWindows;
  if (isWindows) renderHotkeys(config.settings.hotkeys);
  const hasTun = !!config.settings.tun;
  const canStartTun = isClash && status.elevated;
  const tunNote = [
    !isClash ? "仅支持 Mihomo 和 sing-box" : "",
    isClash && !status.elevated ? (isMacOS ? "需要以管理员权限运行 FlyxMesh" : "需要管理员权限") : "",
    hasTun && !canStartTun ? "已保留启用偏好，可在此关闭" : "",
    status.tun_active ? (isMacOS ? "已接管终端与桌面应用流量" : "已接管终端、WSL 与桌面应用流量") : "",
    canStartTun && hasTun && !status.tun_active && !status.running ? "启动代理后生效" : "",
    canStartTun && !hasTun && config.settings.system_proxy ? "开启后会自动关闭系统代理" : "",
  ].filter(Boolean).join(" · ");
  replaceMarkup($("#integration"), [
    ["system_proxy", "系统代理", "monitor"],
    ["tun", "TUN 透明代理", "monitor", tunNote],
    ["env_vars", "用户环境变量", "terminal", "HTTP_PROXY / HTTPS_PROXY"],
    ["auto_start", "开机自启", "startup"],
  ].filter(([key]) => !isMacOS || key === "system_proxy" || key === "tun").map(([key, title, glyph, note]) => {
    const tun = key === "tun";
    const available = tun ? hasTun || canStartTun : key === "system_proxy" ? systemProxySupported : isWindows;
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
    <article class="surface feed" data-source-id="${escape(f.id)}" data-current="${f.id === activeFeed?.id}">
      <header class="feed-heading"><h2 title="${escape(f.name)}">${escape(f.name)}</h2><div class="label-line" data-feed-health="${escape(f.id)}">${feedHealth(f)}</div></header>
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
          ${f.url ? button(f.sync_error ? "重试同步" : "立即同步", "sync", f.id) : ""}
          ${button("移除", "delete-feed", f.id, "quiet destructive")}
        </div>
      </footer>
    </article>`).join("");
  const manualCount = config.profiles.filter((profile) => !profile.feed).length;
  const manual = `<article class="surface feed" data-source-id="" data-current="${!activeFeed}"><div class="manual-feed">
    <div><h2>手动节点</h2><small>${manualCount} 个 HTTPS 节点</small>${!activeFeed ? badge("使用中", "feed-state good-chip") : ""}</div>
    ${activeFeed ? button("启用", "active-feed") : button("查看节点", "view-feed")}
  </div></article>`;
  replaceMarkup($("#feeds"), feeds || manualCount ? manual + feeds : '<p class="surface empty">还没有订阅。可拉取在线链接，或离线导入配置。</p>');
  filterFeeds();
  if (changesDialog.open) refreshChanges();
  refreshSubscriptionLink();
  renderRuleFallback();
  delaySettings.render(config.delay_test_url);
  renderBackupOption();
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
    await api(action, { ...data, previous_revision: status.revision });
    await refresh();
    notify(message);
  } catch (error) {
    await refresh().catch(() => {});
    throw error;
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
async function changeRunning(running) {
  const revision = status.revision;
  try {
    await api("run", { running, previous_revision: revision });
  } catch (error) {
    // A failed start records details such as the occupied port, and advances the revision.
    await refresh().catch(() => {});
    if (!status.fault || status.fault !== error.message) throw error;
    $("#fault-title").focus();
    return;
  }
  await refresh();
}
for (const control of proxyToggles) {
  control.onclick = () => perform(() => changeRunning(!status.running), control);
}
$("#retry-proxy").onclick = (e) => perform(async () => {
  await changeRunning(true);
  if (status.running) {
    activate("overview");
    $("#overview-toggle").focus();
  }
}, e.currentTarget);
all("[data-mode]").forEach((el) => {
  el.onclick = () => perform(() => command("mode", { mode: el.dataset.mode, previous_revision: status.revision }, "已切换分流模式"), el);
});
const localSettings = bindLocalSettings({ perform, api, refresh, notify });
$("#integration").onchange = (e) => {
  if (!e.target.dataset.setting) return;
  const key = e.target.dataset.setting;
  const enabled = e.target.checked;
  e.target.checked = !enabled;
  const previous = !!config.settings.system_proxy;
  const engine = config.engine;
  perform(async () => {
    if (key === "system_proxy") {
      await command("system-proxy", { enabled }, "");
    } else {
      const payload = { name: key, enabled };
      if (key === "tun" && enabled) Object.assign(payload, { engine, previous_system_proxy: previous });
      await command("integration", payload, "");
    }
    notify(key === "tun" && enabled && previous && !config.settings.system_proxy ?
      "已开启 TUN，系统代理已自动关闭" : "已保存");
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
const renderHotkeys = bindHotkeys({ perform, api, refresh, notify });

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

function showDialog(modal, opener = document.activeElement) {
  dialogOpeners.set(modal, opener);
  modal.showModal();
}

all("dialog").forEach((modal) => {
  let clickedBackdrop = false;
  modal.addEventListener("pointerdown", (event) => { clickedBackdrop = event.target === modal; });
  modal.addEventListener("click", (event) => {
    if (clickedBackdrop && event.target === modal && !modal.hasAttribute("data-saving")) {
      if (modal.id === "profile-dialog") void profileEditor.close();
      else modal.close();
    }
    clickedBackdrop = false;
  });
  modal.addEventListener("close", () => {
    if (modal.open) return; // A close event may arrive after the dialog was opened again.
    const opener = dialogOpeners.get(modal);
    // WebKit can focus the surrounding tabpanel after a pointer click on
    // a button. Return to the requested control without stealing new focus.
    const focus = document.activeElement;
    if (focus !== document.body && !(focus?.matches('[role="tabpanel"]') && opener && focus.contains(opener))) return;
    const replacement = opener && all("button, input, select").find((control) =>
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
      badge(key === "https" ? name : name + " · " + (versions[key] || missing))).join("");
  };
  try {
    display(await api("core-versions"), appVariant === "https-only" ? "精简版未内置" : "未检测到版本");
  } catch {
    display({ https: "内置" }, "检测失败");
  } finally {
    loadingCoreVersions = false;
  }
}

const updates = bindUpdates({
  api, askConfirm, badge, button, bytes, replaceMarkup, notify,
  exiting: () => exiting,
  restarting: () => { exiting = true; },
});

const backupSecrets = $("#backup-secrets");
const backupLimit = 2 * 1024 * 1024;
function renderBackupOption() {
  const full = backupSecrets.checked;
  $("#backup-warning").hidden = !full;
  $("#backup-omission").hidden = full || !config?.delay_test_url?.includes("?");
  setText($("#backup-export"), full ? "导出完整备份" : "导出脱敏备份");
}

function resetBackupOption() {
  backupSecrets.checked = false;
  renderBackupOption();
}

backupSecrets.onchange = renderBackupOption;
resetBackupOption();
window.addEventListener("pagehide", resetBackupOption);
document.addEventListener("visibilitychange", () => { if (document.hidden) resetBackupOption(); });

$("#backup-export").onclick = (e) => perform(async () => {
  const full = backupSecrets.checked;
  resetBackupOption();
  const backup = await api("backup-export", { include_secrets: full });
  if (!!backup.includes_secrets !== full) throw new Error("备份类型与选择不符，请重新导出。");
  const options = { type: "application/json" };
  let blob = new Blob([JSON.stringify(backup, null, 2) + "\n"], options);
  if (blob.size > backupLimit) blob = new Blob([JSON.stringify(backup)], options);
  if (blob.size > backupLimit) throw new Error("备份超过 2 MiB，请减少内容后重试。");
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = (full ? "flyxmesh-full-backup-" : "flyxmesh-backup-") + backup.exported_at.slice(0, 10).replaceAll("-", "") + ".json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  notify(full ? "完整备份已生成，请妥善保管。" : "脱敏备份已生成");
}, e.currentTarget);

const backupDialog = $("#backup-dialog");
$("#backup-close").onclick = () => backupDialog.close();

function confirmBackup(plan) {
  const { before, after } = plan;
  const kind = plan.includes_secrets ? "完整备份" : "脱敏备份";
  const dated = plan.exported_at && !plan.exported_at.startsWith("0001-");
  setText($("#backup-review-info"), dated ? `${kind} · 导出于 ${dateTime(plan.exported_at)}` : kind);
  const ports = (side) => `${side.http_port} / ${side.socks_port}`;
  const access = (side) => side.allow_lan ? "允许" : "关闭";
  const onOff = (enabled) => enabled ? "开启" : "关闭";
  const targets = { gstatic: "gstatic", cloudflare: "Cloudflare", https: "自定义 HTTPS", http: "自定义 HTTP" };
  const fallbacks = { "": "跟随订阅", proxy: "代理", direct: "直连" };
  const rows = [
    ["代理内核", engines[before.engine], engines[after.engine]],
    ["分流模式", modes[before.mode], modes[after.mode]],
    before.rule_fallback !== after.rule_fallback && ["兜底策略", fallbacks[before.rule_fallback], fallbacks[after.rule_fallback]],
    ["自定义规则", before.custom_rules, after.custom_rules, plan.rules_changed],
    ["手动节点", before.manual, after.manual, plan.manual_changed],
    ["订阅", before.feeds, after.feeds, plan.feeds_changed],
    plan.delay_changed && ["测速地址", targets[before.delay_kind], targets[after.delay_kind], true],
    before.auto_failover !== after.auto_failover && ["自动故障转移", onOff(before.auto_failover), onOff(after.auto_failover)],
    before.interrupt_on_switch !== after.interrupt_on_switch && ["切换时断开旧连接", onOff(before.interrupt_on_switch), onOff(after.interrupt_on_switch)],
    ["HTTP / SOCKS", ports(before), ports(after)],
    ["局域网访问", access(before), access(after)],
    plan.bypass_changed && ["绕过名单", before.bypass, after.bypass, true],
    isWindows && plan.hotkeys_changed && ["全局快捷键", before.hotkeys, after.hotkeys, true],
  ].filter(Boolean);
  $("#backup-review-rows").innerHTML = rows.map(([name, was, next, touched]) => `<tr>
    <th scope="row">${name}</th><td>${escape(was)}</td>
    <td class="${touched || was !== next ? "changed" : ""}">${escape(next)}${touched && was === next ? "<small>内容将更新</small>" : ""}</td>
  </tr>`).join("");

  const alerts = [];
  if (before.custom_rules && !after.custom_rules) alerts.push(`导入后将清空当前 ${before.custom_rules} 条自定义规则。`);
  if (after.allow_lan && !before.allow_lan) alerts.push("将允许局域网内其他设备使用本机代理。");
  if (plan.delay_changed && after.delay_kind === "http") alerts.push("测速将使用明文 HTTP，请确认备份来源可信。");
  $("#backup-review-alerts").innerHTML = alerts.map(note => `<p>${icon("alert")}<span>${escape(note)}</span></p>`).join("");
  const notes = [];
  if (plan.skipped_offline_feeds) notes.push(`跳过本机没有的 ${plan.skipped_offline_feeds} 个离线订阅。`);
  if (plan.skipped_profiles) notes.push(`桌面端跳过 ${plan.skipped_profiles} 个非 HTTPS 手动节点。`);

  const summary = [plan.rules_changed && after.custom_rules ? "将按备份替换代理设置和自定义规则。" : "将按备份恢复代理设置。"];
  if (plan.profiles) {
    const added = after.manual - before.manual;
    summary.push(`手动节点新增 ${added} 个，合并已有 ${plan.profiles - added} 个。`);
  }
  if (plan.feeds_added || plan.feeds_existing) summary.push(`订阅新增 ${plan.feeds_added} 个，合并已有 ${plan.feeds_existing} 个。`);
  if (plan.running) summary.push(plan.ports_kept_running ? "保留运行中的端口，代理可能重载。" : "运行中的代理可能重载。");
  $("#backup-review-notes").innerHTML = [
    `<p>${escape(summary.join(""))}</p>`,
    ...notes.map((note) => `<p class="backup-warning">${escape(note)}</p>`),
  ].join("");

  backupDialog.returnValue = "";
  $("#notice").hidden = true;
  showDialog(backupDialog);
  backupDialog.scrollTop = 0;
  return new Promise((resolve) => {
    backupDialog.addEventListener("close", () => resolve(backupDialog.returnValue === "import"), { once: true });
  });
}

const backupFile = $("#backup-file");
const backupImport = $("#backup-import");
backupImport.onclick = () => {
  resetBackupOption();
  if (config && !pending && !exiting) backupFile.click();
};
backupFile.onchange = async () => {
  const file = backupFile.files[0];
  backupFile.value = "";
  if (!file) return;
  if (file.size > backupLimit) {
    notify("备份文件不能超过 2 MiB", true);
    return;
  }
  await perform(async () => {
    let backup;
    try {
      backup = JSON.parse(await file.text());
    } catch {
      throw new Error("备份文件不是有效的 JSON");
    }
    const plan = await api("backup-preview", backup);
    if (!plan.state) throw new Error("无法核对当前配置，请重新打开管理窗口后再试。");
    if (!await confirmBackup(plan) || exiting) return;
    const result = await api("backup-import", backup, undefined, { "X-PxLocal-Backup-State": plan.state });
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
    renderSessionUsage();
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

const profileEditor = bindProfileEditor({
  config: () => config, revision: () => status.revision, notify, api, perform, refresh,
  resetNodeFilters, showDialog, askConfirm,
});
$("#setup-manual").onclick = $("#add-profile").onclick = () => profileEditor.open();
$("#overview-diagnostics").onclick = () => {
  if (probeView !== "current-probe-view") $('#probe-views [aria-controls="current-probe-view"]').click();
  activate("site-probes");
  $("#tab-site-probes").focus();
};

document.addEventListener("click", async (e) => {
  const el = e.target.closest("[data-action]");
  if (!el || !config) return;
  const { action, group, id } = el.dataset;
  if (action === "add-subscription") {
    activate("subscriptions");
    $("#feed-url input").focus();
    return;
  }
  if (action === "manage-sources") {
    activate("subscriptions");
    $("#tab-subscriptions").focus();
    return;
  }
  if (action === "profiles") {
    activate("profiles");
    $("#node-search").focus();
    return;
  }
  if (action === "quick-nodes") { openQuickNodes(); return; }
  if (action === "quick-choose") {
    if (!quickNodesDialog.open || !quickNodes || pending || isSwitching()) return;
    const group = clashEngine() || xrayPolicyActive() ? mainPolicyGroup(groupEntries()) : "";
    const member = quickNodes.members.get(id);
    const valid = quickSourceMatches(group) && isNode(id) && quickNodes.rows.some(node => node.id === id);
    quickNodesDialog.close();
    if (!valid) notify("节点或模式已变化，请重新选择。", true);
    else if (currentNodeId(group) !== id) selectNode(id, group || undefined, member, $("#open-nodes"));
    return;
  }
  if (action === "edit-feed-filter") {
    openFeedFilter(id);
    return;
  }
  if (action === "feed-changes") {
    openChanges(id);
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
  if (action === "favorite-node") {
    const enabled = !favorites.has(id);
    const quick = quickNodesDialog.contains(el);
    await perform(() => command("favorite-node", { id, feed_id: activeNodeFeedId(), engine: config.engine, enabled }, ""), el);
    if (quick && quickNodesDialog.open) {
      const focus = document.activeElement;
      renderQuickNodes();
      if (focus === document.body || focus === quickNodesDialog || focus === el) {
        [...quickNodeList.querySelectorAll(".node-favorite")].find(button => button.dataset.id === id)?.focus({ preventScroll: true });
      }
    }
    if (tab === "profiles" && favoriteOnly && !enabled && !el.isConnected && document.activeElement === document.body) {
      $("#favorite-only").focus({ preventScroll: true });
    }
    return;
  }
  if (action === "node-test") { testNodes([id]); return; }
  if (action === "node-speed") { void testBandwidth(id); return; }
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
  if (action === "group-test") { testNodes(policyCards.get(group)?.targets || [], { group }); return; }
  if (action === "node-groups") { await openNodeGroups(id, el); return; }
  if (action === "policy-toggle") {
    setPolicyExpanded(group, el.getAttribute("aria-expanded") !== "true");
    renderNodes();
    return;
  }
  if (action === "node-select") {
    selectNode(id, group, el.dataset.member, el);
    return;
  }
  if (action === "edit") {
    const profile = config.profiles.find(node => node.id === id);
    if (profile) profileEditor.open(profile);
    else notify("节点已变化，请重新选择。", true);
    return;
  }
  const actionData = { id };
  if (action === "delete-feed") {
    const feed = config.feeds.find(entry => entry.id === id);
    if (!id || !feed) return notify("订阅已变化，请重新选择。", true);
    actionData.previous_revision = status.revision;
    const active = config.active_feed_id === id ? "这是当前来源，移除后将切换到手动节点。" : "";
    if (!await askConfirm({
      title: "移除此订阅？", message: `将移除「${feed.name}」及其全部节点和本地缓存。${active}`,
      confirmLabel: "移除订阅", danger: true,
    })) return;
  }
  perform(async () => {
    if (action === "copy-address") {
      await navigator.clipboard.writeText(id);
      showCopied(el);
      notify("地址已复制");
    } else {
      const original = el.textContent;
      if (action === "sync") {
        el.setAttribute("aria-busy", "true");
        el.textContent = "同步中…";
      }
      try {
        if (action === "sync") {
          await downloadSubscription({ api, showDialog, notify, refresh, opener: el }, action, actionData);
        } else {
          await command(action, actionData, action === "delete-feed" ? "订阅已移除" : "节点配置已更新");
        }
      } catch (err) {
        if (action === "delete-feed") await refresh();
        throw err;
      } finally {
        if (action === "sync") {
          el.removeAttribute("aria-busy");
          el.textContent = el.id === "overview-sync"
            ? (config.feeds.find(feed => feed.id === el.dataset.id)?.sync_error ? "重试同步" : "立即同步") : original;
        }
      }
    }
  }, el);
});

const feedFilterDialog = $("#feed-filter-dialog");
const feedFilterForm = $("#feed-filter-form");
const filterField = feedFilterForm.elements.keywords;
const filterResult = $("#feed-filter-result");
const filterSave = $("#save-feed-filter");
let filterPreviewTimer;
let filterPreviewRequest;
let filterOriginal = [];
let filterPreview;
let savingFilter;

function openFeedFilter(id) {
  const feed = config.feeds.find((item) => item.id === id);
  if (!feed) return;
  feedFilterForm.dataset.id = id;
  $("#feed-filter-title").textContent = `节点过滤 · ${feed.name}`;
  filterOriginal = [...(feed.exclude_keywords || [])];
  filterField.value = filterOriginal.join("\n");
  feedFilterDialog.querySelector(".dialog-notice").hidden = true;
  showDialog(feedFilterDialog);
  filterField.focus();
  scheduleFilterPreview(0);
}

function filterWords() {
  return filterPreview?.keywords || filterField.value.split(/\r?\n/).map((word) => word.trim()).filter(Boolean);
}

function syncFilterPresets() {
  const words = new Set(filterWords());
  for (const control of all("#feed-filter-presets [data-keyword]")) {
    setPressed(control, words.has(control.dataset.keyword));
  }
  setDisabled($("#feed-filter-clear"), !filterField.value);
  setDisabled($("#feed-filter-restore"), filterField.value === filterOriginal.join("\n"));
}

function filterExampleList(label, names, count) {
  if (!names?.length) return "";
  const heading = count > names.length ? `${label} · 前 ${names.length} 个` : label;
  return `<div><small>${heading}</small><ul class="filter-examples" tabindex="0" aria-label="${heading}">${names.map((name) =>
    `<li>${flagMarkup(name)}</li>`).join("")}</ul></div>`;
}

function showFilterPreview(data) {
  const hidden = data.hidden || 0;
  const restored = data.restored || 0;
  const kept = data.total - hidden;
  const impact = data.blocked || (hidden > 0 && !kept && !data.partial ? "保存后，这个订阅将没有可用节点。"
    : data.selected ? `当前选择「${data.selected}」将被隐藏。` : "");
  filterResult.innerHTML = `<div class="filter-impact">
      ${badge(`隐藏 ${hidden}`, hidden ? "warning-chip" : "")}
      ${badge(`保留 ${kept}`, "active")}
      ${badge(`恢复 ${restored}`, restored ? "good-chip" : "")}
    </div>
    ${impact ? `<p class="filter-impact-alert" data-error="${!!data.blocked}">${escape(impact)}</p>` : ""}
    ${data.partial ? '<small>仅统计可读取的本地节点，不含远程提供商的动态名单。</small>' : ""}
    ${filterExampleList("将隐藏", data.hidden_examples, hidden)}
    ${filterExampleList("将恢复", data.restored_examples, restored)}`;
  for (const list of filterResult.querySelectorAll(".filter-examples")) {
    if (list.scrollHeight <= list.clientHeight) list.removeAttribute("tabindex");
  }
  setDisabled(filterSave, !!data.blocked || savingFilter === filterOriginal);
}

function scheduleFilterPreview(wait = 240) {
  clearTimeout(filterPreviewTimer);
  filterPreviewRequest?.abort();
  filterPreview = undefined;
  filterField.removeAttribute("aria-invalid");
  filterResult.removeAttribute("data-error");
  setText(filterResult, "正在预览…");
  setDisabled(filterSave, true);
  syncFilterPresets();
  const controller = new AbortController();
  filterPreviewRequest = controller;
  const id = feedFilterForm.dataset.id;
  const text = filterField.value;
  const current = () => !controller.signal.aborted && feedFilterDialog.open &&
    id === feedFilterForm.dataset.id && text === filterField.value;
  filterPreviewTimer = setTimeout(async () => {
    try {
      const data = await api("feeds/filter-preview", { id, text }, controller.signal);
      if (!current()) return;
      filterPreview = data;
      showFilterPreview(data);
      syncFilterPresets();
    } catch (error) {
      if (!current()) return;
      if (error.message.includes("正则表达式")) filterField.setAttribute("aria-invalid", "true");
      filterResult.dataset.error = "true";
      setText(filterResult, error.message || "预览未完成，请重试。");
      const retry = document.createElement("button");
      retry.type = "button";
      retry.textContent = "重新预览";
      retry.onclick = () => { filterField.focus(); scheduleFilterPreview(0); };
      filterResult.append(retry);
    }
  }, wait);
}

function replaceFilterDraft(text) {
  filterField.value = text;
  filterField.focus();
  scheduleFilterPreview(0);
}

$("#close-feed-filter").onclick = $("#cancel-feed-filter").onclick = () => feedFilterDialog.close();
feedFilterDialog.addEventListener("close", () => {
  if (feedFilterDialog.open) return;
  clearTimeout(filterPreviewTimer);
  filterPreviewRequest?.abort();
  filterPreview = undefined;
  filterOriginal = [];
  filterField.value = "";
  filterResult.replaceChildren();
  delete feedFilterForm.dataset.id;
});
filterField.oninput = () => scheduleFilterPreview();
$("#feed-filter-restore").onclick = () => replaceFilterDraft(filterOriginal.join("\n"));
$("#feed-filter-clear").onclick = () => replaceFilterDraft("");
$("#feed-filter-presets").onclick = (event) => {
  const keyword = event.target.closest("[data-keyword]")?.dataset.keyword;
  if (!keyword) return;
  const words = filterWords();
  replaceFilterDraft((words.includes(keyword) ? words.filter((word) => word !== keyword) : [...words, keyword]).join("\n"));
};
feedFilterForm.onsubmit = (event) => {
  event.preventDefault();
  const id = feedFilterForm.dataset.id;
  const preview = filterPreview;
  if (!id || !preview || preview.blocked) return;
  const text = filterField.value;
  const original = filterOriginal;
  if (text === original.join("\n") || JSON.stringify(preview.keywords || []) === JSON.stringify(original)) {
    return feedFilterDialog.close();
  }
  void perform(async () => {
    savingFilter = original;
    try {
      await command("feed-filter", { id, text, previous_keywords: original }, "");
    } finally {
      savingFilter = undefined;
    }
    if (feedFilterDialog.open && original === filterOriginal) {
      if (text === filterField.value) feedFilterDialog.close();
      else {
        filterOriginal = preview.keywords || [];
        scheduleFilterPreview(0);
      }
    }
    notify("节点过滤已保存");
  }, event.submitter).finally(() => {
    if (feedFilterDialog.open) setDisabled(filterSave, !filterPreview || !!filterPreview.blocked || !!savingFilter);
  });
};

const subscriptionForm = $("#feed-url");
const subscriptionInput = $("#feed-link");
const subscriptionSubmit = $("#feed-submit");
let pullingSubscription = false;

function showSubscriptionLink(visible) {
  const control = $("#feed-link-visibility");
  const type = visible ? "text" : "password";
  if (subscriptionInput.type !== type) subscriptionInput.type = type;
  const action = visible ? "隐藏订阅地址" : "显示订阅地址";
  control.title = action;
  control.setAttribute("aria-label", action);
}

function subscriptionAddress(raw, format) {
  const value = raw.trim();
  const [, authority, path, query = ""] = /^https?:\/\/([^/?#]+)([^?#]*)(\?[^#]*)?/i.exec(value) || [];
  if (!authority || authority.endsWith(":") || /[@%]/.test(authority) ||
      /[\s\\\x00-\x1f\x7f-\x9f]/u.test(value) || /%(?![a-f\d]{2})/i.test(path)) return null;
  let url, decodedPath;
  try { url = new URL(value); } catch { return null; }
  try { decodedPath = decodeURIComponent(path); } catch { decodedPath = path; }
  if (!url.hostname || url.username || url.password || url.port === "0") return null;
  const flyx = format === "flyx" || format === "auto" && (url.searchParams.get("format")?.toLowerCase() === "pxlocal" ||
    decodedPath.includes("/open_api/sub/") || decodedPath.includes("/open_api/static-proxy-sub/"));
  // Go sends the original path. URL.href resolves dot segments, which can change a signed request.
  let key = url.protocol + "//" + authority + path;
  if (flyx) {
    url.searchParams.set("format", "pxlocal");
    url.searchParams.sort();
    key += url.search;
  } else {
    key += query;
  }
  return { key, host: url.host, secure: url.protocol === "https:", kind: flyx ? "flyx" : "mihomo" };
}

function refreshSubscriptionLink() {
  const value = subscriptionInput.value;
  const preview = subscriptionAddress(value, subscriptionForm.elements.kind.value);
  const existing = preview && config?.feeds.find((feed) => feed.url && feed.kind === preview.kind &&
    subscriptionAddress(feed.url, feed.kind)?.key === preview.key);
  if (!value) showSubscriptionLink(false);
  $("#feed-link-clear").hidden = $("#feed-link-visibility").hidden = !value;
  subscriptionSubmit.disabled = pullingSubscription || !preview;
  subscriptionSubmit.setAttribute("aria-busy", String(pullingSubscription));
  setText(subscriptionSubmit, pullingSubscription ? "正在拉取…" : existing ? "更新订阅" : "拉取订阅");
  const summary = $("#feed-link-summary");
  summary.hidden = !value;
  summary.dataset.state = !preview ? "error" : preview.secure ? "https" : "http";
  subscriptionInput.setAttribute("aria-invalid", String(!!value && !preview));
  setText(summary, !value ? "" : preview ? [
    preview.secure ? "HTTPS" : "HTTP", preview.host,
    !preview.secure && "明文传输，请确认网络和订阅来源可信",
    existing && "已添加此链接，将更新已有订阅",
    !existing && (config?.profiles?.length || config?.feeds?.length || status?.running || isSwitching()) &&
      "拉取后保留当前来源，可在订阅列表中启用",
  ].filter(Boolean).join(" · ") : "请填写不含用户名和密码的完整 HTTP(S) 链接。");
  return existing;
}

subscriptionInput.oninput = subscriptionForm.elements.kind.onchange = refreshSubscriptionLink;
$("#feed-link-visibility").onclick = () => showSubscriptionLink(subscriptionInput.type === "password");
$("#feed-link-clear").onclick = () => {
  subscriptionInput.value = "";
  refreshSubscriptionLink();
  subscriptionInput.focus();
};
document.addEventListener("visibilitychange", () => {
  if (document.hidden) showSubscriptionLink(false);
});
subscriptionForm.onsubmit = async (event) => {
  event.preventDefault();
  const existing = refreshSubscriptionLink();
  if (subscriptionSubmit.disabled || pending) return;
  const draft = subscriptionInput.value;
  const kind = subscriptionForm.elements.kind.value;
  pullingSubscription = true;
  showSubscriptionLink(false);
  refreshSubscriptionLink();
  try {
    await perform(async () => {
      const saved = await downloadSubscription({ api, showDialog, notify, refresh, opener: subscriptionSubmit },
        existing ? "sync" : "subscribe", existing ? { id: existing.id } : { link: draft.trim(), kind });
      if (!saved) return;
      if (subscriptionInput.value === draft && subscriptionForm.elements.kind.value === kind) {
        subscriptionForm.reset();
        $("#feed-search").value = "";
        sourceFilter = "all";
        filterFeeds();
      }
    }, subscriptionSubmit);
  } finally {
    pullingSubscription = false;
    refreshSubscriptionLink();
  }
};

function readFile(file, limit = 2) {
  if (file.size > limit * 1024 * 1024) throw new Error(`文件不能超过 ${limit} MB`);
  return file.text();
}
bindLocalImport({ api, perform, notify, showDialog, navigateTabs, engines, bytes, refresh: async () => {
  $("#feed-search").value = "";
  sourceFilter = "all";
  await refresh();
} });

all(".dropzone").forEach((zone) => {
  const input = zone.querySelector("input");
  const list = zone.querySelector(".file-list");
  function showFiles() {
    if (input.form.matches(".import")) return;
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
    input.dispatchEvent(new Event("change", { bubbles: true }));
  });
});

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

const ruleTypeNames = { domain_suffix: "域名后缀", domain: "完整域名", domain_keyword: "域名关键词", ip_cidr: "IP 网段", process_name: "应用进程名" };
const ruleActions = { proxy: "代理", direct: "直连", reject: "拒绝" };
const rulesPerPage = 80;

// Keep priority and override information from the full list when the user filters or changes pages.
function ruleBrowser(layer, render) {
  const search = $("#"+layer+"-rule-search");
  const pager = $("#"+layer+"-rule-page");
  const controls = all(`#${layer}-rule-tools [data-filter]`);
  const labels = new Map(controls.map((button) => [button.dataset.filter, button.textContent]));
  const clear = $("#"+layer+"-rule-reset");
  const list = layer === "custom" ? $("#custom-rule-list") : $(".feed-rules-card .rule-table");
  const indexes = new WeakMap();
  let page = 0;
  let filter = "all";
  let revealID;

  function restart() {
    page = 0;
    list.scrollTop = 0;
  }
  function reset(index = 0) {
    filter = "all";
    search.value = "";
    delete search.dataset.exactKind;
    restart();
    page = Math.floor(index / rulesPerPage);
  }
  for (const button of controls) {
    button.onclick = () => {
      filter = button.dataset.filter === filter ? "all" : button.dataset.filter;
      restart();
      render();
    };
  }
  search.oninput = () => {
    delete search.dataset.exactKind;
    restart();
    render();
  };
  clear.onclick = () => {
    reset();
    render();
    search.focus({ preventScroll: true });
  };
  pager.onclick = (event) => {
    const control = event.target.closest("button[data-page-step]");
    if (!control) return;
    page += Number(control.dataset.pageStep);
    list.scrollTop = 0;
    render();
    if (control.disabled) pager.querySelector("button:enabled")?.focus({ preventScroll: true });
  };

  // The state API replaces whole lists. Reuse their positions and search text while typing or paging.
  function indexed(source) {
    if (indexes.has(source)) return indexes.get(source);
    const first = new Map();
    const rows = source.map((rule, index) => {
      const type = layer === "custom" ? rule.type : customTypeFromFeedRule(rule.type);
      const value = layer === "custom" ? rule.value : rule.payload || "";
      const text = [rule.type, ruleTypeNames[type], ruleTypeLabels[type], value, rule.target,
        rule.action, ruleActions[rule.action]].join(" ").toLowerCase();
      if (layer === "feed") return { ...rule, value, index, text };
      const key = rule.type + "," + value;
      const priority = rule.enabled ? first.get(key) : undefined;
      if (rule.enabled && priority === undefined) first.set(key, index);
      return { ...rule, index, priority, overridden: priority !== undefined, disabled: !rule.enabled, text };
    });
    indexes.set(source, rows);
    return rows;
  }

  function select(source) {
    const rows = indexed(source);
    const query = search.value.trim().toLowerCase();
    const words = [...new Set(query.split(/\s+/u).filter(Boolean))];
    const exact = search.dataset.exactKind;
    const counts = Object.create(null);
    const matching = [];
    for (const row of rows) {
      if (exact) {
        if (ruleTypeKey(row.type) !== ruleTypeKey(exact) || row.value.toLowerCase() !== query) continue;
      } else if (words.length && !words.every((word) => row.text.includes(word))) continue;
      counts.all = (counts.all || 0) + 1;
      counts[row.action] = (counts[row.action] || 0) + 1;
      if (row.disabled) counts.disabled = (counts.disabled || 0) + 1;
      if (row.overridden) counts.overridden = (counts.overridden || 0) + 1;
      if (row.supported === false) counts.unsupported = (counts.unsupported || 0) + 1;
      if (filter === "all" || row.action === filter || (filter === "disabled" && row.disabled) ||
          (filter === "overridden" && row.overridden) || (filter === "unsupported" && row.supported === false)) {
        matching.push(row);
      }
    }
    if (revealID) {
      const index = matching.findIndex((item) => item.id === revealID);
      if (index >= 0) page = Math.floor(index / rulesPerPage);
      revealID = undefined;
    }
    const total = matching.length;
    const pages = Math.max(1, Math.ceil(total / rulesPerPage));
    page = Math.max(0, Math.min(page, pages - 1));
    const start = page * rulesPerPage;
    setHidden(clear, !query && filter === "all");
    for (const button of controls) {
      const key = button.dataset.filter;
      setHidden(button, !counts[key] && filter !== key && key !== "all");
      setPressed(button, filter === key);
      setText(button, `${labels.get(key)} ${counts[key] || 0}`);
    }
    setHidden(pager, pages === 1);
    setText(pager.querySelector("span"), `第 ${page + 1} / ${pages} 页 · ${total ? start + 1 : 0}–${Math.min(total, start + rulesPerPage)} 条`);
    setDisabled(pager.querySelector('[data-page-step="-1"]'), page === 0);
    setDisabled(pager.querySelector('[data-page-step="1"]'), page + 1 >= pages);
    const matcher = words.length && query.length <= 256
      ? new RegExp(words.sort((a, b) => b.length - a.length).map((word) => searchMatcher(word).source).join("|"), "giu")
      : null;
    const format = (value) => matcher ? highlightMatch(value || "—", matcher) : escape(value || "—");
    return { rows: matching.slice(start, start + rulesPerPage), total, format };
  }

  return { select, reset, search, reveal: (id) => { revealID = id; } };
}

const customBrowser = ruleBrowser("custom", renderCustomRules);
const feedBrowser = ruleBrowser("feed", renderFeedRules);

function customRules() {
  return Array.isArray(config?.custom_rules) ? config.custom_rules : [];
}

function currentRuleTargets() {
  const groups = config.engine === "https" ? [] : groupEntries().filter(([name]) => name !== "GLOBAL").map(([name, group]) => {
    const kind = (group.type || "").toLowerCase();
    return { name, members: group.all, type: isSelector(group) ? "手动选择" : policyTypes.get(kind) || protocolName(kind) || "策略组" };
  });
  // Include compatible ungrouped endpoints as well as group members.
  const nodes = clashEngine()
    ? clashRows(Object.keys(clashProxies).filter((name) => !clashProxies[name].all?.length && !builtInProxy(name)))
    : nodeRows();
  return ruleTargetDirectory(groups, nodes.map(({ id, name, protocol }) => ({
    id, name, protocol: protocol || "", label: protocolName(protocol || "") || engines[config.engine],
  })), favorites);
}

function renderRuleTarget(selected) {
  const field = $("#custom-rule-target");
  if (selected !== undefined) field.value = selected;
  const control = $("#choose-rule-target");
  const label = field.value || "默认主代理";
  setText(control.querySelector("span"), label);
  control.title = label;
  control.setAttribute("aria-label", `指定策略组或出口，${label}`);
  setHidden($("#custom-rule-target-field"), $("#custom-rule-action").value !== "proxy");
}

async function editRuleTarget(control) {
  if (!config || pending || exiting) return;
  const id = control.dataset.ruleTarget;
  const editing = editingRuleID;
  const draft = !id || editing === id;
  const rule = id ? customRules().find((item) => item.id === id) : null;
  if (id && rule?.action !== "proxy") return;
  if (draft && ruleForm.elements.action.value !== "proxy") {
    notify("请先把正在编辑的规则设为「走代理」");
    return;
  }
  const selected = (draft ? ruleForm.elements.target.value : rule.target) || "";
  const scope = nodeScope;
  const target = await chooseRuleTarget({
    directory: currentRuleTargets(), source: `${engines[config.engine]} · ${activeNodeSourceName()}`,
    rule: draft ? null : rule, selected, showDialog,
  });
  if (target === undefined || target === selected || exiting) return;
  const current = id ? customRules().find((item) => item.id === id) : null;
  if (scope !== nodeScope || (target && !currentRuleTargets().byName.has(target)) ||
      editing !== editingRuleID || JSON.stringify(current) !== JSON.stringify(rule)) {
    notify("来源或规则已变化，请重新选择出口。", true);
    return;
  }
  if (draft) {
    renderRuleTarget(target);
    if (id) {
      $("#choose-rule-target").focus();
      notify("已填入编辑器，保存修改后生效。");
    }
    return;
  }
  const next = customRules().map((item) => item.id === id ? { ...item, target } : item);
  await perform(() => saveCustomRules(next, "规则出口已更新"), control);
}

$("#choose-rule-target").onclick = (event) => editRuleTarget(event.currentTarget);

async function saveCustomRules(next, message) {
  await api("custom-rules", { custom_rules: next });
  await refresh();
  if (message) notify(message);
}

function renderCustomRules() {
  if (!config || tab !== "rules") return;
  renderRuleTarget();
  const list = customRules();
  if (!list.length) customBrowser.reset();
  const selection = customBrowser.select(list);
  const { total, format } = selection;
  setText($("#custom-rule-count"), total === list.length ? String(list.length) : `${total} / ${list.length}`);
  setHidden($("#custom-rule-tools"), !list.length);
  setHidden($("#open-rule-check"), !list.length);
  if (ruleCheckDialog.open && checkedRules && checkedRules !== JSON.stringify([config.mode, list])) {
    resetRuleCheck();
    ruleCheckSummary.textContent = "规则或模式已更新，请重新检查。";
    ruleCheckSummary.hidden = false;
  }
  setHidden($("#clear-custom-rules"), !list.length);
  setText($("#clear-custom-rules"), total < list.length ? `清空全部 ${list.length} 条` : "清空自定义");
  renderRuleAdvice();
  const container = $("#custom-rule-list");
  const item = (rule) => {
    const id = escape(rule.id);
    const value = escape(rule.value);
    const position = rule.index + 1;
    return `<div class="custom-rule-row" data-enabled="${rule.enabled}" data-custom-rule-id="${id}" tabindex="-1">
      <div class="rule-start">
        <small class="rule-index">#${position}</small>
        <input type="checkbox" role="switch" data-rule-toggle="${id}" aria-label="启用规则 ${value}" ${rule.enabled ? "checked" : ""}>
      </div>
      <div class="rule-match">
        <code>${format(rule.value)}</code>
        <div class="custom-rule-type">
          <small>${format(ruleTypeNames[rule.type] || rule.type)}</small>
          ${rule.disabled ? badge("已停用") : ""}
          ${rule.overridden ? badge(`自定义 #${rule.priority + 1} 优先`, "warning-chip") : ""}
          ${rule.type === "process_name" && !clashEngine() ? badge("仅 Mihomo / sing-box", "warning-chip") : ""}
        </div>
      </div>
      <div class="rule-row-routing">
        <select class="rule-action-select" data-rule-action="${id}" data-action-kind="${escape(rule.action)}" aria-label="规则动作 ${value}">
          <option value="proxy"${rule.action === "proxy" ? " selected" : ""}>走代理</option>
          <option value="direct"${rule.action === "direct" ? " selected" : ""}>直连</option>
          <option value="reject"${rule.action === "reject" ? " selected" : ""}>拒绝</option>
        </select>
        ${rule.action === "proxy" ? `<button type="button" class="rule-target-button" data-rule-target="${id}" aria-haspopup="dialog"
          aria-label="指定策略组或出口，${value}，${escape(rule.target || "默认主代理")}" title="${escape(rule.target || "默认主代理")}">
          <span>${escape(rule.target || "默认主代理")}</span>${icon("search")}
        </button>` : ""}
      </div>
      <div class="rule-row-actions">
        <button type="button" class="quiet" data-rule-move="first" data-id="${id}" aria-label="置顶 ${value}" title="移至第一条"${position === 1 ? " disabled" : ""}>${icon("toTop")}</button>
        <button type="button" class="quiet" data-rule-move="up" data-id="${id}" aria-label="上移 ${value}" title="上移一位"${position === 1 ? " disabled" : ""}>${icon("up")}</button>
        <button type="button" class="quiet" data-rule-move="down" data-id="${id}" aria-label="下移 ${value}" title="下移一位"${position === list.length ? " disabled" : ""}>${icon("down")}</button>
        <button type="button" class="quiet" data-rule-edit="${id}" aria-label="编辑 ${value}" title="编辑匹配项与动作">${icon("edit")}</button>
        <button type="button" class="quiet destructive" data-rule-delete="${id}" aria-label="删除 ${value}" title="删除">${icon("trash")}</button>
      </div>
    </div>`;
  };
  const empty = list.length ? "没有匹配的规则。可减少关键词或清除筛选。" : "暂无自定义规则。在上方填写匹配内容即可添加。";
  const markup = selection.rows.map(item).join("") || `<p class="empty">${empty}</p>`;
  if (markup !== customRuleMarkup) {
    customRuleMarkup = markup;
    replaceMarkup(container, markup);
  }
}

let customRuleMarkup = "";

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

const delaySettings = bindDelaySettings({ perform, api, refresh, notify });

const ruleForm = $("#custom-rule-form");
const ruleEditPin = $("#rule-edit-pin");
ruleEditPin.onchange = renderRuleAdvice;
let editingRuleID = "";
let ruleDraftBeforeEdit;

function ruleDraft() {
  const fields = ruleForm.elements;
  return { type: fields.type.value, value: fields.value.value.trim(), action: fields.action.value,
    target: fields.action.value === "proxy" ? fields.target.value : "" };
}

function renderRuleAdvice() {
  const list = customRules();
  const draft = ruleDraft();
  const state = $("#rule-edit-state");
  const info = $("#custom-rule-advice");
  const editing = editingRuleID ? list.findIndex((rule) => rule.id === editingRuleID) : -1;
  setHidden(state, !editingRuleID);
  setHidden(ruleEditPin.closest("label"), editing <= 0);
  if (editingRuleID) {
    const position = editing > 0 && ruleEditPin.checked ? "保存后置于首位" : "保留当前优先级";
    setText(state.querySelector("strong"), editing < 0 ? "原规则已删除，请取消编辑" :
      `正在编辑 #${editing + 1} · ${position}${list[editing].enabled ? "" : " · 仍为停用状态"}`);
  }
  setText($("#rule-submit"), editingRuleID ? "保存修改" : "添加规则");
  let value = draft.value;
  if (["domain", "domain_suffix"].includes(draft.type)) {
    if (value.includes("://")) {
      try { value = new URL(value).hostname; } catch { /* The API validates the final input. */ }
    }
    value = value.toLowerCase().replace(/\.$/, "");
    if (draft.type === "domain_suffix") value = value.replace(/^\*?\./, "");
  } else if (draft.type === "domain_keyword") {
    value = value.toLowerCase();
  }
  const other = value ? list.findIndex((rule) => rule.id !== editingRuleID && rule.enabled &&
    rule.type === draft.type && rule.value === value) : -1;
  const note = other < 0 ? "" : editing >= 0 && !list[editing].enabled
    ? `相同匹配项已存在于 #${other + 1}，当前规则已停用。`
    : other < editing && !ruleEditPin.checked ? `相同匹配项已存在，#${other + 1} 会优先匹配。`
    : `相同匹配项已存在于 #${other + 1}，保存后这条规则将优先匹配。`;
  setText(info, note);
  setHidden(info, !note);
}

function applyRuleDraft(draft) {
  const fields = ruleForm.elements;
  fields.type.value = draft.type;
  fields.value.value = draft.value;
  fields.value.placeholder = ruleTypePlaceholders[draft.type] || "";
  fields.action.value = draft.action;
  ruleEditPin.checked = false;
  renderRuleTarget(draft.target || "");
  renderRuleAdvice();
}

function startRuleEdit(rule) {
  if (!editingRuleID) ruleDraftBeforeEdit = ruleDraft();
  editingRuleID = rule.id;
  applyRuleDraft(rule);
  $("#rule-edit-state").scrollIntoView({ block: "center" });
  ruleForm.elements.value.focus({ preventScroll: true });
}

function endRuleEdit() {
  editingRuleID = "";
  applyRuleDraft(ruleDraftBeforeEdit || { type: "domain_suffix", value: "", action: "proxy" });
  ruleDraftBeforeEdit = undefined;
}

$("#cancel-rule-edit").onclick = () => {
  const id = editingRuleID;
  endRuleEdit();
  const button = $(`[data-rule-edit="${CSS.escape(id)}"]`);
  (button || ruleForm.elements.value).focus();
};
ruleForm.oninput = renderRuleAdvice;
$("#custom-rule-type").onchange = (e) => {
  ruleForm.elements.value.placeholder = ruleTypePlaceholders[e.target.value] || "";
  renderRuleAdvice();
};
$("#custom-rule-action").onchange = () => renderRuleTarget();

ruleForm.onsubmit = (event) => {
  event.preventDefault();
  const draft = ruleDraft();
  if (!draft.value) return;
  const id = editingRuleID;
  const rules = customRules();
  if (id && !rules.some((rule) => rule.id === id)) return notify("原规则已删除，请取消编辑后重试。", true);
  const next = id ? rules.map((rule) => rule.id === id ? { ...rule, ...draft } : rule) : [{ ...draft, enabled: true }, ...rules];
  const pin = !!id && ruleEditPin.checked;
  if (pin) next.unshift(...next.splice(next.findIndex((rule) => rule.id === id), 1));
  perform(async () => {
    await saveCustomRules(next, pin ? "规则已更新并置顶" : id ? "规则已更新，原有优先级不变" : "已添加至自定义规则首位");
    if (id !== editingRuleID || (id && pin !== ruleEditPin.checked) || JSON.stringify(draft) !== JSON.stringify(ruleDraft())) return;
    if (id) {
      endRuleEdit();
      if (pin) {
        customBrowser.reset();
        renderCustomRules();
      }
      $(`[data-rule-edit="${CSS.escape(id)}"]`)?.focus({ preventScroll: true });
    } else {
      customBrowser.reset();
      ruleForm.elements.value.value = "";
      ruleForm.elements.target.value = "";
      renderCustomRules();
      ruleForm.elements.value.focus({ preventScroll: true });
    }
  }, event.submitter);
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
    e.target.value = customRules().find((rule) => rule.id === actionId)?.action || "";
    const next = customRules().map((r) => (r.id === actionId ? { ...r, action } : r));
    perform(() => saveCustomRules(next, "规则动作已更新"), e.target);
    return;
  }

});

$("#custom-rule-list").addEventListener("click", async (e) => {
  const target = e.target.closest("button[data-rule-target]");
  if (target) return editRuleTarget(target);
  const edit = e.target.closest("button[data-rule-edit]");
  if (edit) {
    const rule = customRules().find((item) => item.id === edit.dataset.ruleEdit);
    if (rule) startRuleEdit(rule);
    return;
  }
  const moveBtn = e.target.closest("button[data-rule-move]");
  if (moveBtn) {
    const id = moveBtn.dataset.id;
    const dir = moveBtn.dataset.ruleMove === "up" ? -1 : 1;
    const list = customRules().slice();
    const index = list.findIndex((r) => r.id === id);
    const target = moveBtn.dataset.ruleMove === "first" ? 0 : index + dir;
    if (index < 0 || target < 0 || target >= list.length) return;
    list.splice(target, 0, ...list.splice(index, 1));
    perform(async () => {
      await saveCustomRules(list, `规则已移至第 ${target + 1} 位`);
      customBrowser.reveal(id);
      renderCustomRules();
      const row = $(`[data-custom-rule-id="${CSS.escape(id)}"]`);
      row?.focus({ preventScroll: true });
      row?.scrollIntoView({ block: "nearest" });
    }, moveBtn);
    return;
  }
  const delBtn = e.target.closest("button[data-rule-delete]");
  if (delBtn) {
    const id = delBtn.dataset.ruleDelete;
    const rule = customRules().find((item) => item.id === id);
    if (!rule || !await askConfirm({
      title: "删除这条规则？",
      message: `${ruleTypeNames[rule.type] || rule.type} · ${rule.value} · ${ruleActions[rule.action]}`,
      confirmLabel: "删除规则", danger: true,
    })) return;
    const list = customRules();
    if (JSON.stringify(rule) !== JSON.stringify(list.find((item) => item.id === id))) {
      return notify("规则已变更，请重新确认。", true);
    }
    perform(async () => {
      await saveCustomRules(list.filter((item) => item.id !== id), "规则已删除");
      if (editingRuleID === id) endRuleEdit();
    }, delBtn);
  }
});

$("#clear-custom-rules").onclick = async (e) => {
  const control = e.currentTarget;
  const rules = customRules();
  if (!await askConfirm({
    title: "清空自定义规则？",
    message: `将移除全部 ${rules.length} 条自定义规则，包括筛选范围外的规则。订阅分流规则不受影响。`,
    confirmLabel: "清空自定义", danger: true,
  })) return;
  if (JSON.stringify(rules) !== JSON.stringify(customRules())) return notify("规则列表已变更，请重新确认。", true);
  perform(async () => {
    await saveCustomRules([], "已清空自定义规则");
    if (editingRuleID) endRuleEdit();
  }, control);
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

const ruleCheckDialog = $("#rule-check-dialog");
const ruleCheckInput = $("#rule-check-input");
const ruleCheckSummary = $("#rule-check-summary");
const ruleCheckRows = $("#rule-check-rows");
const ruleCheckSubmit = $("#rule-check-submit");
let ruleCheckRequest;
let checkedRules;

function resetRuleCheck() {
  ruleCheckRequest?.abort();
  ruleCheckRequest = undefined;
  checkedRules = undefined;
  ruleCheckRows.replaceChildren();
  ruleCheckRows.hidden = ruleCheckSummary.hidden = true;
  ruleCheckInput.removeAttribute("aria-invalid");
  ruleCheckSummary.removeAttribute("data-error");
  ruleCheckSubmit.disabled = !ruleCheckInput.value.trim();
  setText(ruleCheckSubmit, "检查");
}

function showRuleCheckError(message) {
  ruleCheckInput.setAttribute("aria-invalid", "true");
  ruleCheckSummary.toggleAttribute("data-error", true);
  ruleCheckSummary.textContent = message;
  ruleCheckSummary.hidden = false;
  ruleCheckInput.focus();
}

// Strip paths and query strings inside the web view. Only the host is sent to the local app.
function ruleCheckHost(input) {
  let value = input.trim();
  if (value.includes("://")) {
    if (!subscriptionAddress(value, "mihomo")) return;
    value = new URL(value).hostname;
  }
  const parsed = quickRuleForHost(value);
  if (parsed?.type === "ip_cidr") return parsed.value.split("/")[0];
  if (parsed && !/^[\d.]+$/u.test(parsed.value)) return parsed.value;
}

function renderRuleCheck(result) {
  const ids = new Set(result.matches);
  const hits = customRules().map((rule, index) => ({ rule, index })).filter(({ rule }) => ids.has(rule.id));
  const first = hits.find(({ rule }) => rule.enabled);
  const headline = first ? `首条启用规则 #${first.index + 1} · ${ruleActions[first.rule.action]}`
    : hits.length ? "匹配的规则均已停用" : "没有匹配的自定义规则";
  const detail = result.local ? "本地地址受局域网保护，实际连接优先直连。"
    : config.mode !== "rule" ? `当前为${modes[config.mode]}，切换至规则分流后才按列表匹配。`
    : first ? "实际连接还受绕过列表和内核策略影响。" : "后续由订阅规则或兜底策略决定。";
  ruleCheckSummary.innerHTML = `<strong>${escape(headline)}</strong><span class="small">${escape(detail)}</span>`;
  ruleCheckSummary.hidden = false;
  const tones = { proxy: "active", reject: "danger-chip", direct: "good-chip" };
  ruleCheckRows.innerHTML = hits.map(({ rule, index }) => `
    <button type="button" data-check-rule="${escape(rule.id)}" ${index === first?.index ? "data-first" : ""} title="编辑规则">
      <span>
        <small>#${index + 1} · ${escape(ruleTypeNames[rule.type])}</small>
        <code>${escape(rule.value)}</code>
        ${rule.target ? `<small>目标 · ${escape(rule.target)}</small>` : ""}
      </span>
      ${rule.enabled ? badge(ruleActions[rule.action], tones[rule.action]) : badge("已停用")}
      ${icon("edit")}
    </button>`).join("");
  ruleCheckRows.hidden = !hits.length;
  ruleCheckRows.scrollTop = 0;
}

$("#open-rule-check").onclick = () => {
  ruleCheckInput.value = "";
  resetRuleCheck();
  showDialog(ruleCheckDialog);
  ruleCheckInput.focus();
};
$("#close-rule-check").onclick = () => ruleCheckDialog.close();
ruleCheckDialog.addEventListener("close", () => {
  if (ruleCheckDialog.open) return;
  ruleCheckInput.value = "";
  resetRuleCheck();
});
ruleCheckInput.oninput = resetRuleCheck;
$("#rule-check-form").onsubmit = async (event) => {
  event.preventDefault();
  resetRuleCheck();
  const host = ruleCheckHost(ruleCheckInput.value);
  if (!host) return showRuleCheckError("请输入单个域名、IP 或不含账号密码的 HTTP(S) 网址。");
  ruleCheckInput.value = host;
  const request = new AbortController();
  ruleCheckRequest = request;
  checkedRules = JSON.stringify([config.mode, customRules()]);
  ruleCheckSubmit.disabled = true;
  setText(ruleCheckSubmit, "检查中…");
  try {
    const result = await api("rules/check", { host }, request.signal);
    if (request.signal.aborted || !ruleCheckDialog.open) return;
    renderRuleCheck(result);
  } catch {
    if (!request.signal.aborted) showRuleCheckError("检查未完成，请核对域名或 IP 后重试。");
  } finally {
    if (ruleCheckRequest === request) {
      ruleCheckRequest = undefined;
      ruleCheckSubmit.disabled = false;
      setText(ruleCheckSubmit, "检查");
    }
  }
};
ruleCheckRows.onclick = (event) => {
  const id = event.target.closest("[data-check-rule]")?.dataset.checkRule;
  const rule = id && customRules().find((item) => item.id === id);
  if (!rule) return;
  ruleCheckDialog.close();
  startRuleEdit(rule);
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
let logsSince;
let visibleLogs = [];
let lastLogMarkup;
const logLevels = all("#log-level button");
const logLabels = new Map(logLevels.map((control) => [control.dataset.level, control.textContent]));

const logAdvice = [
  [/address already in use|端口.*(?:占用|冲突)|监听中断/i, "本地端口", "检查监听端口是否被占用，必要时改用空闲端口。", "overview"],
  [/HTTP 407|407 proxy|认证失败|authentication failed/i, "认证失败", "检查节点凭据及订阅有效期，再尝试同步订阅。", "subscriptions"],
  [/DNS|no such host|域名解析/i, "域名解析", "检查当前网络和 DNS 设置，可在「连通检测」追踪出错的域名。", "site-probes"],
  [/TLS|x509|证书/i, "TLS 握手", "检查系统时间、证书和节点的服务器名称。", "profiles"],
  [/timeout|timed out|deadline exceeded|超时/i, "请求超时", "先确认网络可用，再试其他节点或重测异常站点。", "site-probes"],
  [/connection refused|network is unreachable|网络不可达|连接被拒绝|当前节点连续两次探测失败/i, "无法建立连接", "检查网络及节点地址和端口，或在「连通检测」对比其他节点。", "profiles"],
  [/同步失败|订阅更新失败|提供者更新异常/i, "订阅同步", "确认订阅来源和到期时间，再单独同步该订阅。", "subscriptions"],
  [/意外退出|启动本地代理失败/i, "代理启动", "检查内核版本和本地监听设置，确认后再尝试启动。", "settings"],
];

const remedies = {
  profiles: "检查节点", subscriptions: "管理订阅", settings: "检查设置",
  overview: "查看端口", "site-probes": "连通检测",
};

function openRemedy(view, conflictPort) {
  if (view === "site-probes" && probeView !== "current-probe-view") {
    $('#probe-views [aria-controls="current-probe-view"]').click();
  }
  activate(view);
  if (view === "overview") {
    const form = $("#ports");
    form.closest("details").open = true;
    const field = form.elements[conflictPort === config.socks_port ? "socks_port" : "http_port"];
    const target = field.disabled ? form.closest("details").querySelector("summary") : field;
    target.focus({ preventScroll: true });
    if (!field.disabled) field.select();
    form.scrollIntoView({ block: "center" });
    return;
  }
  $("#tab-" + view).focus();
}

function renderFault(switching) {
  const fault = status.fault || "";
  setHidden($("#fault-box"), !fault);
  setText($("#fault"), fault);
  const recovery = $("#fault-actions");
  setHidden(recovery, !fault || switching);
  if (!fault) return;
  const port = status.conflict_port;
  const match = logAdvice.find(([pattern]) => pattern.test(fault));
  const view = status.port_conflict ? "overview" : match?.[3];
  const portName = port === config.socks_port ? "SOCKS5" : port === config.http_port ? "HTTP" : "";
  setText($("#fault-title"), status.port_conflict ? (portName ? `${portName} 端口占用` : "监听端口占用")
    : match?.[1] || (status.running ? "代理运行异常" : "代理未能启动"));
  const remedy = $("#fault-remedy");
  setHidden(remedy, !view);
  if (view) {
    setText(remedy, status.port_conflict && !status.running ? "修改端口" : remedies[view]);
    remedy.onclick = () => openRemedy(view, port);
  }
  setHidden($("#retry-proxy"), status.running);
  const supportsHTTPS = config.mode === "direct" || config.profiles.some(node => (node.feed || "") === activeNodeFeedId());
  setHidden($("#fallback"), status.running || status.port_conflict || config.engine === "https" || !supportsHTTPS);
}

function showControlError(message) {
  setText($("#fault-title"), "无法连接本地控制服务");
  setText($("#fault"), message);
  setHidden($("#fault-actions"), true);
  setHidden($("#fault-box"), false);
}

function latestLogIssue(entries) {
  const log = entries.find(({ level }) => level === "ERROR" || level === "WARN");
  if (!log) return;
  const match = logAdvice.find(([pattern]) => pattern.test(log.message));
  if (match) return { title: match[1], advice: match[2], view: match[3], time: logTime(log.at) };
}

function logTime(value) {
  return new Date(value).toLocaleTimeString(undefined, { hour12: false });
}

function renderLogs() {
  const level = $("#log-level [aria-pressed=true]").dataset.level;
  const terms = $("#log-search").value.trim().toLowerCase().split(/\s+/u).filter(Boolean);
  const filtered = !!(terms.length || level || logsSince);
  const counts = new Map();
  const matches = logs.filter((log) => {
    if (logsSince && Date.parse(log.at) < logsSince) return false;
    if (terms.length) {
      const text = `${log.level} ${logLabels.get(log.level) || ""} ${log.target || ""} ${log.message}`.toLowerCase();
      if (!terms.every((term) => text.includes(term))) return false;
    }
    counts.set(log.level, (counts.get(log.level) || 0) + 1);
    return true;
  });
  logLevels.forEach((control) => {
    const kind = control.dataset.level;
    const count = kind ? counts.get(kind) || 0 : matches.length;
    setText(control, `${logLabels.get(kind)} ${count}`);
    control.toggleAttribute("data-has-logs", count > 0);
  });
  visibleLogs = matches.filter((log) => !level || log.level === level).reverse();
  const issue = latestLogIssue(visibleLogs);
  $("#log-advice").hidden = !issue;
  if (issue) {
    $("#log-advice-label").textContent = `最近异常 · ${issue.title} · ${issue.time}`;
    $("#log-advice-text").textContent = issue.advice;
    const action = $("#log-advice-action");
    action.textContent = remedies[issue.view];
    action.onclick = () => openRemedy(issue.view, status.conflict_port);
  }
  $("#log-count").textContent = `显示 ${visibleLogs.length} / ${logs.length} 条`;
  $("#log-paused").hidden = !logsPaused;
  $("#log-reset").hidden = !filtered;
  $("#log-since").setAttribute("aria-pressed", String(!!logsSince));
  $("#log-since").textContent = logsSince ? `${logTime(logsSince)} 起 · 重置` : "从现在看";
  $("#clear-logs").disabled = !logs.length;
  const empty = logsSince ? "所选时间内还没有匹配的记录。" : filtered ? "没有匹配的日志。可更换关键词或清除筛选。" :
    logsPaused ? "列表已暂停，继续刷新以查看新日志。" : "暂无日志。启动代理后，运行信息会显示在这里。";
  const markup = visibleLogs.map((log) => `
    <div class="log"><time title="${escape(dateTime(log.at))}">${escape(logTime(log.at))}</time>
      <span class="level" data-level="${escape(log.level)}">${escape(log.level)}</span>
      <span>${formatLog(log.message)}${log.target ? ` <code>${escape(log.target)}</code>` : ""}</span></div>`,
  ).join("") || `<p class="empty">${empty}</p>`;
  if (lastLogMarkup !== markup) {
    $("#log-list").innerHTML = markup;
    lastLogMarkup = markup;
  }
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

function setLogsPaused(paused) {
  logsPaused = paused;
  const control = $("#pause-logs");
  control.setAttribute("aria-pressed", String(paused));
  control.querySelector("span").textContent = paused ? "继续刷新" : "暂停刷新";
  if (paused) logsRequest = undefined;
  else if (config) pollLogs()?.catch((err) => notify(err.message, true));
  renderLogs();
}

function resetLogFilters() {
  logsSince = undefined;
  $("#log-search").value = "";
  logLevels.forEach((control) => control.setAttribute("aria-pressed", String(!control.dataset.level)));
  renderLogs();
}

$("#pause-logs").onclick = () => setLogsPaused(!logsPaused);
$("#log-level").onclick = (event) => {
  const selected = event.target.closest("button[data-level]");
  if (!selected) return;
  logLevels.forEach((control) => control.setAttribute("aria-pressed", String(control === selected)));
  renderLogs();
};
$("#log-search").oninput = renderLogs;
$("#log-since").onclick = () => {
  logsSince = logsSince ? undefined : Date.now();
  if (logsSince && logsPaused) setLogsPaused(false);
  else renderLogs();
};
$("#log-reset").onclick = () => {
  resetLogFilters();
  $("#log-search").focus();
};
$("#fault-logs").onclick = () => {
  resetLogFilters();
  if (logsPaused) setLogsPaused(false);
  activate("logs");
  $("#tab-logs").focus();
};
$("#clear-logs").onclick = async (e) => {
  const opener = e.currentTarget;
  if (!await askConfirm({ title: "清空全部日志？", message: "这会清除本机所有运行日志，包括筛选范围外的记录。",
    confirmLabel: "清空日志", danger: true })) return;
  await perform(async () => {
    logsRequest = undefined;
    await api("clear-logs", {});
    logs = [];
    resetLogFilters();
    setLogsPaused(false);
  }, opener);
  opener.disabled = !logs.length;
};

const reportDialog = $("#report-dialog");
let reportPreview;
function logSummary() {
  const count = (level) => visibleLogs.filter((item) => item.level === level).length;
  const lines = [
    `FlyxMesh ${isMacOS ? "macOS" : isWindows ? "Windows" : "桌面端"} ${appVersion}`.trim(),
    [engines[config?.engine], modes[config?.mode], statuses[status?.state]].filter(Boolean).join(" · "),
    `日志记录 ${visibleLogs.length}`,
    `错误 ${count("ERROR")} · 警告 ${count("WARN")}`,
  ];
  const issue = latestLogIssue(visibleLogs);
  if (issue) lines.push("最近异常 · " + issue.title);
  return lines.join("\n");
}

function renderReport(details) {
  const content = $("#report-content");
  const data = details ? reportPreview.details : reportPreview.brief;
  $("#report-brief").setAttribute("aria-pressed", String(!details));
  $("#report-details").setAttribute("aria-pressed", String(details));
  $("#report-copy").textContent = details ? "复制完整诊断" : "复制摘要";
  $("#report-copy").disabled = !data;
  $("#report-note").textContent = details
    ? "包含内核版本和全部日志中的脱敏系统事件，不受当前筛选影响。分享前请检查。"
    : "只包含运行状态、当前筛选统计和异常分类。";
  content.textContent = data || reportPreview.error || "正在读取本地诊断信息…";
  content.scrollTop = 0;
}

$("#diagnostics").onclick = () => {
  reportPreview = { brief: logSummary() };
  renderReport(false);
  $("#report-dialog .dialog-notice").hidden = true;
  showDialog(reportDialog);
};
$("#report-brief").onclick = () => renderReport(false);
$("#report-details").onclick = async () => {
  const current = reportPreview;
  if (current.error) current.error = "";
  renderReport(true);
  if (current.details || current.loading) return;
  current.loading = true;
  try {
    current.details = await api("diagnostics");
  } catch {
    current.error = "无法读取诊断信息，请点「完整诊断」重试。";
  } finally {
    current.loading = false;
    if (reportPreview === current && $("#report-details").getAttribute("aria-pressed") === "true") renderReport(true);
  }
};
$("#report-close").onclick = () => reportDialog.close();
reportDialog.addEventListener("close", () => {
  if (reportDialog.open) return;
  reportPreview = undefined;
  $("#report-content").textContent = "";
});
$("#report-copy").onclick = async () => {
  try {
    await navigator.clipboard.writeText($("#report-content").textContent);
    reportDialog.close();
    notify("已复制预览内容");
  } catch {
    notify("复制失败，请在预览中选中文本后手动复制。", true);
  }
};

let clashProxies = Object.create(null);
let clashPreview = Object.create(null);
let expandedPolicies;
const filterExpansion = new Map();
let filterExpansionKey;
const policyCards = new Map();
let policyCardId = 0;
let nodeScope = 0;
let clashKey;
let clashTraffic = null;
let trafficRevision;
const trafficLimit = 31;
const trafficHistory = [];
let trafficSampleTime = 0;
let trafficChannel = "";
let inspectedTime;
let trafficReview;
let trafficDrag;
let clashRequest;
let clashProxyRevision = -1;
let feedRulesData = null;
let feedRulesKey = "";
let feedRulesRequest = null;
let xrayNodes = [];
let httpsNodes = [];
let nodeNumbers = new Map();
let xrayNodeIDs = new Set();
let xrayActive = "";
let xrayProxies = Object.create(null);
let xrayMainGroup = "";
let xrayGeoAssets = {};
let byDelay = false;
let byNode = false;
let nodeFilter = "all";
let favorites = new Set();
let favoriteOnly = false;
let addedOnly = false;

const nodeGrids = new WeakMap();
let nodeRenderTimer;
const latencies = new Map();
const bandwidths = new Map();
let bandwidthRequest;
const testing = new Set();
let nodeBatch;
let nodeTestPool = { queue: [], active: 0 };
let nodeTestController = new AbortController();
const testKey = (scope, id) => `${scope}\n${id}`;

function clashEngine() {
  return ["mihomo", "singbox"].includes(config?.engine);
}

function activeNodeFeedId() {
  return config.active_feed_id || "";
}

function policyProxies() {
  return config?.engine === "xray" ? xrayProxies : clashProxies;
}

function policyMemberId(name) {
  return config.engine === "xray" ? xrayProxies[name]?.node_id : name;
}

function policyDelayIDs(name) {
  const { delayTargets } = currentNodeList();
  if (delayTargets.has(name)) return delayTargets.get(name);
  const table = policyProxies();
  const clash = clashEngine();
  const ids = new Set();
  const seen = new Set();
  const pending = [name];
  while (pending.length) {
    const member = pending.pop();
    if (seen.has(member)) continue;
    seen.add(member);
    const proxy = table[member];
    if (clash && proxy && !proxy.all?.length && !builtInProxy(member)) ids.add(member);
    if (proxy?.node_id) ids.add(proxy.node_id);
    for (const child of proxy?.all || []) pending.push(child);
  }
  const targets = [...ids];
  delayTargets.set(name, targets);
  return targets;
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
  const { groups, table } = currentNodeList();
  return groups.map((name) => [name, table[name]]).sort(([a, left], [b, right]) =>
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

let cachedNodeList;
function currentNodeList() {
  const clash = clashEngine();
  const source = clash ? null : config?.engine === "xray" ? xrayNodes : httpsNodes;
  const table = policyProxies();
  const cached = cachedNodeList;
  const sameSource = cached?.scope === nodeScope && cached.source === source;
  if (sameSource && cached.table === table) return cached;
  const names = Object.keys(table);
  if (sameSource && clash && samePolicyLayout(cached.table, cached.rows, table, names)) {
    cached.table = table; // selections and history are always read from the live table
    return cached;
  }
  const rows = source || clashRows(names);
  const realNodes = [], realIDs = new Set(), byID = new Map();
  for (const node of rows) {
    if (!byID.has(node.id)) byID.set(node.id, node);
    if (isNode(node.id)) {
      realIDs.add(node.id);
      realNodes.push(node);
    }
  }
  cachedNodeList = {
    scope: nodeScope, source, table, rows, realNodes, realIDs, byID,
    groups: names.filter((name) => table[name].all?.length),
    members: new Map(), delayTargets: new Map(),
  };
  return cachedNodeList;
}

function nodeRows() {
  return currentNodeList().rows;
}

function policyMembers(list, name) {
  if (!list.members.has(name)) {
    const xray = config.engine === "xray";
    list.members.set(name, list.table[name].all.map((member) => {
      const id = policyMemberId(member) || "";
      const node = list.byID.get(id);
      if (!xray) return node || { id, name: member };
      return { ...node, id, member, name: member, protocol: list.table[member]?.type || node?.protocol };
    }));
  }
  return list.members.get(name);
}

function nodeTitle(node) {
  return numberedName(node.name, nodeNumbers.get(node.id));
}

function duplicateEndpoint(node, showAll = false) {
  if ((!showAll && !nodeNumbers.has(node.id)) || !node.host || /[@/?#\\]/.test(node.host)) return "";
  const host = node.host.includes(":") && !node.host.startsWith("[") ? `[${node.host}]` : node.host;
  return node.port ? `${host}:${node.port}` : host;
}

function clashRows(names) {
  return names.map((name) => ({ id: name, name, protocol: clashProxies[name]?.type }));
}

function selectNode(id, group, member, el) {
  if (pending || isSwitching() || exiting) return;
  const scope = nodeScope;
  const feed_id = activeNodeFeedId();
  if (group != null) {
    const policy = policyProxies()[group];
    const name = clashEngine() ? id : member;
    if (!isSelector(policy) || !policy.all?.includes(name) || (policyMemberId(name) ?? "") !== id) {
      notify("策略组已变化，请重新选择。", true);
      return;
    }
    return perform(async () => {
      const clash = clashEngine();
      await api(clash ? "mihomo-select" : "xray-group-select", { group, name, feed_id });
      if (scope !== nodeScope) return;
      if (clash) {
        clashRequest?.controller.abort();
        clashRequest = null;
        clashProxyRevision = -1;
        if (clashProxies[group]) clashProxies[group].now = name;
      }
      await refresh();
      notify(status.running ? `已切换「${group}」` : `已保存「${group}」的节点选择`);
    }, el);
  }
  if (!clashEngine()) {
    const action = config.engine === "xray" ? "xray-select" : "select";
    return perform(() => command(action, { id, feed_id }, "已切换节点"), el);
  }
}

async function openNodeGroups(id, el) {
  if (pending || isSwitching() || !isNode(id)) return;
  const scope = nodeScope;
  const mode = config.mode;
  const choices = [];
  const node = config.engine === "xray" ? xrayNodes.find(row => row.id === id)?.name : id;
  if (!node) return;
  if (config.engine === "xray" && mode === "global") {
    const current = id === xrayActive;
    const main = xrayProxies[xrayMainGroup];
    const shared = isSelector(main) && main.all?.some(member => policyMemberId(member) === id);
    choices.push({ title: "全局节点", detail: current ? "已选中此节点"
      : shared ? `设为全局节点，同时切换「${xrayMainGroup}」` : "设为全局节点", current, enabled: !current });
  }
  for (const [group, policy] of groupEntries()) {
    const member = policy.all.find(name => policyMemberId(name) === id);
    if (member == null) continue;
    const current = policy.now === member;
    const automatic = !isSelector(policy);
    const detail = automatic ? `${policyTypes.get(policy.type?.toLowerCase()) || "自动选择"} · 由内核管理`
      : current ? "已选中此节点" : policy.now ? `当前 · ${flaggedName(policy.now)}` : "尚未选择";
    choices.push({ group, member, current, detail, title: group, enabled: !current && !automatic });
  }
  const choice = await chooseNodeGroup({ node: flaggedName(node), choices, showDialog });
  if (!choice) return;
  if (scope !== nodeScope || mode !== config.mode || !isNode(id) || isSwitching()) {
    notify("节点或模式已变化，请重新选择。", true);
    return;
  }
  selectNode(id, choice.group, choice.member, el);
}

const quickNodesDialog = $("#quick-nodes-dialog");
const quickNodeList = $("#quick-node-list");
const quickNodeSearch = $("#quick-node-search");
let quickNodes;

function quickSourceMatches(group) {
  return quickNodes && quickNodes.scope === nodeScope && quickNodes.mode === config.mode &&
    quickNodes.group === group && (!group || isSelector(policyProxies()[group]));
}

function openQuickNodes() {
  if (pending || isSwitching() || quickNodesDialog.open) return;
  const group = clashEngine() || xrayPolicyActive() ? mainPolicyGroup(groupEntries()) : "";
  const policy = policyProxies()[group];
  const current = currentNodeId(group);
  const members = new Map();
  if (isSelector(policy)) {
    for (const name of policy.all) {
      const id = policyMemberId(name);
      if (isNode(id) && !members.has(id)) members.set(id, name);
    }
  }
  const rows = nodeRows().filter(node => group ? members.has(node.id) : !clashEngine() && isNode(node.id));
  if (config.mode === "direct" || !rows.some(node => node.id !== current)) return activate("profiles");
  // Freeze the order for this visit. Live measurements and starring a node should not move the click target.
  const ranked = rows.map(node => {
    const result = latencyFor(nodeScope, node.id);
    return { node, priority: node.id === current ? 0 : favorites.has(node.id) ? 1 : 2,
      delay: result?.error ? Infinity : result?.latency_ms ?? Number.MAX_SAFE_INTEGER };
  }).sort((a, b) => a.priority - b.priority || a.delay - b.delay);
  quickNodes = { scope: nodeScope, mode: config.mode, group, members, rows: ranked.map(row => row.node) };
  $("#open-nodes").focus({ preventScroll: true });
  setText($("#quick-node-scope"), [engines[config.engine], group || activeNodeSourceName()].join(" · "));
  quickNodeSearch.value = "";
  quickNodeSearch.parentElement.hidden = rows.length <= 8;
  renderQuickNodes();
  showDialog(quickNodesDialog);
  quickNodeList.scrollTop = 0;
}

function renderQuickNodes() {
  if (!quickNodes) return;
  const { rows, scope, group } = quickNodes;
  const query = quickNodeSearch.value.trim().toLocaleLowerCase();
  const terms = query.split(/\s+/u).filter(Boolean);
  const matches = terms.length ? rows.filter(node => matchesNodeTerms(node, terms)) : rows;
  const current = currentNodeId(group);
  setText($("#quick-node-summary"), `${matches.length} / ${rows.length} 个节点`);
  const page = nodePage(quickNodeList, matches, query, current, () => {
    renderQuickNodes();
    quickNodeList.scrollTop = 0;
  });
  replaceMarkup(quickNodeList, page.map(node => {
    const selected = node.id === current;
    const title = nodeTitle(node);
    const detail = [protocolName(node.protocol), node.line_type, duplicateEndpoint(node)].filter(Boolean).join(" · ");
    return `<div class="quick-node${selected ? " selected" : ""}">
      <button type="button" class="quiet quick-choice" data-id="${escape(node.id)}" data-action="quick-choose" aria-pressed="${selected}">
        <span><strong>${flagMarkup(title)}</strong><span class="small">${escape(detail)}${selected ? " <b>✓ 当前</b>" : ""}</span></span>
        ${latencyMarkup(scope, node.id)}
      </button>${favoriteButton(node.id, title)}
    </div>`;
  }).join("") || '<p class="empty">没有匹配的节点，试试更短的关键词。</p>');
}

quickNodeSearch.oninput = () => {
  renderQuickNodes();
  quickNodeList.scrollTop = 0;
};
quickNodesDialog.querySelector(".close-dialog").onclick = () => quickNodesDialog.close();
$("#quick-node-all").onclick = () => activate("profiles");
quickNodesDialog.onkeydown = (event) => {
  if (event.isComposing || event.altKey || event.ctrlKey || event.metaKey) return;
  const target = event.target.closest(".quick-choice");
  if (event.target !== quickNodeSearch && !target) return;
  const buttons = all("#quick-node-list .quick-choice");
  if (!buttons.length) return;
  if (event.key === "Enter" && event.target === quickNodeSearch && buttons.length === 1) {
    event.preventDefault();
    buttons[0].click();
  } else if (["ArrowUp", "ArrowDown"].includes(event.key)) {
    event.preventDefault();
    const position = buttons.indexOf(target);
    const offset = event.key === "ArrowDown" ? 1 : -1;
    buttons[position < 0 && offset < 0 ? buttons.length - 1 : (position + offset + buttons.length) % buttons.length].focus();
  }
};
quickNodesDialog.addEventListener("close", () => {
  if (quickNodesDialog.open) return;
  quickNodes = null;
  quickNodeSearch.value = "";
  nodePage(quickNodeList, [], "", null, renderQuickNodes);
  quickNodeList.replaceChildren();
});

function activeNodeSourceName() {
  return config.feeds.find((feed) => feed.id === activeNodeFeedId())?.name ?? "手动节点";
}

function resetNodeFilters() {
  $("#node-search").value = "";
  nodeFilter = "all";
  favoriteOnly = false;
  addedOnly = false;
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

const protocolNames = new Map(Object.entries({
    https: "HTTPS", http: "HTTP", socks: "SOCKS5", socks5: "SOCKS5", shadowsocks: "SS",
    hysteria2: "Hysteria2", anytls: "AnyTLS", selector: "Selector", urltest: "URLTest",
    direct: "直连", reject: "拒绝", fallback: "Fallback", "load-balance": "Load Balance", loadbalance: "Load Balance",
}));

function protocolName(type = "") {
  return protocolNames.get(type.toLowerCase()) || type.toUpperCase();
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
  const detail = ["fast", "medium", "slow"].includes(speed) ? `${title} · ${delayMethod(config.engine).detail}` : title;
  return `<span class="latency" data-speed="${speed}" title="${escape(detail)}">${escape(value)}</span>`;
}

const trafficPlot = $("#traffic-chart svg");
const channels = ["down", "up"];

function clearTraffic() {
  clashTraffic = null;
  clearTrafficSamples();
}

function clearTrafficSamples() {
  trafficHistory.length = 0;
  trafficSampleTime = 0;
  inspectedTime = undefined;
  trafficReview = undefined;
  trafficDrag = undefined;
  trafficChannel = "";
  $("#traffic-chart").hidden = true;
  $("#traffic-chart").classList.remove("reviewing");
  $("#traffic-live").hidden = true;
  $("#traffic-empty").hidden = false;
  for (const metric of all("button.metric")) {
    metric.disabled = true;
    metric.setAttribute("aria-pressed", "false");
    metric.querySelector("small").hidden = true;
  }
}

function recordTraffic(traffic) {
  if (!Number.isFinite(traffic?.up) || !Number.isFinite(traffic.down)) {
    clearTrafficSamples();
    return;
  }
  const now = Date.now();
  // Don't connect two samples across a suspended window or a different session.
  if (trafficSampleTime && (now - trafficSampleTime > usageFreshness || now < trafficSampleTime)) clearTrafficSamples();
  if (now - trafficSampleTime < 1500) return;
  trafficSampleTime = now;
  trafficHistory.push({ up: Math.max(0, traffic.up), down: Math.max(0, traffic.down), time: now });
  if (trafficHistory.length > trafficLimit) trafficHistory.shift();
  if (trafficHistory.length > 1 && !trafficReview) drawTraffic();
}

function trafficX(samples, sample) {
  return 540 * (sample.time - samples[0].time) / (samples.at(-1).time - samples[0].time);
}

function drawTraffic() {
  const samples = trafficReview?.samples ?? trafficHistory;
  const last = samples.length - 1;
  if (last < 1) return;
  const peak = (channel) => Math.max(...samples.map((sample) => sample[channel]));
  const max = Math.max(1024, ...(trafficChannel ? [trafficChannel] : channels).map(peak));
  for (const channel of channels) {
    const metric = $(`.metric[data-channel="${channel}"]`);
    metric.disabled = false;
    metric.setAttribute("aria-pressed", String(channel === trafficChannel));
    const label = channel === "up" ? "上传" : "下载";
    metric.title = channel === trafficChannel ? "显示上传和下载" : `只看${label}曲线`;
    const peakLabel = $(`#peak-${channel}`);
    peakLabel.hidden = false;
    peakLabel.textContent = `峰值 ${bytes(peak(channel))}/s`;
    const points = samples.map((sample) => [
      Number(trafficX(samples, sample).toFixed(2)), Number((62 - 59 * sample[channel] / max).toFixed(2)),
    ]);
    let line = `M${points[0].join(" ")}`;
    for (let i = 1; i < points.length; i++) {
      const [x0, y0] = points[i - 1];
      const [x, y] = points[i];
      const mid = ((x0 + x) / 2).toFixed(2);
      line += ` C${mid} ${y0} ${mid} ${y} ${x} ${y}`;
    }
    const visible = !trafficChannel || channel === trafficChannel;
    $(`#traffic-${channel}-line`).setAttribute("d", visible ? line : "");
    $(`#traffic-${channel}-fill`).setAttribute("d", visible ? `${line} V64 H0 Z` : "");
  }
  $("#traffic-empty").hidden = true;
  $("#traffic-chart").hidden = false;
  trafficPlot.setAttribute("aria-valuemax", last);
  inspectTraffic(trafficReview?.index ?? samples.findIndex((sample) => sample.time === inspectedTime));
}

function displayRates() {
  const recent = !trafficSampleTime || Date.now() - trafficSampleTime <= usageFreshness;
  const live = recent && status.running && !isSwitching() ? (clashEngine() ? clashTraffic?.traffic : status.traffic) : null;
  const sample = trafficReview?.samples[trafficReview.index] ?? live;
  for (const channel of channels) {
    const rate = sample?.[channel];
    const label = rate == null ? "—" : `${bytes(rate)}/s`;
    const target = $(`#speed-${channel}`);
    if (target.textContent !== label) target.textContent = label;
  }
}

function inspectTraffic(index) {
  const samples = trafficReview?.samples ?? trafficHistory;
  if (samples.length < 2) return;
  const point = samples[index];
  inspectedTime = point?.time;
  const cursor = $("#traffic-cursor");
  cursor.setAttribute("visibility", point ? "visible" : "hidden");
  if (point) {
    cursor.setAttribute("transform", `translate(${trafficX(samples, point)} 0)`);
    const max = Math.max(1024, ...samples.map((sample) => trafficChannel
      ? sample[trafficChannel] : Math.max(sample.up, sample.down)));
    for (const channel of channels) {
      const dot = cursor.querySelector(`[data-channel="${channel}"]`);
      dot.setAttribute("visibility", !trafficChannel || channel === trafficChannel ? "visible" : "hidden");
      dot.setAttribute("transform", `translate(0 ${62 - 59 * point[channel] / max})`);
    }
  } else {
    // An explicit child visibility overrides the SVG group's inherited value.
    for (const dot of cursor.querySelectorAll("[data-channel]")) dot.removeAttribute("visibility");
  }
  const sample = point || samples.at(-1);
  const time = new Date(sample.time).toLocaleTimeString("zh-CN", { hour12: false });
  const detail = `${time} · ↓ ${bytes(sample.down)}/s · ↑ ${bytes(sample.up)}/s`;
  $("#traffic-chart").classList.toggle("reviewing", !!trafficReview);
  $("#traffic-live").hidden = !trafficReview;
  $("#traffic-span").textContent = trafficReview ? `回看 · ${time}`
    : `近 ${Math.round((samples.at(-1).time - samples[0].time) / 1000)} 秒`;
  $("#traffic-detail").textContent = point ? detail : trafficChannel ? "再次点击速率显示全部" : "实时 · 点击曲线回看";
  trafficPlot.setAttribute("aria-valuenow", point ? index : samples.length - 1);
  trafficPlot.setAttribute("aria-valuetext", `${trafficReview ? "回看" : point ? "预览" : "实时"} · ${detail}`);
}

function reviewTraffic(index) {
  if (trafficReview?.index === index || !(trafficReview?.samples ?? trafficHistory)[index]) return;
  trafficReview = { samples: trafficReview?.samples ?? trafficHistory.slice(), index };
  inspectTraffic(index);
  displayRates();
}

function releaseTraffic() {
  trafficDrag = undefined;
  inspectedTime = undefined;
  if (trafficReview) {
    trafficReview = undefined;
    drawTraffic();
    displayRates();
  } else inspectTraffic(-1);
}

function trafficIndex(clientX) {
  const samples = trafficReview?.samples ?? trafficHistory;
  const box = trafficPlot.getBoundingClientRect();
  if (samples.length < 2 || !box.width) return -1;
  const x = (clientX - box.left) / box.width * 540;
  let nearest = 0;
  for (let i = 1; i < samples.length; i++) {
    if (Math.abs(trafficX(samples, samples[i]) - x) < Math.abs(trafficX(samples, samples[nearest]) - x)) nearest = i;
  }
  return nearest;
}

for (const metric of all("button.metric")) {
  metric.onclick = () => {
    trafficChannel = trafficChannel === metric.dataset.channel ? "" : metric.dataset.channel;
    drawTraffic();
  };
}
$("#traffic-live").onclick = () => {
  releaseTraffic();
  trafficPlot.focus({ preventScroll: true });
};
trafficPlot.onpointerdown = (event) => {
  if (!event.isPrimary || event.button !== 0) return;
  trafficDrag = { id: event.pointerId, x: event.clientX, moved: false };
  trafficPlot.setPointerCapture(event.pointerId);
};
trafficPlot.onpointermove = (event) => {
  if (!event.isPrimary) return;
  if (trafficDrag?.id === event.pointerId) {
    if (Math.abs(event.clientX - trafficDrag.x) >= 4) trafficDrag.moved = true;
    if (trafficDrag.moved) reviewTraffic(trafficIndex(event.clientX));
  } else if (!trafficReview && event.pointerType !== "touch") {
    const index = trafficIndex(event.clientX);
    if (trafficHistory[index]?.time !== inspectedTime) inspectTraffic(index);
  }
};
trafficPlot.onpointerup = (event) => {
  if (trafficDrag?.id !== event.pointerId) return;
  const index = trafficIndex(event.clientX);
  if (!trafficDrag.moved && trafficReview?.index === index) releaseTraffic();
  else reviewTraffic(index);
  trafficDrag = undefined;
};
trafficPlot.onlostpointercapture = trafficPlot.onpointercancel = (event) => {
  if (trafficDrag?.id === event.pointerId) trafficDrag = undefined;
};
trafficPlot.onpointerleave = trafficPlot.onblur = () => {
  if (!trafficReview && inspectedTime != null) inspectTraffic(-1);
};
trafficPlot.onkeydown = (event) => {
  const last = (trafficReview?.samples ?? trafficHistory).length - 1;
  const index = Number(trafficPlot.getAttribute("aria-valuenow"));
  const next = { ArrowLeft: Math.max(0, index - 1), ArrowDown: Math.max(0, index - 1),
    ArrowRight: Math.min(last, index + 1), ArrowUp: Math.min(last, index + 1), Home: 0, End: last, Escape: -1,
    Enter: trafficReview ? -1 : index, " ": trafficReview ? -1 : index }[event.key];
  if (next == null) return;
  event.preventDefault();
  if (next < 0) releaseTraffic();
  else reviewTraffic(next);
};

function xrayPolicyActive() {
  return config?.engine === "xray" && config.mode === "rule" && currentNodeList().groups.length > 0;
}

function currentNodeId(policy = mainPolicyGroup(groupEntries())) {
  if (config.mode === "direct") return undefined;
  if (clashEngine() || xrayPolicyActive()) return policyMemberId(resolvePolicy(policy).target);
  return config.engine === "xray" ? xrayActive : config.active;
}

const alternatives = all("#engine-guide [data-alternative]");
$("#engine-filter").onclick = () => openFeedFilter(activeNodeFeedId());
for (const button of alternatives) {
  const engine = button.dataset.alternative;
  button.onclick = () => {
    if (button.hidden || $("#engine-guide").hidden || status.running || isSwitching()) return;
    perform(async () => {
      await changeEngine("engine", { engine }, `已切换至 ${engines[engine]}`);
      if (tab === "overview") $("#overview-toggle").focus({ preventScroll: true });
    }, button);
  };
}

function renderEngineGuide(needsSource, policy) {
  const current = engineOptions[config.engine];
  const missing = current && !needsSource && !status.running && !isSwitching() && config.mode !== "direct"
    && (!current.installed || (!current.configured && (clashEngine() || !policy)));
  setHidden($("#engine-guide"), !missing);
  $("#overview-toggle").toggleAttribute("data-guide", !!missing);
  if (!missing) return "";
  const engine = engines[config.engine];
  const filtered = !clashEngine() && filteredNodes[activeNodeFeedId()] > 0;
  const reason = !current.installed ? `未找到 ${engine} 内核，请检查安装目录中的 cores 文件夹。`
    : filtered ? `${filteredNodeLabel(activeNodeFeedId())}，当前来源没有可供 ${engine} 使用的节点。`
    : clashEngine() ? `当前来源缺少 ${engine} 配置，请同步订阅或导入对应的配置文件。`
    : `当前来源暂无适用于 ${engine} 的节点。`;
  setText($("#engine-reason"), reason);
  setHidden($("#engine-filter"), !filtered);
  let hasAction = filtered;
  for (const control of alternatives) {
    const id = control.dataset.alternative;
    const option = engineOptions[id];
    const show = id !== config.engine && option?.installed && option.configured;
    setHidden(control, !show);
    if (!show) continue;
    hasAction = true;
    setText(control, `切换至 ${engines[id]}${option.nodes ? ` · ${option.nodes} 个节点` : ""}`);
  }
  setHidden($("#engine-guide [role=group]"), !hasAction);
  return !current.installed ? "未找到内核" : clashEngine() ? "缺少对应配置" : "暂无兼容节点";
}

function renderConnection(selected, node, scope, policy) {
  if (quickNodesDialog.open && !quickSourceMatches(policy)) quickNodesDialog.close();
  const isClash = clashEngine();
  const needsSource = !node && !policy && config.mode !== "direct" && !config.feeds.length && !config.profiles.length && !xrayNodes.length;
  const guide = renderEngineGuide(needsSource, policy);
  const result = selected && canTestNode(selected) ? latencyFor(scope, selected) : null;
  const busy = Boolean(selected && testing.has(testKey(scope, selected)));
  const latency = latencyDisplay(result, busy);
  const testable = Boolean(!guide && node && canTestNode(selected));
  const test = $("#test-current");
  test.hidden = !testable;
  test.disabled = isSwitching() || busy || isClash && !status.running;
  test.title = isClash && !status.running ? "启动代理后可测速" : delayMethod(config.engine).detail;
  const detail = $("#active-detail");
  $("#active-engine").textContent = engines[config.engine];
  $("#active-mode").textContent = modes[config.mode];
  const exit = policy ? resolvePolicy(policy).target : node?.name;
  const nodeName = guide || (config.mode === "direct" || policy && exit === "DIRECT" ? "直连"
    : policy && exit === "REJECT" ? "拒绝"
      : exit ? flaggedName(numberedName(exit, nodeNumbers.get(selected))) : policy ? (status.running ? "等待策略组选择节点" : "连接后查看策略组节点") : "尚未配置节点");
  const active = $("#active-node");
  if (active.title !== nodeName) {
    active.innerHTML = flagLabelHTML(nodeName);
    active.title = nodeName;
  }
  const source = $("#active-feed");
  source.textContent = activeNodeSourceName();
  source.title = source.textContent;
  const setup = needsSource && !status.running && !isSwitching() && !status.fault;
  $("#first-connection").hidden = !setup;
  $("#setup-manual").hidden = config.engine !== "https";
  $(".workspace .connection").hidden = setup;
  $(".quota-panel").hidden = setup;
  const quick = !guide && config.mode !== "direct" && (policy ? isSelector(policyProxies()[policy]) : !isClash);
  const openNodes = $("#open-nodes");
  setText(openNodes, needsSource ? "添加订阅" : guide ? "管理订阅" : quick ? "切换节点" : "查看节点");
  openNodes.dataset.action = needsSource ? "add-subscription" : guide ? "manage-sources" : quick ? "quick-nodes" : "profiles";
  if (quick && !needsSource) openNodes.setAttribute("aria-haspopup", "dialog");
  else openNodes.removeAttribute("aria-haspopup");
  if (guide) {
    detail.textContent = "";
  } else if (policy && config.mode !== "direct") {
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
    detail.textContent = needsSource ? "请导入订阅或添加节点。" : "";
  }
  detail.hidden = !detail.textContent;
  detail.title = detail.textContent;
  $("#core-traffic").hidden = !isClash || !status.running;
  const connections = clashTraffic?.connections;
  $("#connection-count").textContent = Array.isArray(connections) ? connections.length
    : Number.isFinite(connections) ? connections : "—";
  $("#traffic-empty").textContent = status.running ? "等待流量数据" : "启动代理后显示实时速率";
  displayRates();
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
  const scope = nodeScope;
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
    if (tab === "site-probes" && probeView === "node-matrix-view") renderMatrixResults();
  };
  renderBandwidth();
  try {
    const result = await api("speedtest", { id }, controller.signal);
    if (controller.signal.aborted || scope !== nodeScope) return;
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
  return flagLabelHTML(flaggedName(name, code));
}

function isNode(id) {
  return Boolean(id && canTestNode(id) && (!clashEngine() || (clashProxies[id] && !clashProxies[id].all?.length)));
}

function favoriteButton(id, name, group) {
  if (!isNode(id)) return "";
  const favorite = favorites.has(id);
  const label = favorite ? "取消收藏" : "收藏";
  return `<button type="button" class="node-favorite quiet" data-action="favorite-node" data-id="${escape(id)}"
    ${group == null ? "" : `data-group="${escape(group)}"`} title="${label}" aria-label="${label} ${escape(name)}"
    aria-pressed="${favorite}" ${isSwitching() ? "disabled" : ""}>
    <svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="m12 3 2.9 5.9 6.5.9-4.7 4.6 1.1 6.5-5.8-3-5.8 3 1.1-6.5-4.7-4.6 6.5-.9Z"/></svg>
  </button>`;
}

function nodeCard(node, scope, selected, canSelect, canTest, group, inspect) {
  const id = escape(node.id);
  const title = nodeTitle(node);
  const name = escape(title);
  const endpoint = escape(duplicateEndpoint(node, config.node_list));
  const current = (node.member ?? node.id) === selected;
  const testable = canTestNode(node.id);
  const speedable = canMeasureBandwidth(node.id);
  const busy = testing.has(testKey(scope, node.id));
  return `<article class="node-card${current ? " selected" : ""}">
    <button type="button" class="node-choice" data-action="${inspect ? "node-groups" : "node-select"}" data-id="${id}" ${group == null ? "" : `data-group="${escape(group)}"`}
      ${inspect ? 'aria-haspopup="dialog" title="查看所属策略组"' : ""}
      ${node.member == null ? "" : `data-member="${escape(node.member)}"`}
      aria-pressed="${current}" ${canSelect ? "" : "disabled"}>
      <strong class="node-name" title="${name}">${flagMarkup(title)}</strong>
      ${endpoint ? `<span class="small node-endpoint" title="${endpoint}">${endpoint}</span>` : ""}
      <span class="node-badges">${node.protocol ? badge(protocolName(node.protocol)) : ""}${node.line_type ? badge(node.line_type) : ""}
        ${current ? badge("✓ 当前", "active") : ""}</span>
    </button>
    ${favoriteButton(node.id, title, group)}
    <div class="node-card-footer">
      <div class="node-measurements">
        ${testable ? latencyMarkup(scope, node.id) : ""}${speedable ? bandwidthMarkup(scope, node.id) : ""}
      </div>
      <div class="node-card-actions">
        ${testable ? `<button type="button" class="quiet" data-action="node-test" data-id="${id}" ${group == null ? "" : `data-group="${escape(group)}"`}
          aria-label="测速 ${name}" ${canTest && !busy ? "" : "disabled"}>测速</button>` : ""}
        ${speedable ? bandwidthButton(scope, node.id, group, title) : ""}
        ${config.engine === "https" ? `<button type="button" class="quiet" data-action="edit" data-id="${id}" aria-label="编辑 ${name}">编辑</button>` : ""}
      </div>
    </div>
  </article>`;
}

// Share the same keyed update path for flat lists and expanded policy groups.
// Keep unchanged controls in the document while measurements arrive or the order changes.
function renderNodeGrid(grid, nodes, scope, selected, canSelect, canTest, group, inspect = false) {
  const previous = nodeGrids.get(grid);
  const next = new Map();
  const changes = [];
  const pageKey = JSON.stringify([scope, nodeSearch(), nodeFilter, favoriteOnly, addedOnly, byDelay, byNode]);
  for (const node of nodePage(grid, nodes, pageKey, selected, renderNodes)) {
    const key = node.member ?? node.id;
    if (next.has(key)) continue;
    const old = previous?.get(key);
    const markup = nodeCard(node, scope, selected, canSelect, canTest, group, inspect);
    if (old?.markup === markup) {
      next.set(key, old);
    } else {
      next.set(key, { markup });
      changes.push(markup);
    }
  }
  const focused = document.activeElement;
  if (previous) {
    for (const [key, card] of previous) {
      if (next.get(key) !== card) card.element.remove();
    }
  }
  const added = document.createElement("template");
  if (changes.length) added.innerHTML = changes.join("");
  let cursor = grid.firstElementChild;
  for (const card of next.values()) {
    card.element ??= added.content.firstElementChild;
    if (card.element !== cursor) grid.insertBefore(card.element, cursor);
    cursor = card.element.nextElementSibling;
  }
  nodeGrids.set(grid, next);
  restoreFocus(grid, focused);
}

function nodeSearch() {
  return $("#node-search").value.trim().toLocaleLowerCase();
}

function filteringNodes() {
  return Boolean(favoriteOnly || addedOnly || nodeSearch() || nodeFilter !== "all");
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
        <span class="policy-meta"><strong class="node-name" title="${escape(name)}">${groupLabelHTML(name)}</strong><span class="policy-type"></span></span>
        <span class="policy-summary"></span>
      </button>
      <button type="button" class="quiet policy-test" data-action="group-test" data-group="${escape(name)}" aria-label="测速 ${escape(name)}">测速</button>
    </header>
    <div class="policy-group-body" id="${id}" role="group" aria-labelledby="${id}-toggle" hidden>
      <p class="policy-auto-hint" hidden>此策略组自动选择节点。</p>
      <div class="node-grid"></div>
    </div>`;
  return {
    card,
    toggle: card.querySelector(".policy-toggle"),
    type: card.querySelector(".policy-type"),
    summary: card.querySelector(".policy-summary"),
    test: card.querySelector(".policy-test"),
    body: card.querySelector(".policy-group-body"),
    hint: card.querySelector(".policy-auto-hint"),
    grid: card.querySelector(".node-grid"),
  };
}

function renderPolicyGroups(groups, scope, mainGroup, canTest) {
  const container = $("#policy-groups");
  const filtering = filteringNodes();
  const expansionKey = JSON.stringify([scope, nodeSearch(), nodeFilter, favoriteOnly, addedOnly]);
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
    const { path, target, cycle } = resolvePolicy(name);
    const typeLabel = rawType === "selector" || rawType === "select"
      ? (path.length > 2 ? `跟随${group.now}` : "手动选择")
      : (policyTypes.get(rawType) ?? protocolName(group.type));
    const metadata = `<span>${flagLabelHTML(typeLabel)}</span><span>${filtering ? `${nodes.length} / ` : ""}${group.all.length} 个成员</span>`;
    if (view.metadata !== metadata) {
      replaceMarkup(view.type, metadata);
      view.metadata = metadata;
    }
    const targetID = policyMemberId(target);
    const current = target || (cycle ? "循环引用" : "等待选择");
    const summary = `<span class="policy-route"${path.length > 1 ? ` title="${escape(path.join(" → "))}"` : ""}>
      <span class="policy-route-target">${target === "DIRECT" ? "直连" : target === "REJECT" ? "拒绝" : target ? flagMarkup(target) : current}</span></span>
      ${targetID && canTestNode(targetID) ? latencyMarkup(scope, targetID) : ""}`;
    if (view.summaryMarkup !== summary) {
      replaceMarkup(view.summary, summary);
      view.summaryMarkup = summary;
    }
    const busy = nodeBatch?.running && nodeBatch.group === name;
    view.targets = filtering ? nodes.map(({ id }) => id).filter(isNode) : policyDelayIDs(name);
    view.test.disabled = !canTest || nodeBatch?.running || !view.targets.some((id) => canTestNode(id) && !testing.has(testKey(scope, id)));
    const label = busy ? "测速中" : "测速";
    if (view.test.textContent !== label) view.test.textContent = label;
    if (!expanded) {
      if (nodeGrids.delete(view.grid)) view.grid.replaceChildren();
      continue;
    }
    const selectable = isSelector(group);
    view.hint.hidden = selectable;
    renderNodeGrid(view.grid, nodes, scope, group.now, selectable && !isSwitching(), canTest, name);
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

const layoutControls = all("#node-layout button");
const displayControls = all("#node-display button");
function setNodeDisplay(button) {
  const enabled = button.dataset.view === "list";
  if (!config || Boolean(config.node_list) === enabled) return;
  perform(async () => {
    await api("node-list", { enabled });
    config.node_list = enabled;
    renderNodes();
  });
}
for (const control of displayControls) {
  control.onclick = () => setNodeDisplay(control);
  control.onkeydown = (event) => navigateTabs(event, displayControls, "horizontal", setNodeDisplay);
}
$("#profiles").addEventListener("keydown", moveNodeFocus);

function setNodeLayout(button) {
  byNode = button.dataset.layout === "nodes";
  if (config) renderNodes();
}
for (const control of layoutControls) {
  control.onclick = () => setNodeLayout(control);
  control.onkeydown = (event) => navigateTabs(event, layoutControls, "horizontal", setNodeLayout);
}

function renderFailover(nodes, active, grouped) {
  const supported = config.engine === "https" || config.engine === "xray";
  const count = Math.min(6, nodes.length - 1);
  let reason = "";
  if (!supported) reason = "自动故障转移适用于内置 HTTPS 和不含策略组的 Xray 订阅。";
  else if (config.mode === "direct") reason = "直连模式下暂停探测，切回规则或全局模式后再检查节点。";
  else if (grouped) reason = "当前订阅使用策略组，保留组内选择。";
  else if (!nodes.some(node => node.id === active)) reason = "请先选择可用的节点。";
  else if (count < 1) reason = "当前来源还没有可用的备用节点。";
  const control = $("#auto-failover");
  const enabled = !!config.auto_failover;
  control.checked = enabled;
  setDisabled(control, isSwitching());
  const badge = $("#failover-state");
  const ready = !reason && status.running && !isSwitching();
  setHidden(badge, !enabled);
  setText(badge, !enabled ? "" : reason ? "已暂停" : ready ? "监测中" : "待连接");
  badge.classList.toggle("good-chip", enabled && ready);
  badge.classList.toggle("warning-chip", enabled && !!reason);
  setText($("#failover-info"), reason ||
    `连接后每 30 秒检查当前节点。连续失败 2 次后，依次尝试同一来源的 ${count} 个备用节点。`);
}

function renderNodes() {
  const scope = nodeScope;
  const isClash = clashEngine();
  if (clashKey !== scope) {
    cancelCoreRequests();
    latencies.delete(clashKey);
    bandwidths.delete(clashKey);
    bandwidthRequest?.controller.abort();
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
  const directory = currentNodeList();
  const { rows, realNodes } = directory;
  renderConnection(active, directory.byID.get(active), scope, isClash || xrayPolicyActive() ? mainGroup : "");
  setText($("#nav-nodes"), String(realNodes.length));
  if (tab !== "profiles") return;
  const source = $("#node-source");
  const method = delayMethod(config.engine);
  const sourceLabel = `当前来源 · ${activeNodeSourceName()}　/　${method.label}`;
  if (source.title !== method.detail) source.title = method.detail;
  if (source.textContent !== sourceLabel) source.textContent = sourceLabel;
  const feedFilter = $("#node-feed-filter");
  const filteredCount = $("#node-filtered-count");
  feedFilter.dataset.id = activeNodeFeedId();
  feedFilter.hidden = !activeNodeFeedId();
  filteredCount.textContent = filteredNodeLabel(activeNodeFeedId());
  filteredCount.hidden = !filteredCount.textContent;
  const search = nodeSearch().split(/\s+/u).filter(Boolean);
  const feed = config.feeds.find((item) => item.id === activeNodeFeedId());
  const addedIDs = addedNodeIDs(feed, realNodes);
  const only = addedOnly ? addedIDs : null;
  const filtering = filteringNodes();
  const matchingStates = new Map();
  const showGroups = groups.length > 0 && !byNode;
  setHidden($("#node-layout"), !groups.length);
  $("#profiles").toggleAttribute("data-list", Boolean(config.node_list));
  for (const control of displayControls) setPressed(control, (control.dataset.view === "list") === Boolean(config.node_list));
  for (const control of layoutControls) setPressed(control, (control.dataset.layout === "nodes") === byNode);
  const visibleGroups = [];
  for (const [name, group] of groups) {
    const label = name.toLocaleLowerCase();
    const terms = search.filter((term) => !label.includes(term));
    // In flat mode, direct matches are already covered by realNodes below.
    if (!showGroups && terms.length === search.length) continue;
    const members = policyMembers(directory, name);
    const nodes = matchingNodes(members, terms, scope, matchingStates, true, only);
    if (showGroups) visibleGroups.push({ name, group, nodes });
  }
  const grouped = showGroups ? new Set(matchingStates.keys()) : null;
  const filtered = matchingNodes(realNodes, search, scope, matchingStates, false, only);
  const endpoints = grouped ? filtered.filter(node => !grouped.has(node.id)) : filtered;
  const counts = { all: matchingStates.size, available: 0, timeout: 0, failed: 0, idle: 0 };
  for (const state of matchingStates.values()) counts[state]++;
  const starred = Array.from(favorites).filter((id) => directory.realIDs.has(id)).length;
  $("#favorite-only").setAttribute("aria-pressed", String(favoriteOnly));
  $("#favorite-only span").textContent = starred ? `收藏 ${starred}` : "收藏";
  setHidden($("#added-only"), !addedOnly && !addedIDs.size);
  setPressed($("#added-only"), addedOnly);
  setText($("#added-only span"), `新增 ${addedIDs.size}`);
  $("#node-reset").hidden = !filtering;
  for (const control of all("#node-filter button")) {
    const state = control.dataset.filter;
    const label = { all: "全部", available: "可用", idle: "未测速", timeout: "超时", failed: "失败" }[state];
    const showCount = filtering || (state !== "all" && counts.all > 0);
    const text = showCount ? `${label} ${counts[state]}` : label;
    if (state === "failed") control.hidden = counts.failed === 0 && nodeFilter !== "failed";
    if (control.textContent !== text) control.textContent = text;
  }
  const canTest = !isSwitching() && (!isClash || status.running);
  const notice = $("#policy-group-notice");
  const description = groups.length ? "" : policyNotices[config.engine];
  notice.hidden = !description;
  if (description && notice.lastElementChild.textContent !== description) notice.lastElementChild.textContent = description;
  renderFailover(realNodes, active, groups.length > 0);

  const hasVisibleGroups = renderPolicyGroups(showGroups ? visibleGroups : [], scope, mainGroup, canTest);
  const targets = filtered.map(node => node.id);
  const runningTests = testing.size ? rows.filter((node) => testing.has(testKey(scope, node.id))).length : 0;
  const summary = [
    filtering ? `匹配 ${targets.length} / ${realNodes.length} 个节点` : `${realNodes.length} 个节点`,
    runningTests ? `正在测速 ${runningTests} 个` : "",
    isClash && groups.length && !status.running ? "已停止 · 可预选节点，启动后生效" : "",
  ].filter(Boolean).join(" · ");
  if ($("#node-summary").textContent !== summary) $("#node-summary").textContent = summary;
  renderLatencyBatch(canTest);
  const testAll = $("#test-all");
  if (testAll.title !== method.detail) testAll.title = method.detail;
  testAll.querySelector("span").textContent = filtering ? `测速 ${targets.length} 个节点` : "一键测速";
  testAll.disabled = !canTest || !targets.length || runningTests > 0 || Boolean(nodeBatch?.running);
  testAll.onclick = () => testNodes(targets, { bulk: true });
  $("#sort-nodes").setAttribute("aria-pressed", String(byDelay));
  const empty = $("#node-empty");
  empty.hidden = hasVisibleGroups || endpoints.length > 0;
  if (!empty.hidden) {
    const missingFavorites = favoriteOnly && !starred;
    const manual = config.engine === "https" && !activeNodeFeedId();
    const excluded = !filtering && !manual && filteredNodes[activeNodeFeedId()] > 0;
    empty.querySelector("strong").textContent = missingFavorites ? "还没有收藏节点" : filtering ? "没有匹配的节点" : "当前来源暂无节点";
    empty.querySelector("p").textContent = missingFavorites ? "点击节点右上角的星标，即可在这里快速找到它。"
      : filtering ? "试试更短的关键词，或清除当前筛选条件。"
      : excluded ? `${filteredNodeLabel(activeNodeFeedId())}，请检查订阅的排除关键词。`
      : manual ? "添加 HTTPS 节点，或从订阅页面导入配置。" : "切换订阅或同步当前来源，获取可用节点。";
    const action = $("#node-empty-action");
    action.textContent = filtering ? "清除筛选" : excluded ? "检查过滤" : manual ? "新增节点" : "管理订阅";
    action.onclick = filtering ? clearNodeFilters : excluded ? () => openFeedFilter(activeNodeFeedId())
      : manual ? () => profileEditor.open() : () => activate("subscriptions");
  }
  const list = $("#profile-list");
  setHidden(list, !endpoints.length);
  const context = $("#endpoint-context");
  setHidden(context, !groups.length || !endpoints.length);
  if (!context.hidden) setText(context, showGroups ? `未分组 · ${endpoints.length} 个节点，可测速或收藏`
    : "每个节点只列一次，点击查看所属策略组。");
  const selected = groups.length ? active : config.engine === "xray" ? xrayActive : config.active;
  renderNodeGrid(list, endpoints, scope, selected, (!isClash || groups.length > 0) && !isSwitching(), canTest, undefined, groups.length > 0);
}

function renderTestProgress() {
  if (!testing.size) {
    clearTimeout(nodeRenderTimer);
    nodeRenderTimer = undefined;
    renderNodes();
  } else if (nodeRenderTimer === undefined) {
    nodeRenderTimer = setTimeout(() => {
      nodeRenderTimer = undefined;
      renderNodes();
    }, 80);
  }
}

function focusBatchResult() {
  const next = $("#retry-tests");
  (next.hidden || next.disabled ? $("#dismiss-tests") : next).focus({ preventScroll: true });
}

function renderLatencyBatch(canTest) {
  const progress = $("#test-progress");
  const report = $("#test-report");
  const wasStopping = document.activeElement === $("#cancel-tests");
  const batch = nodeBatch;
  setHidden(progress, !batch?.running);
  setHidden(report, !batch || batch.running);
  if (!batch) return;
  if (batch.running) {
    const bar = progress.querySelector("progress");
    bar.max = batch.total;
    bar.value = batch.done;
    setText($("#test-progress-label"), `测速中 ${batch.done} / ${batch.total}`);
    setText($("#test-counts"), batch.details);
    return;
  }
  const { pending, available, timeout, failed } = batch.count;
  const title = pending ? "本轮已停止" : "本轮测速完成";
  setText($("#test-outcome-label"), `${title}　${batch.done} / ${batch.total}`);
  setText($("#test-outcome-counts"), batch.details);
  const retry = $("#retry-tests");
  setHidden(retry, !batch.retryCount);
  setDisabled(retry, !canTest || testing.size > 0);
  if (batch.retryCount) setText(retry, `${pending ? "继续未测" : "重测异常"} ${batch.retryCount}`);
  let x = 0;
  const segments = report.querySelectorAll("rect");
  for (const [i, count] of [available, timeout, failed].entries()) {
    const width = 100 * count / batch.total;
    segments[i].setAttribute("x", x + "%");
    segments[i].setAttribute("width", width + "%");
    x += width;
  }
  if (wasStopping) focusBatchResult();
}

function testNodes(ids, { bulk = false, group, resume = false } = {}) {
  const scope = nodeScope;
  const clash = clashEngine();
  const batched = bulk || group !== undefined || resume;
  if (exiting || isSwitching() || (clash && !status.running) || (batched && nodeBatch?.running)) return;
  const queue = [...new Set(ids)].filter((id) => canTestNode(id) && !testing.has(testKey(scope, id)));
  if (!queue.length) return;
  if (batched && !resume) nodeBatch = new LatencyBatch(queue);
  const batch = batched ? nodeBatch : null;
  const signal = batch ? batch.start(queue, group) : nodeTestController.signal;
  if (!latencies.has(scope)) latencies.set(scope, new Map());
  const results = latencies.get(scope);
  const action = clash ? "mihomo-delay" : config.engine === "xray" ? "xray-test" : "test";
  let remaining = queue.length;
  for (const id of queue) testing.add(testKey(scope, id));
  async function run(id) {
    let result;
    try {
      result = await api(action, clash ? { name: id } : { id }, signal);
      if (clash) result = Number.isFinite(result.delay) && result.delay > 0
        ? { latency_ms: result.delay } : { error: "测速未返回有效延迟" };
    } catch (err) {
      result = { error: err.message || "测速失败", at: new Date().toISOString() };
    }
    if (signal.aborted || scope !== nodeScope) return;
    results.set(id, result);
    testing.delete(testKey(scope, id));
    nodeBatch?.record(id, result.error ? delayFailureState(result.error) : "available");
    if (--remaining === 0 && batch) batch.stop();
    renderTestProgress();
  }

  // One cursor per user action. Shifting one closure per endpoint used to
  // compact the remaining queue after every completion on large feeds.
  nodeTestPool.queue.push({ ids: queue.values(), signal, run });
  renderNodes();
  drainNodeTests(nodeTestPool);
}

function drainNodeTests(pool) {
  while (pool.active < 4 && pool.queue.length) {
    const job = pool.queue[0];
    const next = job.ids.next();
    if (job.signal.aborted || next.done) {
      pool.queue.shift();
      continue;
    }
    pool.active++;
    job.run(next.value).finally(() => {
      pool.active--;
      drainNodeTests(pool);
    });
  }
}

function nodeTestState(scope, id) {
  const result = latencyFor(scope, id);
  return !result ? "idle" : result.error ? delayFailureState(result.error) : "available";
}

const searchFields = new WeakMap();
function matchesNodeTerms(node, query, group = "") {
  if (!query.length) return true;
  let text = searchFields.get(node);
  if (text === undefined) {
    const address = node.host && node.port ? `${node.host}:${node.port}` : node.host;
    text = [nodeTitle(node), node.protocol, protocolName(node.protocol), node.line_type, address, node.upstream_ip]
      .filter(Boolean).join(" ").toLocaleLowerCase();
    searchFields.set(node, text);
  }
  const label = group.toLocaleLowerCase();
  return query.every((term) => text.includes(term) || label.includes(term));
}

function matchingNodes(rows, query, scope, matchingStates, group, only) {
  const { realIDs } = currentNodeList();
  const filtered = rows.filter((node) => {
    if (only && !only.has(node.id)) return false;
    if (favoriteOnly && !favorites.has(node.id)) return false;
    // A match under any parent policy is also a match in the deduplicated endpoint list.
    if ((group || !matchingStates.has(node.id)) && !matchesNodeTerms(node, query)) return false;
    if (group && !realIDs.has(node.id)) return !favoriteOnly && nodeFilter === "all";
    // A member may belong to several policy groups. Count a matching endpoint just once.
    if (!matchingStates.has(node.id)) matchingStates.set(node.id, nodeTestState(scope, node.id));
    return nodeFilter === "all" || matchingStates.get(node.id) === nodeFilter;
  });
  if (byDelay) {
    const score = (id) => {
      // Keep a stable order while a batch streams in. Sort once when it ends.
      const frozen = nodeBatch?.scores;
      if (frozen?.has(id)) return frozen.get(id);
      const result = canTestNode(id) ? latencyFor(scope, id) : undefined;
      const value = result?.error ? Infinity : result?.latency_ms ?? Number.MAX_SAFE_INTEGER;
      frozen?.set(id, value);
      return value;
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
function clearNodeFilters() {
  resetNodeFilters();
  renderNodes();
  $("#node-search").focus();
}

$("#node-reset").onclick = clearNodeFilters;
$("#favorite-only").onclick = () => { favoriteOnly = !favoriteOnly; if (config) renderNodes(); };
$("#added-only").onclick = () => { addedOnly = !addedOnly; if (config) renderNodes(); };
$("#node-settings-toggle").onclick = () => setNodeSettings($("#node-settings").hidden);
$("#cancel-tests").onclick = () => {
  if (!nodeBatch?.running) return;
  nodeBatch.stop();
  for (const [id, state] of nodeBatch.outcomes) {
    if (state === "pending") testing.delete(testKey(nodeScope, id));
  }
  renderNodes();
  focusBatchResult();
};
$("#retry-tests").onclick = () => {
  if (!nodeBatch || nodeBatch.running) return;
  testNodes(nodeBatch.nextIDs(), { resume: true, group: nodeBatch.group });
  if (nodeBatch.running) $("#cancel-tests").focus({ preventScroll: true });
};
$("#dismiss-tests").onclick = () => {
  if (nodeBatch?.running) return;
  nodeBatch = undefined;
  renderNodes();
  const target = $("#test-all").disabled ? $("#node-search") : $("#test-all");
  target.focus({ preventScroll: true });
};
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
  cancelNodeTests();
}

function cancelNodeTests() {
  clearTimeout(nodeRenderTimer);
  nodeRenderTimer = undefined;
  nodeTestController.abort();
  nodeTestController = new AbortController();
  nodeTestPool.queue.length = 0;
  nodeTestPool = { queue: [], active: 0 };
  testing.clear();
  nodeBatch?.stop();
  nodeBatch = undefined;
}

async function pollClash() {
  if (exiting || !clashEngine() || isSwitching() || !status.running) return;
  const scope = nodeScope;
  const revision = status.revision;
  const version = actionVersion;
  const running = status.running;
  const view = tab;
  const showNodes = view === "overview" || view === "profiles";
  const loadProxies = showNodes || view === "site-probes" && probeView === "node-matrix-view" || clashProxyRevision !== revision;
  const key = JSON.stringify([scope, revision, running, view]);
  if (clashRequest?.key === key) return;
  clashRequest?.controller.abort();
  clashRequest = null;
  if (!loadProxies) return;
  const controller = new AbortController();
  const request = { key, controller };
  clashRequest = request;
  const { signal } = controller;
  const current = () => !signal.aborted && version === actionVersion && scope === nodeScope &&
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
    if (view === "overview") {
      clearTraffic();
      renderNodes();
      $("#traffic-empty").textContent = err.message || "无法获取流量数据";
    }
    else $("#node-summary").textContent = err.message;
  } finally {
    controller.abort();
    if (clashRequest === request) clashRequest = null;
  }
}

async function pollFeedRules() {
  if (exiting || !config || tab !== "rules") return;
  const key = JSON.stringify([config.engine, status.running, status.revision, activeNodeFeedId(), xrayGeoAssets]);
  if (feedRulesKey === key && feedRulesData) return;
  if (feedRulesRequest?.key === key) return;
  feedRulesRequest?.controller.abort();
  const controller = new AbortController();
  const request = { key, controller };
  feedRulesRequest = request;
  try {
    const data = await api("rules/feed", undefined, controller.signal);
    if (controller.signal.aborted || feedRulesRequest !== request) return;
    if (data.feed_id && data.feed_id !== activeNodeFeedId()) return;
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
  setHidden($("#feed-rule-tools"), !data || data.source === "none" || !data.rules?.length);
  if (!data || data.source === "none") {
    setHidden($("#feed-rule-page"), true);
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
  const rules = data.rules || [];
  const selection = feedBrowser.select(rules);
  const { format } = selection;
  setText($("#feed-rule-count"), `${selection.total} / ${rules.length} 条规则`);
  const colors = { direct: "good-chip", reject: "danger-chip", proxy: "active" };
  replaceMarkup($("#feed-rule-list"), selection.rows.map(({ key, type, payload, target, action, supported, disabled, overridden, index }) => `
    <tr class="${supported === false ? "rule-unsupported" : ""}" data-rule-disabled="${!!disabled}">
      <td><small class="rule-index">#${index + 1}</small><span class="badge">${format(type)}</span>${supported === false ? `<span class="badge warning-chip rule-unsupported-tag">${config.engine === "xray" ? "已跳过" : "仅 Mihomo / sing-box"}</span>` : ""}</td>
      <td><code>${format(payload)}</code>${disabled ? badge("已停用", "feed-rule-status") : ""}${overridden ? badge("已被自定义规则覆写", "feed-rule-status warning-chip") : ""}</td>
      <td><span class="badge ${colors[action] || "active"}">${format(target)}</span></td>
      <td><div class="actions feed-rule-actions" data-row-index="${index}">
        <button type="button" class="quiet" data-feed-rule-toggle="${escape(key)}" data-enable="${!!disabled}" aria-label="${disabled ? "恢复" : "停用"}订阅规则 #${index + 1}">${disabled ? "恢复" : "停用"}</button>
        <button type="button" class="quiet" data-feed-rule-override="${escape(key)}" aria-label="${overridden ? "编辑覆写" : "覆写"}订阅规则 #${index + 1}" ${customTypeFromFeedRule(type) ? "" : "disabled"}>${overridden ? "编辑覆写" : "覆写"}</button>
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
  const index = event.target.closest("[data-row-index]")?.dataset.rowIndex;
  const row = feedRulesData?.rules?.[index];
  if (!row || feedRulesData.feed_id !== activeNodeFeedId()) return;
  const toggle = event.target.closest("[data-feed-rule-toggle]");
  if (toggle && toggle.dataset.feedRuleToggle === row.key) {
    const enabled = toggle.dataset.enable === "true";
    const input = { id: row.key, feed_id: feedRulesData.feed_id, engine: config.engine, enabled };
    void perform(() => command("toggle-feed-rule", input, enabled ? "订阅规则已恢复" : "订阅规则已停用"), toggle);
    return;
  }
  const override = event.target.closest("[data-feed-rule-override]");
  if (!override || override.dataset.feedRuleOverride !== row.key) return;
  const type = customTypeFromFeedRule(row.type);
  if (!type) return;
  const value = row.key.slice(row.key.indexOf(",") + 1);
  const matches = customRules().filter((rule) => rule.type === type && rule.value === value);
  const existing = matches.find((rule) => rule.enabled) || matches[0];
  if (existing) {
    startRuleEdit(existing);
  } else {
    editingRuleID = "";
    ruleDraftBeforeEdit = undefined;
    applyRuleDraft({ type, value, action: row.action, target: row.action === "proxy" ? row.target : "" });
  }
  ruleForm.scrollIntoView({ block: "center" });
  ruleForm.elements.action.focus({ preventScroll: true });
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
  "save-profile", "copy-profile", "delete-profile", "rules", "recommend", "import-feed-rules", "quit",
  "custom-rules", "rule-fallback", "custom-rules-import", "allow-lan", "relaunch-admin", "backup-import",
  "feed-filter", "toggle-feed-rule", "interrupt-on-switch", "feed-dns",
]);
const siteResults = new Map();
let siteScope;
let probeView = "current-probe-view";
let siteVisible = false;
let connectionsVisible = false;
let siteMutating = false;
let siteRequest;
let siteIssuesOnly = false;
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
let liveSince = 0;
let liveRowsMarkup;
const liveTable = $("#live-table");

const matrixSites = all("#matrix-table [data-site-header]").map((header) => {
  const id = header.dataset.siteHeader;
  const label = escape(header.textContent);
  $("#matrix-sort").add(new Option(header.textContent, id));
  header.innerHTML = `<span class="matrix-site-head">${siteBrandIcon(id, "sm")}<span>${label}</span></span>`;
  return id;
});
const matrixLimit = 8;
const matrixPageSize = 80;
let matrixPage = 0;
let matrixCatalog;
const matrixExcludedTypes = new Set(["", "direct", "reject", "reject-drop", "block", "dns", "pass", "compatible",
  "selector", "urltest", "url-test", "load-balance", "loadbalance", "fallback", "relay"]);
let matrixScope;
let matrixSelection = new Set();
let matrixFilter = "all";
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
  const scope = config && nodeScope;
  if (matrixScope !== scope) {
    stopMatrix();
    matrixScope = scope;
    matrixSelection.clear();
    matrixPage = 0;
    matrixCatalog = undefined;
    matrixResult = undefined;
    matrixFilter = "all";
    $("#matrix-search").value = "";
    $("#matrix-sort").value = "";
    matrixError = "";
  }
  if (tab !== "site-probes" || document.hidden || exiting || probeView !== "node-matrix-view") {
    stopMatrix();
    matrixCatalog = undefined;
    return;
  }
  renderMatrix();
}

// Cache only the current source. A controller update can change group membership
// without changing the selected subscription or the node IDs.
function matrixCandidates() {
  const source = clashEngine() ? clashProxies : config?.engine === "xray" ? xrayNodes : config?.profiles;
  if (!matrixCatalog || matrixCatalog.source !== source) {
    const nodes = matrixNodes();
    matrixCatalog = { source, nodes, ids: new Set(nodes.map(({ id }) => id)) };
  }
  const { nodes, ids } = matrixCatalog;
  for (const id of matrixSelection) {
    if (!ids.has(id)) matrixSelection.delete(id);
  }
  const terms = $("#matrix-search").value.toLocaleLowerCase().split(/\s+/u).filter(Boolean);
  if (terms.length && !matrixCatalog.groups) {
    const groups = new Map();
    for (const [name, group] of groupEntries()) {
      for (const member of group.all) {
        const id = policyMemberId(member);
        if (ids.has(id)) groups.set(id, (groups.get(id) || "") + " " + name);
      }
    }
    matrixCatalog.groups = groups;
  }
  const matches = terms.length ? nodes.filter((node) => matchesNodeTerms(node, terms, matrixCatalog.groups.get(node.id))) : nodes;
  const favoritesOnly = matches.filter(({ id }) => favorites.has(id));
  const chosen = matches.filter(({ id }) => matrixSelection.has(id));
  const candidates = { all: matches, favorites: favoritesOnly, chosen };
  const filtered = candidates[matrixFilter];
  matrixPage = Math.max(0, Math.min(matrixPage, Math.ceil(filtered.length / matrixPageSize) - 1));
  const offset = matrixPage * matrixPageSize;
  const visible = filtered.slice(offset, offset + matrixPageSize);
  return { candidates, visible, offset, total: filtered.length, hasNodes: nodes.length > 0 };
}

function renderMatrix() {
  const chosen = matrixSelection;
  const { candidates, visible, offset, total, hasNodes } = matrixCandidates();
  const paged = total > matrixPageSize;
  const end = offset + visible.length;
  setHidden($("#matrix-pages"), !paged);
  if (paged) {
    setText($("#matrix-range"), `${offset + 1}–${end} / ${total}`);
    setDisabled($("#matrix-prev"), !offset);
    setDisabled($("#matrix-next"), end === total);
  }
  const visibleSelected = visible.filter(({ id }) => chosen.has(id)).length;
  const count = Math.min(matrixLimit - chosen.size, visible.length - visibleSelected);
  const running = Boolean(matrixRequest);
  setText($("#matrix-run"), running ? "停止对比" : "开始横向对比");
  setDisabled($("#matrix-run"), !running && (!chosen.size || isSwitching()));
  setDisabled($("#matrix-first"), !count || running);
  const firstLabel = (chosen.size ? "加选" : "选择") + (paged ? "本页" : "");
  setText($("#matrix-first"), count ? `${firstLabel}${visible.length > count ? "前 " : ""}${count} 个` : "批量选择");
  setDisabled($("#matrix-clear"), !chosen.size || running);
  const hiddenCount = chosen.size - visibleSelected;
  setText($("#matrix-count"), running ? `正在对比 ${chosen.size} 个节点…` :
    `已选 ${chosen.size} / ${matrixLimit}` + (hiddenCount ? ` · 含${paged ? "本页外" : "筛选外"} ${hiddenCount} 个` : ""));
  setText($("#matrix-error"), matrixError);
  setHidden($("#matrix-error"), !matrixError);
  const labels = { all: "全部", favorites: "收藏", chosen: "已选" };
  for (const control of all("#matrix-filter button")) {
    const filter = control.dataset.filter;
    setPressed(control, matrixFilter === filter);
    setText(control, `${labels[filter]} ${candidates[filter].length}`);
  }
  const empty = !hasNodes ? "暂无可对比的节点。" : $("#matrix-search").value.trim() ? "无匹配结果，试试其他关键词。" :
    matrixFilter === "favorites" ? "在节点页点按星标，即可在这里快速选择。" : "还未选择节点。";
  const markup = visible.map(node => {
    const { id, protocol } = node;
    const name = nodeTitle(node);
    const title = [name, protocol, duplicateEndpoint(node)].filter(Boolean).join(" · ");
    return `<label title="${escape(title)}">
      <input type="checkbox" data-matrix-node="${escape(id)}" value="${escape(id)}">
      <span>${flagMarkup(name)}</span>
      ${favorites.has(id) ? '<span class="matrix-star" role="img" aria-label="已收藏">★</span>' : ""}
    </label>`;
  }).join("") || `<div class="matrix-empty small">${empty}
    ${hasNodes ? '<button type="button" class="quiet" id="matrix-reset">清除筛选</button>' : ""}</div>`;
  if (matrixNodeMarkup !== markup) {
    replaceMarkup($("#matrix-nodes"), markup);
    matrixNodeMarkup = markup;
  }
  for (const control of all("#matrix-nodes input")) {
    const checked = chosen.has(control.value);
    const disabled = running || chosen.size >= matrixLimit && !checked;
    if (control.checked !== checked) control.checked = checked;
    setDisabled(control, disabled);
  }
  renderMatrixResults();
}

// A blocked response can be very fast. Include only successful checks in the median.
function probeSummary(checks) {
  const passed = checks.filter((site) => site.state === "ok");
  const restricted = checks.filter((site) => site.state === "restricted").length;
  const times = passed.map((site) => site.latency_ms).filter((value) => Number.isFinite(value) && value >= 0)
    .sort((a, b) => a - b);
  const mid = Math.floor(times.length / 2);
  const median = !times.length ? null : times.length % 2 ? times[mid] : Math.round((times[mid - 1] + times[mid]) / 2);
  return { passed: passed.length, restricted, failed: checks.length - passed.length - restricted, median };
}

function rankedMatrixRows(rows, siteID) {
  return rows.map((row) => {
    const stats = probeSummary(matrixSites.map((id) => row.sites?.[id]).filter(Boolean));
    const site = siteID && row.sites?.[siteID];
    const delay = site?.state === "ok" ? site.latency_ms ?? Infinity : Infinity;
    return { row, stats, delay };
  }).sort((a, b) => a.delay - b.delay || b.stats.passed - a.stats.passed ||
    (a.stats.median ?? Infinity) - (b.stats.median ?? Infinity));
}

function matrixSiteCell(site, highlighted) {
  const className = highlighted ? ' class="matrix-focus"' : "";
  if (!site) return `<td${className}>—</td>`;
  const state = ["ok", "restricted", "error"].includes(site.state) ? site.state : "error";
  const label = state === "error" ? "失败" : site.reason;
  const details = [site.reason, site.status_code && `HTTP ${site.status_code}`].filter(Boolean).join(" · ");
  return `<td${className} title="${escape(details)}"><span class="badge probe-state" data-state="${state}">${escape(label)}</span>
    ${site.latency_ms ? `<small>${escape(site.latency_ms)} ms</small>` : ""}</td>`;
}

function matrixPolicy() {
  if (xrayPolicyActive()) return mainPolicyGroup(groupEntries());
  if (!clashEngine() || !matrixResult) return "";
  if (config.engine === "mihomo" && config.mode === "global" && isSelector(clashProxies.GLOBAL)) return "GLOBAL";
  return matrixResult.group === "GLOBAL" ? "" : matrixResult.group || "";
}

function renderMatrixResults() {
  const site = $("#matrix-sort").value;
  const rows = rankedMatrixRows(matrixResult?.results || [], site);
  setHidden($("#matrix-summary"), !rows.length);
  setHidden($("#matrix-table"), !rows.length);
  if (!rows.length) {
    if (matrixResultMarkup) $("#matrix-results").replaceChildren();
    matrixResultMarkup = "";
    return;
  }
  setText($("#matrix-explanation"), site
    ? (rows.some(({ delay }) => Number.isFinite(delay)) ? "优先显示通过所选站点且响应更快的节点。" : "本轮没有节点通过该站点，按综合表现排列。")
    : rows.some(({ stats }) => stats.passed) ? "优先显示通过站点更多的节点，数量相同时比较响应时间中位数。" : "本轮没有节点通过检测，请检查连接后重试。");
  for (const header of all("#matrix-table [data-site-header]")) {
    header.classList.toggle("matrix-focus", header.dataset.siteHeader === site);
  }
  const scope = config && nodeScope;
  const group = matrixPolicy();
  const policy = policyProxies()[group];
  const current = config?.mode === "direct" ? "" : group ? policyMemberId(resolvePolicy(group).target) : (config ? currentNodeId() : "");
  const markup = rows.map(({ row, stats }) => {
    const title = nodeTitle(row);
    const score = `通过 ${stats.passed}/${matrixSites.length}` + (stats.median == null ? "" : ` · 中位 ${stats.median} ms`);
    const subtitle = [row.protocol, row.error].filter(Boolean).join(" · ");
    let action = "—";
    if (row.id && row.id === current) {
      action = badge("✓ 当前", "active");
    } else if (row.id) {
      const member = isSelector(policy) && policy.all.some((name) => policyMemberId(name) === row.id);
      const available = config?.mode !== "direct" && !isSwitching() && (clashEngine() ? member : !group || member);
      action = available ? button("设为当前", "matrix-select", row.id, "quiet")
        : config?.mode === "direct" ? '<span class="small" title="直连模式下不切换代理节点">直连模式</span>'
        : '<span class="small" title="可切换主策略组中的真实节点">不可切换</span>';
    }
    const speedable = row.id && canMeasureBandwidth(row.id);
    return `<tr><th scope="row"><div class="matrix-node-heading"><span>${flagMarkup(title)}</span>${favoriteButton(row.id, title)}</div>${subtitle ? `<small>${escape(subtitle)}</small>` : ""}
      <span class="matrix-score${stats.passed ? " passed" : ""}">${score}</span>
      ${speedable ? bandwidthMarkup(scope, row.id) : ""}</th>
      <td>${row.region ? flagMarkup(row.region, { code: true }) : "—"}</td>${matrixSites.map((id) => matrixSiteCell(row.sites?.[id], site === id)).join("")}
      <td><div class="matrix-row-actions">${action}${speedable ? bandwidthButton(scope, row.id, undefined, title) : ""}</div></td></tr>`;
  }).join("");
  if (markup !== matrixResultMarkup) {
    replaceMarkup($("#matrix-results"), markup);
    matrixResultMarkup = markup;
  }
}

$("#probe-views").onclick = (event) => {
  const control = event.target.closest("button[aria-controls]");
  if (!control) return;
  probeView = control.getAttribute("aria-controls");
  for (const button of all("#probe-views button")) {
    button.setAttribute("aria-pressed", String(button === control));
    document.getElementById(button.getAttribute("aria-controls")).hidden = button !== control;
  }
  syncSitePage();
};
function setMatrixFilter(filter) {
  matrixFilter = filter;
  matrixPage = 0;
  $("#matrix-nodes").scrollTop = 0;
  renderMatrix();
}
function moveMatrixPage(step) {
  matrixPage += step;
  $("#matrix-nodes").scrollTop = 0;
  const focused = document.activeElement;
  renderMatrix();
  if (focused?.disabled) $(step > 0 ? "#matrix-prev" : "#matrix-next").focus({ preventScroll: true });
}
$("#matrix-prev").onclick = () => moveMatrixPage(-1);
$("#matrix-next").onclick = () => moveMatrixPage(1);
$("#matrix-search").oninput = () => setMatrixFilter(matrixFilter);
$("#matrix-filter").onclick = (event) => {
  const control = event.target.closest("[data-filter]");
  if (control) setMatrixFilter(control.dataset.filter);
};
$("#matrix-nodes").onclick = (event) => {
  if (event.target.id !== "matrix-reset") return;
  $("#matrix-search").value = "";
  setMatrixFilter("all");
  $("#matrix-search").focus();
};
$("#matrix-sort").onchange = renderMatrixResults;
$("#matrix-nodes").onchange = (event) => {
  const control = event.target;
  if (matrixRequest || control.type !== "checkbox") return;
  if (control.checked && matrixSelection.size < matrixLimit) matrixSelection.add(control.value);
  else matrixSelection.delete(control.value);
  renderMatrix();
  if (!control.isConnected) $("#matrix-filter [aria-pressed='true']").focus({ preventScroll: true });
};
$("#matrix-first").onclick = () => {
  for (const { id } of matrixCandidates().visible) {
    if (matrixSelection.size >= matrixLimit) break;
    matrixSelection.add(id);
  }
  renderMatrix();
};
$("#matrix-clear").onclick = () => {
  matrixSelection.clear();
  setMatrixFilter("all");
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
  if (!id || matrixResult?.engine !== config.engine || config.mode === "direct" || isSwitching()) return;
  const group = matrixPolicy();
  const member = group ? policyProxies()[group]?.all?.find(name => policyMemberId(name) === id) : undefined;
  if (group && member == null) return;
  selectNode(id, group || undefined, member, control);
};

function isSiteSwitching() {
  return siteMutating || (!!status && (isSwitching() || status.site_changing));
}

function canProbeSites() {
  return !!status?.running && !isSiteSwitching() && !exiting;
}

function syncSitePage() {
  syncMatrixPage();
  const visible = tab === "site-probes" && !document.hidden && !exiting;
  const wasProbing = siteVisible;
  siteVisible = visible && probeView === "current-probe-view";
  const wasTracking = connectionsVisible;
  connectionsVisible = visible && probeView === "live-connections";
  const switching = !!isSiteSwitching();
  const scope = JSON.stringify([config?.engine, config?.mode, config?.active, xrayActive,
    config?.active_feed_id, status?.site_revision, status?.running, switching]);
  const changed = scope !== siteScope;
  if (changed || !siteVisible) {
    domainTraceRequest?.abort();
    domainTraceRequest = undefined;
    siteRequest?.controller.abort();
    siteRequest = undefined;
    if (siteIPVisible) {
      siteIPVisible = false;
      renderSiteExit();
    }
  }
  if (changed || !connectionsVisible) {
    liveRequest?.abort();
    liveRequest = undefined;
    livePointerInspecting = false;
    liveDisplayedData = undefined;
  }
  if (changed) {
    siteScope = scope;
    siteResults.clear();
    siteIssuesOnly = false;
    siteExit = undefined;
    siteError = liveError = "";
    liveData = undefined;
    domainTraceResult = undefined;
    domainTraceError = "";
    liveFilter = "all";
    liveSince = 0;
    livePaused = false;
  }
  if (siteVisible && (changed || !wasProbing)) {
    renderSiteProbes();
    renderDomainTrace();
  }
  if (connectionsVisible && (changed || !wasTracking)) {
    renderSiteConnections();
    void pollSiteConnections();
  }
}

function siteIssues() {
  return [...siteResults.values()].filter((check) => check.state !== "ok");
}

function renderProbeSummary(total) {
  const stats = probeSummary([...siteResults.values()]);
  const issues = stats.failed + stats.restricted;
  if (!issues && !siteRequest) siteIssuesOnly = false;
  $("#probe-summary").hidden = !siteResults.size && !siteRequest;
  const set = (selector, value) => {
    const el = $(selector);
    if (el.textContent !== value) el.textContent = value;
  };
  set("#probe-total", siteRequest ? `检测中 · ${siteRequest.ids.size} 个站点` : `已检测 ${siteResults.size}/${total}`);
  set(".probe-passed", `通过 ${stats.passed}`);
  set(".probe-restricted", `受限 ${stats.restricted}`);
  set(".probe-failed", `失败 ${stats.failed}`);
  set(".probe-median", stats.median !== null ? `中位 ${stats.median} ms` : "");
  $(".probe-restricted").classList.toggle("zero", !stats.restricted);
  $(".probe-failed").classList.toggle("zero", !stats.failed);
  $("#probe-issues").setAttribute("aria-pressed", String(siteIssuesOnly));
  $("#probe-issues").hidden = !issues;
  $("#probe-issues").disabled = !!siteRequest;
  set("#probe-issues", siteIssuesOnly ? "显示全部" : "只看异常");
  $("#probe-retry").hidden = !issues;
  $("#probe-retry").disabled = !!siteRequest || !canProbeSites();
  set("#probe-retry", `重测异常 ${issues}`);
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
  $("#probe-connect").hidden = canProbe || !!isSiteSwitching();
  const title = siteRequest ? "停止检测" : siteResults.has("custom") ? "检测预设站点" : "一键检测全部";
  allButton.disabled = !canProbe;
  allButton.setAttribute("aria-label", title);
  allButton.querySelector("span").textContent = title;
  const customButton = $("#probe-submit");
  customButton.disabled = buttonsDisabled;
  customButton.textContent = siteRequest?.ids.has("custom") ? "检测中…" : "检测站点";
  $("#probe-grid").setAttribute("aria-busy", String(!!siteRequest));
  $("#probe-error").hidden = !siteError;
  $("#probe-error").textContent = siteError;

  const custom = siteResults.get("custom");
  const targets = custom ? [custom, ...sitePresets] : sitePresets;
  renderProbeSummary(targets.length);
  const visible = siteIssuesOnly ? targets.filter(({ id }) => {
    const result = siteResults.get(id);
    return result && result.state !== "ok";
  }) : targets;
  const markup = visible.map((target) => {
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
        ${showLatency ? `<span class="badge latency" data-speed="${state === "ok" ? latency.speed : "idle"}" title="${escape(state === "ok" ? latency.title : "站点响应时间")}">${escape(latency.value)}</span>` : ""}
        ${result?.status_code ? badge("HTTP " + result.status_code) : ""}</div>
        <div class="actions">
          ${quickRouteSelect(result?.host || target.host, target.id)}
          <button type="button" class="quiet" data-action="probe-trace" data-id="${escape(siteTraceOrigin(target))}" ${isCustom ? 'title="仅追踪站点，不携带路径和参数"' : ""} ${isSiteSwitching() ? "disabled" : ""}>链路追踪</button>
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
  setText($("#probe-exit-details"), [...new Set([region, siteExit?.city, siteExit?.isp, siteExit?.asn].filter(Boolean))].join(" · "));
  $("#probe-exit-controls").hidden = !ip;
  const masked = ip.includes(":") ? "••••:••••:••••" : "•••.•••.•••.•••";
  setText($("#probe-exit-ip"), ip ? (siteIPVisible ? ip : masked) : "");
  setText($("#probe-exit-toggle"), siteIPVisible ? "隐藏 IP" : "显示 IP");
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
  void perform(() => command("auto-failover", { enabled }, enabled ? "已开启自动故障转移" : "已关闭自动故障转移"), control);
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

async function closeMatchingConnections(before) {
  if (!before.size || !status.running || !clashEngine() || isSwitching()) return true;
  try {
    const { connections } = await api("connections", undefined, AbortSignal.timeout(1500));
    const ids = new Set();
    for (const row of connections || []) {
      const old = before.get(row.id);
      if (old && old.start === row.start && old.host === row.host && old.destination_port === row.destination_port &&
          old.process === row.process && old.network === row.network) ids.add(row.id);
    }
    const results = await Promise.allSettled([...ids].map((id) => api("connections-close", { id })));
    return results.every(({ status }) => status === "fulfilled");
  } catch {
    return false;
  }
}

const quickDialog = $("#quick-rule-dialog");
const quickActions = { proxy: "走代理", direct: "直连", reject: "拒绝" };
let quickDraft;

function quickRulePlan({ type, value, action, rules }) {
  const matches = (entry) => {
    if (entry.type !== type) return false;
    if (entry.value === value) return true;
    if (type !== "ip_cidr") return false;
    const [address, prefix] = entry.value.split("/");
    const normalized = quickRuleForHost(address);
    return normalized?.value === value && normalized.value.split("/")[1] === prefix;
  };
  let index = rules.findIndex((entry) => entry.enabled && matches(entry));
  if (index < 0) index = rules.findIndex(matches);
  const existing = rules[index];
  const unchanged = index === 0 && existing.enabled && existing.action === action;
  const shadowed = type === "domain_suffix" ? rules.filter((entry) => entry.enabled &&
    (entry.type === "domain" || entry.type === "domain_suffix") &&
    ((entry.type === "domain" && entry.value === value) || entry.value.endsWith("." + value))).length : 0;
  const rule = { ...existing, type, value, action, enabled: true };
  if (action !== "proxy") delete rule.target;
  return { rule, existing, index, unchanged, shadowed };
}

function renderQuickRule() {
  const { rule, existing, unchanged, shadowed } = quickRulePlan(quickDraft);
  $("#quick-rule-name").textContent = rule.value;
  $("#quick-rule-type").textContent = ruleTypeLabels[rule.type];
  $("#quick-scope").hidden = !["domain", "domain_suffix"].includes(rule.type);
  for (const item of all("#quick-scope button, #quick-action button")) {
    item.setAttribute("aria-pressed", String([rule.type, rule.action].includes(item.dataset.filter)));
  }
  $("#quick-existing").textContent = existing
    ? ["已有规则", quickActions[existing.action], existing.target, !existing.enabled && "已停用"].filter(Boolean).join(" · ")
    : rule.type === "process_name" ? "应用到该进程访问的所有地址。" : "新增自定义规则";
  const notes = [];
  if (existing?.target && !rule.target) notes.push("更改动作将移除指定出口。");
  if (!unchanged && shadowed) notes.push(`置顶后将优先于 ${shadowed} 条更具体的规则。`);
  $("#quick-shadow").hidden = !notes.length;
  $("#quick-shadow").textContent = notes.join(" ");
  $("#quick-effect").textContent = config.mode === "rule" ? "启用后优先匹配新连接，已有连接可能继续使用原出口。"
    : "保存后切换到「规则分流」模式生效。";
  $("#quick-interrupt-label").hidden = unchanged || !quickDraft.canInterrupt;
  const save = $("#quick-save");
  save.textContent = unchanged ? "已在规则顶部" : existing ? "更新并置顶" : "添加到规则顶部";
  save.disabled = unchanged;
  save.classList.toggle("danger", rule.action === "reject");
}

function changeQuickRule(event) {
  const control = event.target;
  const process = control.dataset.ruleProcess;
  const byProcess = control.value.startsWith("process-");
  const action = byProcess ? control.value.slice("process-".length) : control.value;
  if (!Object.hasOwn(quickActions, action)) return;
  control.value = "";
  if (byProcess && (!process || !clashEngine())) return;
  const rule = byProcess ? { type: "process_name", value: process } : quickRuleForHost(control.dataset.ruleHost);
  if (!rule || pending || exiting || isSiteSwitching() || quickDialog.open) return;
  const rules = customRules();
  if (rule.type === "domain_suffix" && rules.some((item) => item.type === "domain" && item.value === rule.value)) {
    rule.type = "domain";
  }
  quickDraft = { ...rule, action, rules, scope: siteScope, control,
    canInterrupt: config.mode === "rule" && canProbeSites() && clashEngine() };
  $("#quick-interrupt").checked = quickDraft.canInterrupt;
  renderQuickRule();
  showDialog(quickDialog);
}

bindFilters("#quick-scope", (type) => {
  quickDraft.type = type;
  renderQuickRule();
});
bindFilters("#quick-action", (action) => {
  quickDraft.action = action;
  renderQuickRule();
});
$("#quick-cancel").onclick = () => quickDialog.close();
quickDialog.addEventListener("close", () => {
  if (!quickDialog.open) quickDraft = undefined;
});

function matchesQuickConnection(row, rule) {
  if (rule.type === "process_name") return row.process === rule.value;
  const candidate = quickRuleForHost(row.host);
  return candidate?.value === rule.value ||
    (rule.type === "domain_suffix" && candidate?.type === "domain_suffix" && candidate.value.endsWith("." + rule.value));
}

$("#quick-save").onclick = async () => {
  const draft = quickDraft;
  if (!draft || pending || exiting) return;
  const { rule, index, unchanged } = quickRulePlan(draft);
  if (unchanged) return;
  const interrupt = draft.canInterrupt && $("#quick-interrupt").checked;
  const stale = () => draft.scope !== siteScope || isSiteSwitching() || JSON.stringify(customRules()) !== JSON.stringify(draft.rules);
  quickDialog.close();
  const review = "线路或规则已更新，请重新确认。";
  if (stale()) return notify(review, true);
  await perform(async () => {
    const captured = new Map();
    let capturedAll = true;
    if (interrupt) {
      const before = await api("connections", undefined, AbortSignal.timeout(1500)).catch(() => undefined);
      capturedAll = !!before;
      for (const row of before?.connections || []) {
        if (row.id && matchesQuickConnection(row, rule)) captured.set(row.id, row);
      }
    }
    if (stale()) return notify(review, true);
    await saveCustomRules([rule, ...draft.rules.filter((_, i) => i !== index)]);
    const closed = capturedAll && await closeMatchingConnections(captured);
    const applied = config.mode === "rule" ? "已保存并置顶分流规则" : "已保存，切换至规则分流后生效";
    notify(closed ? applied : applied + "，部分旧连接未能断开", !closed);
  }, draft.control);
};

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
  const position = id ? customRules().findIndex((rule) => rule.id === id) : -1;
  if (position >= 0) customBrowser.reset(position);
  activate("rules");
  const row = id && $(`[data-custom-rule-id="${CSS.escape(id)}"]`);
  if (row) {
    row.tabIndex = -1;
    row.focus({ preventScroll: true });
    row.scrollIntoView({ block: "center" });
    return;
  }
  feedBrowser.reset();
  const search = feedBrowser.search;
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
    // The local API accepts preset IDs or a custom URL, never both in one request.
    const requests = data.targets?.length && data.custom_url
      ? [{ targets: data.targets }, { custom_url: data.custom_url }] : [data];
    const responses = await Promise.allSettled(requests.map((payload) => api("site-probe", payload, controller.signal)));
    if (siteRequest !== request || !canProbeSites()) return;
    for (const response of responses) {
      if (response.status === "rejected") {
        siteError = response.reason?.message || "站点检测失败";
        continue;
      }
      const result = response.value;
      if (result.engine !== config.engine || result.mode !== config.mode) return;
      for (const row of result.results) siteResults.set(row.id, row);
      if (allSites) {
        siteIPVisible = false;
        siteExit = result.exit || (result.region ? { region: result.region } : undefined);
      }
      if (data.custom_url && !data.targets && result.results.some(({ id }) => id === "custom")) {
        if (customAddress.get().trim() === data.custom_url) customAddress.set("");
        siteIssuesOnly = false;
      }
    }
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
  submit.disabled = !config || isSiteSwitching();
  submit.textContent = busy ? "停止诊断" : "开始诊断";
  const summary = $("#domain-trace-summary");
  $("#domain-trace-copy").hidden = busy || !["direct", "reject", "proxy"].includes(result?.rule?.action);
  const editor = $("#domain-trace-rule");
  editor.hidden = !result?.domain || busy;
  editor.innerHTML = editor.hidden ? "" : quickRouteSelect(result.domain, "trace");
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
    const state = stage.estimated && stage.status === "ok" ? "warn" : stage.status || "skipped";
    const label = stage.estimated && state === "warn" ? "推算" : traceStatuses[state] || "已跳过";
    const timing = ["dns", "handshake"].includes(key) && state !== "skipped" ? `${stage.latency_ms} ms` : "";
    return `<li data-trace-state="${escape(state)}">
      <div class="trace-stage-heading"><strong>${title}</strong><span class="trace-stage-status">${label}</span></div>
      ${timing ? `<small class="trace-time">${timing}</small>` : ""}
      ${details[key]}
      ${stage.warning || stage.error ? `<p class="trace-reason">${escape(stage.warning || stage.error)}</p>` : ""}
    </li>`;
  }).join("");
}

function resetDomainTrace() {
  if (!domainTraceResult && !domainTraceError && !domainTraceRequest) return;
  domainTraceRequest?.abort();
  domainTraceRequest = undefined;
  domainTraceResult = undefined;
  domainTraceError = "";
  renderDomainTrace();
}

const traceAddress = bindDiagnosticAddress($("#domain-trace-target"), resetDomainTrace);
const customAddress = bindDiagnosticAddress($("#probe-url"));

async function traceDomain(target, scroll = false) {
  if (!target || !config || isSiteSwitching() || exiting) return;
  domainTraceRequest?.abort();
  const request = new AbortController();
  domainTraceRequest = request;
  domainTraceResult = undefined;
  domainTraceError = "";
  traceAddress.set(target);
  traceAddress.conceal();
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
  if (domainTraceRequest) return resetDomainTrace();
  void traceDomain(traceAddress.get().trim());
};
$("#domain-trace-presets").onclick = (event) => {
  const preset = event.target.closest("[data-domain]");
  if (preset) void traceDomain(preset.dataset.domain);
};

const liveRouteLabels = { proxy: "代理", direct: "直连", reject: "拦截" };
const liveAppDomains = new Map([
  ["淘宝", ["taobao.com", "taobao.net", "taobao.org", "taobaocdn.com", "tbcdn.com", "tbcdn.cn", "tbcache.com", "tb.cn", "taotian.com", "tmall.com", "alicdn.com"]],
  ["饿了么", ["ele.me", "ele.to", "eleme.cn", "eleme.io", "elemecdn.com", "elemecdn.cn", "elenet.me", "fengniaojipei.net", "doservice.com"]],
]);

function matchesConnection(row, terms) {
  if (liveSince && !(Date.parse(row.start) >= liveSince)) return false;
  if (!terms.length) return true;
  const mode = siteRouteMode(row);
  const host = (row.host || "").toLowerCase().replace(/:\d+$/, "").replace(/\.$/, "");
  const endpoint = row.destination_port ? `${row.host}:${row.destination_port}` : row.host;
  const text = [endpoint, row.process, row.network, row.exit_node, row.error, mode, liveRouteLabels[mode],
    mode === "reject" && "拒绝", ...(row.chain || [])];
  if (row.attribution !== "inferred") text.push(row.rule, row.rule_type, row.rule_value);
  const haystack = text.filter(Boolean).join(" ").toLowerCase();
  return terms.every((term) => {
    const domains = liveAppDomains.get(term);
    return domains ? row.process?.includes(term) || domains.some((domain) => host === domain || host.endsWith("." + domain))
      : haystack.includes(term);
  });
}

function connectionDestination(row) {
  const label = `<strong>${escape(row.host || "—")}</strong>`;
  if ((row.network || "tcp").toLowerCase() !== "tcp" || isSiteSwitching()) return label;
  const port = Number(row.destination_port);
  if (![80, 443, 8080, 8443].includes(port)) return label;
  const address = quickRuleForHost(row.host);
  if (!address) return label;
  const host = address.value.split("/")[0];
  const authority = host.includes(":") ? `[${host}]` : host;
  const origin = (port === 80 || port === 8080 ? "http://" : "https://") + authority + (port > 443 ? ":" + port : "");
  return `<button type="button" class="quiet" data-trace-origin="${escape(origin)}" data-id="${escape(row.id)}"
    title="填入链路诊断，确认后再检测" aria-label="${escape(row.host)}，带入链路诊断">${label}
    <svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M5 19 19 5M6 5h13v13"/></svg></button>`;
}

function connectionContext(row, live) {
  const time = Date.parse(row.start) > 0
    ? `<time title="${escape(dateTime(row.start))}">${escape(logTime(row.start))}</time>` : "";
  const details = [time, escape(row.process || ""), escape((row.network || "").toUpperCase()), escape(row.destination_port || "")]
    .filter(Boolean).join(" · ");
  const traffic = live && (row.upload || row.download) ? `<p class="small connection-traffic">
    <span aria-label="下载 ${bytes(row.download)}">↓ ${bytes(row.download)}</span>
    <span aria-label="上传 ${bytes(row.upload)}">↑ ${bytes(row.upload)}</span></p>` : "";
  return (details ? `<p class="small">${details}</p>` : "") + traffic;
}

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
  $("#live-title").textContent = recent ? "近期请求" : live ? "活跃连接" : "连接记录";
  $("#live-connect").hidden = canProbe || !!isSiteSwitching();
  const refreshState = livePaused ? "刷新已暂停" : inspecting ? "查看时固定列表" : "自动刷新";
  if (live || recent) {
    const count = live && rows.length === 100 ? "最新 100 条" : `${rows.length} 条`;
    summary.textContent = `${count} · ${refreshState}`;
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
  $("#live-refine").hidden = !showTable;
  const terms = $("#live-search").value.trim().toLowerCase().split(/\s+/u).filter(Boolean);
  const filtered = rows.filter((row) => matchesConnection(row, terms));
  const labels = recent ? { all: "全部", connected: "已建立", failed: "失败" } : { all: "全部", ...liveRouteLabels };
  const kind = (row) => recent ? (row.error ? "failed" : "connected") : siteRouteMode(row);
  const matches = liveFilter === "all" ? filtered : filtered.filter((row) => kind(row) === liveFilter);
  const filtering = terms.length || liveSince || liveFilter !== "all";
  for (const control of all("#live-filter button")) {
    const key = control.dataset.filter;
    control.hidden = !labels[key];
    if (control.hidden) continue;
    const count = key === "all" ? filtered.length : filtered.filter((row) => kind(row) === key).length;
    control.setAttribute("aria-pressed", String(key === liveFilter));
    control.textContent = `${labels[key]} ${count}`;
  }
  $("#live-since").setAttribute("aria-pressed", String(!!liveSince));
  $("#live-since").textContent = liveSince ? `${logTime(liveSince)} 起 · 重置` : "从现在看";
  $("#live-reset").hidden = !filtering;
  if (filtering && showTable) summary.textContent += ` · 匹配 ${matches.length} 条`;
  const empty = liveRequest && !data ? "正在读取连接…"
    : liveSince && !rows.some((row) => Date.parse(row.start) >= liveSince) ? "还没有新连接。已复用的连接不会重复显示。"
    : filtering ? "没有匹配的连接。可减少关键词或清除筛选。"
    : livePaused ? "刷新已暂停，继续刷新以查看新连接。"
    : !canProbe ? "代理未启动，暂无近期连接。" : "暂无连接记录。";
  const markup = matches.map((row) => `<tr>
    <td>${connectionDestination(row)}
      ${row.error ? `<p class="small request-reason" title="${escape(row.error)}">${escape(row.error)}</p>` : ""}
      ${connectionContext(row, live)}</td>
    <td>${connectionRuleMarkup(row)}</td>
    <td><strong class="route-exit" data-route="${siteRouteMode(row)}">${row.exit_node ? flagMarkup(row.exit_node) : "—"}</strong></td>
    <td>${escape(row.chain?.join(" → ") || "—")}</td>
    <td><div class="live-row-actions">${quickRouteSelect(row.host, row.id, live ? row.process : "")}
      ${live && row.id ? `<button type="button" class="quiet destructive" data-close-connection="${escape(row.id)}">断开</button>` : ""}
    </div><small class="compact-chain">${escape(row.chain?.join(" → ") || "—")}</small></td>
  </tr>`).join("") || `<tr><td colspan="5" class="empty">${empty}</td></tr>`;
  if (markup !== liveRowsMarkup) {
    liveRowsMarkup = markup;
    replaceMarkup($("#live-rows"), markup);
  }
}

async function pollSiteConnections(force = false) {
  if (!connectionsVisible || !config || liveRequest || isSiteSwitching() || (!force && livePaused)) return;
  if (!force && liveData && config.engine === "xray") return;
  const controller = new AbortController();
  liveRequest = controller;
  if (!liveData) renderSiteConnections();
  else $("#live-refresh").disabled = true;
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

$("#live-connect").onclick = $("#probe-connect").onclick = () => {
  activate("overview");
  const action = $("#overview-toggle");
  (action.hidden || !action.getClientRects().length ? $("#first-connection button") : action)?.focus();
};
$("#probe-all").onclick = () => {
  if (siteRequest) {
    siteRequest.controller.abort();
    siteRequest = undefined;
    renderSiteProbes();
    return;
  }
  siteIssuesOnly = false;
  void runSiteProbe({}, sitePresets.map(({ id }) => id), true);
};
$("#probe-issues").onclick = () => {
  siteIssuesOnly = !siteIssuesOnly;
  renderSiteProbes();
};
$("#probe-retry").onclick = () => {
  const issues = siteIssues();
  if (!issues.length) return;
  const ids = issues.map(({ id }) => id);
  const targets = ids.filter((id) => id !== "custom");
  const custom_url = issues.find(({ id }) => id === "custom")?.url;
  if (targets.length || custom_url) void runSiteProbe({ targets, custom_url }, ids);
};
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
  const value = customAddress.get().trim();
  customAddress.conceal();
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
$("#domain-trace-rule").onchange = $("#probe-grid").onchange = $("#live-rows").onchange = changeQuickRule;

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
  const scope = siteScope;
  if (await askConfirm({ title: "断开全部连接？", message: "将断开当前内核的所有连接，包括筛选范围外的连接。应用可能会自动重新连接。", confirmLabel: "断开全部", danger: true })) {
    if (scope !== siteScope) return notify("代理已切换，请重新确认连接范围。", true);
    await disconnectLive("", button);
  }
};
$("#live-rows").onclick = (event) => {
  const origin = event.target.closest("[data-trace-origin]")?.dataset.traceOrigin;
  if (origin) {
    if (isSiteSwitching()) return;
    resetDomainTrace();
    $('#probe-views [aria-controls="current-probe-view"]').click();
    const field = $("#domain-trace-target");
    traceAddress.set(origin);
    field.focus({ preventScroll: true });
    $("#domain-trace").scrollIntoView({ block: "nearest" });
    return;
  }
  const rule = event.target.closest("[data-locate-rule]");
  if (rule) return locateConnectionRule(rule);
  const button = event.target.closest("[data-close-connection]");
  if (button) return disconnectLive(button.dataset.closeConnection, button);
};
$("#live-search").oninput = () => renderSiteConnections();
$("#live-since").onclick = () => {
  if (liveSince) liveSince = 0;
  else {
    liveSince = Date.now();
    livePaused = false;
    liveFilter = "all";
    void pollSiteConnections();
  }
  renderSiteConnections(true);
};
$("#live-reset").onclick = () => {
  liveSince = 0;
  liveFilter = "all";
  $("#live-search").value = "";
  renderSiteConnections();
  $("#live-search").focus();
};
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
  if (connectionsVisible) renderSiteConnections();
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
window.addEventListener("blur", () => {
  showSubscriptionLink(false);
  resetBackupOption();
  if (!siteIPVisible) return;
  siteIPVisible = false;
  renderSiteExit();
});
document.addEventListener("visibilitychange", syncSitePage);

activate("overview");
refresh().then(() => {
  updates.startup();
}).catch((err) => {
  showControlError(err.message);
}).finally(() => {
  clearTimeout(bootTimeout);
  revealPage();
  if (pendingNodeSearch) focusNodeSearch();
});
let polling = false;
const refreshTimer = setInterval(async () => {
  if (!config || pending || polling || document.hidden) return;
  polling = true;
  const version = actionVersion;
  try {
    const base = status;
    const next = await api(statusPath(base));
    if (version !== actionVersion || exiting) return;
    if (next.revision !== status.revision || next.feed_revision !== status.feed_revision) await refresh();
    else {
      status = mergeProbeUpdates(base, next);
      if (typeof next.theme === "string" && (config.theme || "") !== next.theme) {
        config.theme = next.theme;
        setTheme(next.theme);
      }
      if (typeof next.sidebar === "string" && (config.sidebar || "") !== next.sidebar) {
        config.sidebar = next.sidebar;
        updateNavLayout();
      }
      lanIPs = next.lan_ips || [];
      renderStatus();
      void pollClash();
    }
    if (tab === "logs") await pollLogs();
    if (connectionsVisible) void pollSiteConnections();
  } catch {
    if (version !== actionVersion || exiting) return;
    showControlError("本地控制服务已断开。请重新打开 FlyxMesh。");
  } finally {
    polling = false;
  }
}, 2000);
