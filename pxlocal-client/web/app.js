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
  desktop?.postMessage(color);
}
setTheme();
$("#theme").onclick = (e) => perform(async () => {
  const theme = root.dataset.theme === "dark" ? "light" : "dark";
  await command("theme", { theme }, "");
}, e.currentTarget);
systemTheme.addEventListener("change", () => { if (!config?.theme) setTheme(); });

document.addEventListener("contextmenu", (e) => {
  if (!e.target.closest("input, textarea, code, .logs, #rule-matches")) e.preventDefault();
});

let config, status, isWindows;
let tab = "overview";
let rulesDirty = false;
let portsDirty = false;
let pending = false;
let noticeTimer;
let logs = [];
const escape = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
}[c]));
const hostPort = (p) => (p.host.includes(":") ? `[${p.host}]` : p.host) + ":" + p.port;
const local = (port) => `127.0.0.1:${port}`;
const button = (label, action, id = "", css = "") =>
  `<button type="button" class="${css}" data-action="${action}" data-id="${escape(id)}">${label}</button>`;
const sources = { manual: "手动", legacy: "旧版导入", flyx: "FLYX 订阅" };
const engines = { https: "内置 HTTPS", mihomo: "Mihomo" };
const lineTypes = { direct: "直连线路", relay: "中转线路", static_proxy: "静态代理", subscription_source: "外部订阅源" };
const statuses = { running: "运行中", stopped: "已停止", error: "异常" };

async function api(path, payload) {
  const headers = { "X-PxLocal-Token": token || "" };
  const options = { headers, cache: "no-store" };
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
  const el = $("#notice");
  el.textContent = text;
  el.dataset.error = String(failure);
  el.hidden = false;
  noticeTimer = setTimeout(() => { el.hidden = true; }, failure ? 8000 : 3000);
}

async function perform(work, element) {
  if (pending || !config) return;
  pending = true;
  if (element) element.disabled = true;
  try {
    await work();
  } catch (err) {
    notify(err.message || "操作失败", true);
  } finally {
    pending = false;
    if (element) element.disabled = false;
  }
}

async function command(action, data = {}, message = "已保存") {
  await api(action, data);
  await refresh();
  if (message) notify(message);
}

async function refresh() {
  const data = await api("state");
  config = data.config;
  status = data.status;
  isWindows = data.windows;
  render();
  await pollMihomo();
}

function activate(name) {
  if (tab !== name) $("main").scrollTop = 0;
  tab = name;
  all("main > section").forEach((pane) => { pane.hidden = pane.id !== tab; });
  all("nav [role=tab]").forEach((control) => {
    control.setAttribute("aria-selected", String(control.dataset.tab === tab));
    control.tabIndex = control.dataset.tab === tab ? 0 : -1;
  });
  if (tab === "logs" && config) pollLogs().catch(() => {});
  if (config) pollMihomo();
}
all("[data-tab]").forEach((control) => {
  control.onclick = (e) => { e.preventDefault(); activate(control.dataset.tab); };
});
$("nav").onkeydown = (e) => {
  const tabs = all("nav [role=tab]");
  const index = tabs.indexOf(e.target);
  const offset = e.key === "ArrowDown" ? 1 : e.key === "ArrowUp" ? -1 : 0;
  if (!offset || index < 0) return;
  e.preventDefault();
  const next = tabs[(index + offset + tabs.length) % tabs.length];
  activate(next.dataset.tab);
  next.focus();
};

function describeProbe(id) {
  const p = status.probes[id];
  return p ? p.error || `${p.latency_ms} ms · TLS` : "等待握手";
}

function renderStatus() {
  const el = $("#status");
  el.dataset.state = status.state;
  const probe = config.engine === "https" && config.mode !== "direct" ? status.probes[config.active] : null;
  const label = engines[config.engine] + " · " + statuses[status.state] + (probe && !probe.error ? ` · ${probe.latency_ms} ms` : "");
  const statusText = el.querySelector("span");
  if (statusText.textContent !== label) statusText.textContent = label;
  $("#fault-box").hidden = !status.fault;
  $("#fallback").hidden = config.engine !== "mihomo" || status.running;
  $("#fault").textContent = status.fault || "";
  $("#toggle").disabled = false;
  $("#toggle").textContent = status.running ? "停止代理" : "启动代理";
  all("[data-engine]").forEach((el) => el.setAttribute("aria-pressed", String(el.dataset.engine === config.engine)));
  all("[data-mode]").forEach((el) => el.setAttribute("aria-pressed", String(el.dataset.mode === config.mode)));
  all("[data-probe]").forEach((el) => {
    el.textContent = describeProbe(el.dataset.probe);
    el.dataset.error = String(Boolean(status.probes[el.dataset.probe]?.error));
  });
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
  const health = [];
  let expired = false;
  if (sub.expire_time > 0) {
    const date = new Date(sub.expire_time * 1000);
    const days = Math.ceil((date - Date.now()) / 86400000);
    expired = date <= new Date();
    if (Number.isFinite(days)) health.push(expired ? date.toLocaleString() : `${date.toLocaleString()} · 剩余 ${days} 天`);
  } else if (sub.expire_time === 0) {
    health.push("无到期限制");
  }
  const used = (sub.upload_bytes || 0) + (sub.download_bytes || 0);
  const quota = sub.total_bytes === 0 ? "不限流量" : sub.total_bytes > 0 ? `总配额 ${bytes(sub.total_bytes)}` : "";
  const usage = sub.upload_bytes != null || sub.download_bytes != null ? `已用 ${bytes(used)}` : "";
  const progress = sub.total_bytes > 0 ? `<progress aria-label="流量使用量" value="${Math.min(used, sub.total_bytes)}" max="${sub.total_bytes}"></progress>` : "";
  if (feed.url) health.push(`刷新间隔 ${sub.update_interval_hours || 12} 小时`);
  const detail = sub.upload_bytes != null || sub.download_bytes != null
    ? `<small>上传 ${bytes(sub.upload_bytes)} · 下载 ${bytes(sub.download_bytes)}</small>` : "";
  return `<div class="feed-metrics">
    ${quota || usage ? `<span>${[usage, quota].filter(Boolean).join(" / ")}</span>` : ""}
    ${progress}${detail}
    ${health.length ? `<div class="label-line"><small>${escape(health.join(" · "))}</small>${expired ? '<span class="badge feed-error">已到期</span>' : ""}</div>` : ""}
    <small>上次同步 ${escape(dateTime(feed.synced_at))}</small>
    ${feed.sync_error ? `<small class="feed-error" role="status">${escape(feed.sync_error)}</small>` : ""}
    ${(sub.notices || []).map((notice) => `<small>${escape(notice)}</small>`).join("")}
  </div>`;
}

function autoToggle(feed) {
  return feed.url ? `<label class="check"><input type="checkbox" role="switch" data-feed-auto="${escape(feed.id)}" ${feed.auto_sync ? "checked" : ""}>自动同步</label>` : "";
}

function nodeBadges(profile) {
  const line = lineTypes[profile.line_type];
  return `${profile.protocol ? `<span class="badge">${escape(profile.protocol.toUpperCase())}</span>` : ""}
          ${line ? `<span class="badge">${escape(line)}</span>` : ""}`;
}

function render() {
  setTheme(config.theme);
  const selected = config.profiles.find((p) => p.id === config.active);
  const mihomo = config.engine === "mihomo";
  const activeFeed = config.feeds.find((feed) => feed.id === (mihomo ? config.mihomo_feed : selected?.feed));
  const summary = activeFeed || config.feeds[0];
  $("#active-card").hidden = mihomo;
  $("#mihomo-card").hidden = !mihomo;
  $("#https-protection").hidden = mihomo;
  $("#https-rules").hidden = mihomo;
  $("#mihomo-rules").hidden = !mihomo;
  $("#mihomo-title").textContent = activeFeed?.name || "请选择 Mihomo 订阅";
  $("#overview-feed").hidden = !summary;
  $("#overview-feed").innerHTML = summary ? `<strong>${escape(summary.name)}</strong>${feedMetrics(summary)}${autoToggle(summary)}` : "";
  $("#mihomo-rule-source").textContent = activeFeed
    ? `规则来源 · ${activeFeed.name}（订阅内规则与规则提供者）` : "请先导入并选择 Mihomo 订阅";
  $("#profile-list").hidden = mihomo;
  $("#add-profile").hidden = mihomo;
  $("#active-card").innerHTML = selected ? `
    <div class="node-label">当前节点</div>
    <div class="label-line"><h2>${escape(selected.name)}</h2>${nodeBadges(selected)}</div>
    <div class="node-address"><code>${escape(hostPort(selected))}</code></div>
    <div class="node-meta">${selected.insecure ? "TLS · 已跳过证书验证" : "TLS · 验证证书"}
      <span data-probe="${escape(selected.id)}"></span>
    </div>
    <div class="actions">${button("连通性测速", "test", selected.id)}
      ${button("切换节点", "profiles", "", "quiet")}</div>` : `
    <div class="node-label">当前节点</div><h2>尚未配置上游</h2>
    <p>添加 HTTPS 正向代理后即可使用规则分流或全局代理。</p>
    ${button("添加或导入节点", "profiles")}`;
  $("#addresses").innerHTML = [["HTTP", config.http_port], ["SOCKS5", config.socks_port]].map(([kind, port]) =>
    `<div><span>${kind}</span><code>${local(port)}</code>${button("复制", "copy-address", local(port), "quiet")}</div>`,
  ).join("");
  if (!portsDirty) {
    $("#ports").elements.http_port.value = config.http_port;
    $("#ports").elements.socks_port.value = config.socks_port;
  }
  $("#integration").innerHTML = [
    ["system_proxy", "系统代理"],
    ["env_vars", "用户环境变量", "HTTP_PROXY / HTTPS_PROXY"],
    ["auto_start", "开机自启"],
  ].map(([key, title, note]) => `
    <label class="setting"><span>${title}${note ? `<small>${note}</small>` : ""}</span>
    <input type="checkbox" role="switch" data-setting="${key}" ${config.settings[key] ? "checked" : ""} ${isWindows ? "" : "disabled"}>
    </label>`).join("") + (isWindows
    ? '<p class="small">停止或退出时恢复系统代理和环境变量。</p>'
    : '<p class="small">当前平台仅提供本机代理。</p>');

  $("#profile-list").innerHTML = config.profiles.map((p) => `
    <article class="profile ${p.id === config.active ? "selected" : ""}">
      <div>
        <div class="label-line"><strong>${escape(p.name)}</strong><span class="badge">${sources[p.source] || "手动"}</span>
          ${nodeBadges(p)}
          ${p.id === config.active ? '<span class="badge active">当前</span>' : ""}</div>
        <code>${escape(hostPort(p))}</code>
        <small data-probe="${escape(p.id)}"></small>
      </div>
      <div class="actions">${p.id === config.active ? "" : button("切换", "select", p.id)}
        ${button("测速", "test", p.id)}${button("编辑", "edit", p.id)}
        ${button("复制", "copy-profile", p.id, "quiet")}${button("删除", "delete-profile", p.id, "quiet")}</div>
    </article>`).join("") || '<p class="empty">添加一个节点，或导入已有配置。</p>';
  $("#feeds").innerHTML = config.feeds.map((f) => `
    <div class="feed"><div class="feed-body"><div class="label-line"><strong>${escape(f.name)}</strong>
      ${f.kind !== "mihomo" ? '<span class="badge">FLYX</span>' : ""}
      ${f.yaml ? '<span class="badge">Mihomo</span>' : ""}
      ${f.id === config.mihomo_feed ? '<span class="badge active">Mihomo 当前配置</span>' : ""}
    </div>${feedMetrics(f)}</div>
      <div class="actions feed-actions">${autoToggle(f)}${f.url ? button("立即同步", "sync", f.id) : ""}
      ${f.yaml && f.id !== config.mihomo_feed ? button("用于 Mihomo", "mihomo-feed", f.id) : ""}
      ${button("移除订阅", "delete-feed", f.id, "quiet")}</div></div>`).join("");
  if (!rulesDirty) {
    $("#proxy-rules").value = config.rules.proxy_text;
    $("#direct-rules").value = config.rules.direct_text;
  }
  renderRules();
  renderStatus();
}

all("[data-engine]").forEach((el) => {
  el.onclick = () => perform(() => command("engine", { engine: el.dataset.engine }, "已切换代理内核"), el);
});
$("#fallback").onclick = (e) => perform(() => command("fallback", {}, "内置 HTTPS 已启动"), e.currentTarget);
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
$("#quit").onclick = (e) => {
  if (!confirm("退出 FLYXMESH 并恢复代理设置？")) return;
  perform(async () => {
    await api("quit", {});
    if (!desktop) notify("FLYXMESH 已退出，可以关闭此页面");
    clearInterval(refreshTimer);
    $("#toggle").disabled = true;
    $("#status span").textContent = "已退出";
  }, e.currentTarget);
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
  $("#tls-warning").hidden = !form.elements.insecure.checked;
  dialog.showModal();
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
    await command("save-profile", { profile }, "节点已保存");
    dialog.close();
    form.reset();
  }, e.submitter);
};
dialog.addEventListener("close", () => form.reset());

document.addEventListener("click", (e) => {
  const el = e.target.closest("[data-action]");
  if (!el || !config) return;
  const { action, id } = el.dataset;
  if (action === "profiles") { activate("profiles"); return; }
  if (action === "edit") { editProfile(config.profiles.find((p) => p.id === id)); return; }
  if (action === "delete-profile" && !confirm("删除这个节点？")) return;
  if (action === "delete-feed" && !confirm("移除此订阅及其全部节点？")) return;
  perform(async () => {
    if (action === "copy-address") {
      await navigator.clipboard.writeText(id);
      notify("地址已复制");
    } else if (action === "test") {
      notify("正在测速");
      const result = await api("test", { id });
      await refresh();
      notify(result.error || `TLS 握手 ${result.latency_ms} ms，CONNECT 成功`, Boolean(result.error));
    } else {
      try {
        await command(action, { id }, action === "sync" ? "订阅已同步" : "节点配置已更新");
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
function importForm(selector, action) {
  $(selector).onsubmit = (e) => {
    e.preventDefault();
    const form = e.target;
    perform(async () => {
      const texts = await Promise.all([...form.elements.files.files].map((file) => readFile(file, action === "import-mihomo" ? 8 : 2)));
      if (form.elements.text.value.trim()) texts.push(form.elements.text.value);
      const name = form.elements.namedItem("name")?.value || form.elements.files.files[0]?.name;
      await command(action, { texts, name }, "导入完成");
      form.reset();
    }, e.submitter);
  };
}
importForm("#feed-json", "import-flyx");
importForm("#feed-yaml", "import-mihomo");
importForm("#legacy", "import-legacy");

function draftRules() {
  return { proxy_text: $("#proxy-rules").value, direct_text: $("#direct-rules").value };
}
function ruleLines(text) {
  return text.split("\n").map((line) => line.trim()).filter((line) => line && !/^[#!;[@]/.test(line));
}
function renderRules() {
  const rules = draftRules();
  const proxy = ruleLines(rules.proxy_text);
  const direct = ruleLines(rules.direct_text);
  $("#proxy-count").textContent = proxy.length;
  $("#direct-count").textContent = direct.length;
  const filter = $("#rule-search").value.trim().toLowerCase();
  const matches = $("#rule-matches");
  matches.hidden = !filter;
  if (filter) {
    const match = (lines) => lines.filter((line) => line.toLowerCase().includes(filter));
    const p = match(proxy), d = match(direct);
    matches.textContent = [`走代理 ${p.length} 条 · 强制直连 ${d.length} 条`, ...[...p, ...d].slice(0, 30)].join("\n");
  }
}
function changeRules(rules) {
  $("#proxy-rules").value = rules.proxy_text;
  $("#direct-rules").value = rules.direct_text;
  rulesDirty = true;
  renderRules();
}
["#proxy-rules", "#direct-rules"].forEach((selector) => {
  $(selector).oninput = () => { rulesDirty = true; renderRules(); };
});
$("#rule-search").oninput = renderRules;
$("#save-rules").onclick = (e) => perform(async () => {
  await api("rules", { rules: draftRules() });
  rulesDirty = false;
  await refresh();
  notify("规则已热生效");
}, e.currentTarget);
$("#clear-rules").onclick = () => {
  changeRules({ proxy_text: "", direct_text: "" });
  notify("名单已清空，保存后生效");
};
$("#recommend").onclick = (e) => {
  if (!confirm("恢复推荐名单并立即替换当前规则？")) return;
  perform(async () => {
    await api("recommend", {});
    rulesDirty = false;
    await refresh();
    notify("推荐名单已恢复");
  }, e.currentTarget);
};
$("#load-rules").onclick = () => $("#rule-file").click();
$("#rule-file").onchange = (e) => perform(async () => {
  const file = e.target.files[0];
  e.target.value = "";
  if (!file) return;
  const rules = JSON.parse(await readFile(file));
  if (typeof rules.proxy_text !== "string" || typeof rules.direct_text !== "string") throw new Error("rules.json 需要 proxy_text 和 direct_text 字段");
  changeRules(rules);
  notify("规则已载入，保存后生效");
});
$("#export-rules").onclick = () => {
  const url = URL.createObjectURL(new Blob([JSON.stringify(draftRules(), null, 2)], { type: "application/json" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = "rules.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
};

function renderLogs() {
  const level = $("#log-level").value;
  const filter = $("#log-search").value.trim().toLowerCase();
  $("#log-list").innerHTML = logs.slice().reverse().filter((log) =>
    (!level || log.level === level) &&
    `${log.level} ${log.target || ""} ${log.message}`.toLowerCase().includes(filter),
  ).map((log) => `
    <div class="log"><time>${escape(new Date(log.at).toLocaleTimeString())}</time>
      <span data-level="${escape(log.level)}">${escape(log.level)}</span>
      <span>${escape(log.message)}${log.target ? ` <code>${escape(log.target)}</code>` : ""}</span></div>`,
  ).join("") || '<p class="empty">暂无符合条件的日志。</p>';
}
async function pollLogs() {
  const current = await api("logs");
  if (JSON.stringify(current) === JSON.stringify(logs) && $("#log-list").hasChildNodes()) return;
  logs = current;
  renderLogs();
}
$("#log-level").onchange = renderLogs;
$("#log-search").oninput = renderLogs;
$("#diagnostics").onclick = (e) => perform(async () => {
  const report = await api("diagnostics");
  await navigator.clipboard.writeText(report);
  notify("脱敏诊断已复制");
}, e.currentTarget);
$("#clear-logs").onclick = (e) => perform(async () => {
  await api("clear-logs", {});
  await pollLogs();
}, e.currentTarget);

let mihomoProxies = {};
let mihomoRules = [];
let mihomoRulesRevision = -1;
let mihomoPolling = false;

function setOptions(select, options, selected = "") {
  const previous = select.value;
  const html = options.map(([name, label]) => `<option value="${escape(name)}">${escape(label)}</option>`).join("");
  if (select.innerHTML !== html) select.innerHTML = html;
  if (options.some(([name]) => name === selected)) select.value = selected;
  else if (options.some(([name]) => name === previous)) select.value = previous;
}

function renderMihomoNodes(forceSelection = false) {
  const group = mihomoProxies[$("#mihomo-group").value];
  const names = group?.all || Object.keys(mihomoProxies).sort();
  setOptions($("#mihomo-node"), names.map((name) => {
    const type = mihomoProxies[name]?.type;
    return [name, `${name}${type ? ` · ${type}` : ""}`];
  }), forceSelection ? group?.now : "");
  $("#mihomo-select").disabled = group?.type !== "Selector";
  $("#mihomo-group-test").disabled = !group;
  $("#mihomo-node-test").disabled = !names.length;
}

async function pollMihomo() {
  if (config?.engine !== "mihomo" || !status.running) {
    $("#mihomo-controls").hidden = true;
    $("#mihomo-traffic").textContent = "代理已停止";
    mihomoRules = [];
    mihomoRulesRevision = -1;
    renderMihomoRules();
    return;
  }
  const view = tab;
  if (mihomoPolling || (view !== "overview" && view !== "rules")) return;
  const revision = status.revision;
  mihomoPolling = true;
  try {
    if (view === "rules") {
      if (mihomoRulesRevision !== revision) {
        const rules = await api("mihomo/rules");
        if (status.revision !== revision || !status.running) return;
        mihomoRules = rules || [];
        mihomoRulesRevision = revision;
        renderMihomoRules();
      }
      return;
    }
    const [proxies, overview] = await Promise.all([api("mihomo/proxies"), api("mihomo/overview")]);
    if (status.revision !== revision || !status.running || config.engine !== "mihomo") return;
    const previousGroup = $("#mihomo-group").value;
    const previousNode = mihomoProxies[previousGroup]?.now;
    mihomoProxies = proxies || {};
    const groups = Object.entries(mihomoProxies).filter(([, proxy]) => proxy.all?.length);
    setOptions($("#mihomo-group"), groups.map(([name, proxy]) => [name, proxy.now ? `${name} · ${proxy.now}` : name]),
      !previousGroup && config.mode === "global" ? "GLOBAL" : "");
    const active = (overview.active_groups || []).filter((name) => mihomoProxies[name]?.all?.length);
    if (!active.length && config.mode === "global" && mihomoProxies.GLOBAL) active.push("GLOBAL");
    const selection = active.map((name) => `${name} → ${mihomoProxies[name].now || "自动"}`).join(" · ");
    const rates = overview.traffic ? ` · ↑ ${bytes(overview.traffic.up)}/s · ↓ ${bytes(overview.traffic.down)}/s` : "";
    $("#mihomo-traffic").textContent = `${overview.connections} 个实时连接${rates}${selection ? ` · ${selection}` : ""}`;
    $("#mihomo-controls").hidden = Object.keys(mihomoProxies).length === 0;
    renderMihomoNodes($("#mihomo-group").value !== previousGroup || previousNode !== mihomoProxies[previousGroup]?.now);
  } catch (err) {
    if (view === "rules") $("#mihomo-rule-count").textContent = err.message;
    else $("#mihomo-traffic").textContent = err.message;
  } finally {
    mihomoPolling = false;
  }
}

function renderMihomoRules() {
  const filter = $("#mihomo-rule-search").value.trim().toLowerCase();
  const rows = mihomoRules.map(({ type, payload, proxy }) => [type, payload, proxy].filter(Boolean).join(" · "));
  const matches = rows.filter((row) => row.toLowerCase().includes(filter));
  $("#mihomo-rule-count").textContent = status?.running
    ? `${matches.length} / ${rows.length} 条规则${matches.length > 100 ? " · 预览前 100 条" : ""}` : "启动 Mihomo 后可查看生效规则";
  $("#mihomo-rule-list").replaceChildren(...matches.slice(0, 100).map((row) => {
    const item = document.createElement("li");
    item.textContent = row;
    return item;
  }));
}

$("#mihomo-rule-search").oninput = renderMihomoRules;
$("#mihomo-group").onchange = () => {
  $("#mihomo-test-result").hidden = true;
  renderMihomoNodes(true);
};
$("#mihomo-select").onclick = (e) => perform(async () => {
  const group = $("#mihomo-group").value;
  const name = $("#mihomo-node").value;
  await api("mihomo-select", { group, name });
  await pollMihomo();
  notify("已切换节点");
}, e.currentTarget);

function testMihomo(e, groupTest) {
  perform(async () => {
    const output = $("#mihomo-test-result");
    output.hidden = false;
    output.textContent = "正在测速…";
    const name = $(groupTest ? "#mihomo-group" : "#mihomo-node").value;
    try {
      const result = await api("mihomo-delay", { name, group_test: groupTest });
      output.textContent = groupTest
        ? Object.entries(result || {}).map(([member, latency]) => `${member} · ${latency ? `${latency} ms` : "超时"}`).join(" / ") || "无可用结果"
        : `${name} · ${result.delay} ms`;
    } catch (err) {
      output.textContent = err.message;
    }
  }, e.currentTarget);
}
$("#mihomo-node-test").onclick = (e) => testMihomo(e, false);
$("#mihomo-group-test").onclick = (e) => testMihomo(e, true);

activate("overview");
refresh().catch((err) => {
  $("#fault-box").hidden = false;
  $("#fault").textContent = err.message;
});
let polling = false;
const refreshTimer = setInterval(async () => {
  if (!config || pending || polling || document.hidden) return;
  polling = true;
  try {
    const next = await api("status");
    if (pending) return;
    if (next.revision !== status.revision) await refresh();
    else { status = next; renderStatus(); }
    if (tab === "logs") await pollLogs();
    await pollMihomo();
  } catch {
    $("#fault-box").hidden = false;
    $("#fault").textContent = "本地控制服务已断开。请重新打开 FLYXMESH。";
  } finally {
    polling = false;
  }
}, 2000);
