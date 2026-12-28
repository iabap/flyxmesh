import { LatencyBatch } from "./latency-batch.js";

const regionalFlag = /[\u{1F1E6}-\u{1F1FF}]{2}/u;
const regionalFlags = new RegExp(regionalFlag, "gu");
const leadingFlags = new RegExp(`^(?:${regionalFlag.source}\\s*)+`, "u");
const regionNames = [
  ["HK", "香港", "hong kong|hongkong"],
  ["SG", "新加坡|狮城|獅城", "singapore"],
  ["US", "美国|美國|美西|美东|美東|洛杉矶|洛杉磯|圣何塞|聖何塞|硅谷|矽谷|西雅图|西雅圖|纽约|紐約|达拉斯|達拉斯|芝加哥|凤凰城|鳳凰城|迈阿密|波士顿|旧金山", "united states|america|los angeles|san jose|silicon valley|seattle|new york|dallas|chicago|phoenix|san francisco|miami|boston|atlanta|ashburn|fremont"],
  ["JP", "日本|东京|東京|大阪|名古屋", "japan|tokyo|osaka|nagoya"],
  ["TW", "台湾|台灣|臺灣|台北|臺北|高雄|新北", "taiwan|taipei|kaohsiung|new taipei"],
  ["KR", "韩国|韓國|首尔|首爾|釜山", "south korea|korea|seoul|busan"],
  ["GB", "英国|英國|伦敦|倫敦|曼彻斯特", "united kingdom|great britain|britain|england|london|manchester"],
  ["DE", "德国|德國|法兰克福|法蘭克福|柏林", "germany|frankfurt|berlin|munich"],
  ["FR", "法国|法國|巴黎|马赛", "france|paris|marseille"],
  ["NL", "荷兰|荷蘭|阿姆斯特丹|鹿特丹", "netherlands|holland|amsterdam|rotterdam"],
  ["CA", "加拿大|多伦多|多倫多|温哥华|溫哥華|蒙特利尔", "canada|toronto|vancouver|montreal"],
  ["AU", "澳大利亚|澳大利亞|澳洲|悉尼|雪梨|墨尔本|墨爾本", "australia|sydney|melbourne|perth"],
  ["ID", "印度尼西亚|印度尼西亞|印尼|雅加达|雅加達", "indonesia|jakarta"],
  ["IN", "印度|孟买|孟買|新德里", "india|mumbai|bombay|new delhi|bengaluru"],
  ["RU", "俄罗斯|俄羅斯|莫斯科|圣彼得堡", "russia|moscow|saint petersburg"],
  ["TR", "土耳其|伊斯坦布尔|伊斯坦布爾", "turkey|turkiye|istanbul"],
  ["AR", "阿根廷|布宜诺斯艾利斯", "argentina|buenos aires"],
  ["BR", "巴西|圣保罗|聖保羅", "brazil|sao paulo|rio de janeiro"],
  ["MY", "马来西亚|馬來西亞|吉隆坡", "malaysia|kuala lumpur"],
  ["TH", "泰国|泰國|曼谷", "thailand|bangkok"],
  ["VN", "越南|河内|胡志明", "vietnam|hanoi|ho chi minh"],
  ["PH", "菲律宾|菲律賓|马尼拉", "philippines|manila"],
  ["CH", "瑞士|苏黎世|蘇黎世|日内瓦", "switzerland|zurich|geneva"],
  ["SE", "瑞典|斯德哥尔摩|斯德哥爾摩", "sweden|stockholm"],
  ["FI", "芬兰|芬蘭|赫尔辛基|赫爾辛基", "finland|helsinki"],
  ["PL", "波兰|波蘭|华沙", "poland|warsaw"],
  ["IT", "意大利|義大利|米兰|米蘭|罗马", "italy|milan|rome"],
  ["ES", "西班牙|马德里|巴塞罗那", "spain|madrid|barcelona"],
  ["IE", "爱尔兰|愛爾蘭|都柏林", "ireland|dublin"],
  ["AE", "阿联酋|阿聯酋|迪拜|杜拜|阿布扎比", "united arab emirates|dubai|abu dhabi"],
  ["IL", "以色列|特拉维夫", "israel|tel aviv|jerusalem"],
  ["ZA", "南非|约翰内斯堡|开普敦", "south africa|johannesburg|cape town"],
  ["MO", "澳门|澳門", "macau|macao"],
  ["CN", "中国|中國|大陆|大陸|北京|上海|广州|深圳|杭州", "china|beijing|shanghai|guangzhou|shenzhen|hangzhou"],
].map(([code, names, phrases]) => ({
  code, names: names.split("|"), phrases: phrases.split("|").map((phrase) => ` ${phrase} `),
}));
const nodeCodes = new Set(regionNames.map(({ code }) => code));
const countryCodes = new Set("AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW".split(" "));
// Additional flags present in the bundled font.
const extraFlagCodes = new Set(["AC", "CP", "DG", "EA", "EU", "IC", "TA", "UN", "XK"]);
const countryAliases = new Map([["USA", "US"], ["UK", "GB"], ["UAE", "AE"]]);

function flagForCode(code) {
  const normalized = code === "UK" ? "GB" : code;
  if (!countryCodes.has(normalized)) return "";
  return String.fromCodePoint(...[...normalized].map((letter) => 0x1F1E6 + letter.charCodeAt() - 65));
}

export function countryFlag(value, isCountryCode = false) {
  const name = String(value ?? "").trim();
  const existing = name.match(regionalFlag)?.[0];
  if (existing) {
    const code = [...existing].map((letter) => String.fromCharCode(65 + letter.codePointAt(0) - 0x1F1E6)).join("");
    return countryCodes.has(code) || extraFlagCodes.has(code) ? existing : "🌐";
  }
  const upper = name.toUpperCase();
  if (upper === "DIRECT" || name === "直连") return "🎯";
  if (upper === "REJECT" || upper === "REJECT-DROP" || name === "拒绝") return "🚫";
  if (isCountryCode && flagForCode(upper)) return flagForCode(upper);

  const folded = name.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();
  const words = folded.match(/[a-z]+/g) || [];
  const phrase = ` ${words.join(" ")} `;
  for (const region of regionNames) {
    if (region.names.some((part) => folded.includes(part)) || region.phrases.some((part) => phrase.includes(part))) {
      return flagForCode(region.code);
    }
  }
  for (const word of words) {
    const code = word.toUpperCase();
    const alias = countryAliases.get(code);
    if (alias || nodeCodes.has(code)) return flagForCode(alias || code);
  }
  return /(?:^|[^\p{L}])港(?=原生|家宽|中转|专线|节点|[^\p{L}]|$)/u.test(name) ? "🇭🇰" : "🌐";
}

export function flaggedName(value, isCountryCode = false) {
  return String(value ?? "").trim().split(/\s*→\s*/u).map((name, index) => {
    const label = name.replace(leadingFlags, "").replace(regionalFlags, (flag) => countryFlag(flag));
    const symbol = countryFlag(name, isCountryCode);
    if ((index && symbol === "🌐") || (regionalFlag.test(name) && label.includes(symbol))) return label;
    return label ? `${symbol} ${label}` : symbol;
  }).join(" → ");
}

export const escapeHTML = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
}[c]));

// Some web views suppress the TW emoji even with a bundled flag font.
// Keep the original text for copying and use a local icon for display.
export function flagLabelHTML(text) {
  return escapeHTML(text).replaceAll("🇹🇼", '<span class="tw-flag">🇹🇼</span>');
}

export function groupLabelHTML(name) {
  return flagLabelHTML(countryFlag(name) === "🇹🇼" ? flaggedName(name) : name);
}

// Number only duplicate display names in source order. IDs and policy member names stay unchanged.
export function duplicateNodeNumbers(nodes) {
  const last = new Map();
  const numbers = new Map();
  for (const { id, name } of nodes) {
    const previous = last.get(name);
    if (previous != null && previous !== id) {
      const number = numbers.get(previous) || 1;
      numbers.set(previous, number);
      numbers.set(id, number + 1);
    }
    last.set(name, id);
  }
  return numbers;
}

export function numberedName(name, number) {
  return number ? `${name} #${number}` : name;
}

// Keep the per-node test keys small even for subscriptions with a large embedded config.
export function sameNodeSource(before, after) {
  const id = after.active_feed_id || "";
  if (before.engine !== after.engine || (before.active_feed_id || "") !== id) return false;
  const old = (before.feeds || []).find((feed) => feed.id === id);
  const feed = (after.feeds || []).find((feed) => feed.id === id);
  if (old?.yaml !== feed?.yaml || old?.singbox !== feed?.singbox || old?.base64 !== feed?.base64 ||
      JSON.stringify(old?.exclude_keywords) !== JSON.stringify(feed?.exclude_keywords)) return false;
  if (after.engine !== "https") return true;
  const profiles = (config) => (config.profiles || []).filter((node) => (node.feed || "") === id);
  const current = profiles(after);
  const saved = profiles(before);
  return saved.length === current.length && current.every((node, index) => {
    const previous = saved[index];
    return previous && Object.keys(node).every((key) => node[key] === previous[key]) &&
      Object.keys(previous).length === Object.keys(node).length;
  });
}

export function delayMethod(engine) {
  if (engine === "https") return { label: "TLS 握手", detail: "内置 HTTPS 测量到上游的 TLS 与 CONNECT 握手耗时。" };
  if (engine === "singbox") return { label: "内核延迟", detail: "由 sing-box 测量请求耗时。控制接口无法确认 HTTP 状态码。" };
  return { label: "HTTP 204", detail: "测速地址直接返回 HTTP 204 才算通过。" };
}

export function delayFailureState(reason) {
  return !String(reason).startsWith("无法设置") && /超时|timed?\s*out|deadline exceeded/i.test(reason) ? "timeout" : "failed";
}

export function statusPath(previous) {
  return Number.isSafeInteger(previous?.probe_cursor) && previous.probes
    ? "status?probes_after=" + previous.probe_cursor : "status";
}

export function mergeProbeUpdates(previous, next) {
  if (!next.probe_delta) return next;
  const probes = Object.keys(next.probes).length ? { ...previous.probes, ...next.probes } : previous.probes;
  return { ...next, probes };
}

const $ = (id) => document.getElementById(id);
const native = window.webkit?.messageHandlers?.flyxNative;
const inPopover = Boolean($("current-delay"));
const tokenKey = "pxlocal-token";
const token = inPopover ? location.hash.slice(1) || sessionStorage.getItem(tokenKey) : "";
if (inPopover && location.hash) {
  sessionStorage.setItem(tokenKey, token);
  history.replaceState(null, "", "/popover");
}

const root = document.documentElement;
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
const engines = { https: "内置 HTTPS", mihomo: "Mihomo", singbox: "sing-box", xray: "Xray" };
const states = { running: "本地代理运行中", stopped: "本地代理已停止", switching: "切换中…", error: "代理异常" };
const builtIns = new Set(["direct", "reject", "reject-drop", "block", "compatible", "pass", "dns"]);
const modeButtons = [...document.querySelectorAll("[data-mode]")];
const engineButtons = [...document.querySelectorAll("[data-engine]")];
const own = (table, name) => Object.prototype.hasOwnProperty.call(table, name) ? table[name] : undefined;

let session, pollRequest, pollTimer, tests, lastBatch, copyTimer, noticeTimer;
let data, status, overview, busy, exiting;
let proxies = {};
let nodeNumbers = new Map();
let inspectedGroup = "";
let favoritesOnly = false;
const emptyTable = Object.freeze(Object.create(null));
const nodePageSize = 24;
let browsing = false, nodePage = 0;
let catalog, nodeFilter;
if (inPopover && native) root.setAttribute("data-vibrant", "");
const delays = new Map();

async function api(path, signal, payload) {
  const headers = { "X-PxLocal-Token": token || "" };
  const options = { headers, signal, cache: "no-store" };
  if (payload !== undefined) {
    options.method = "POST";
    headers["Content-Type"] = "application/json";
    options.body = JSON.stringify(payload);
  }
  const response = await fetch("/api/" + path, options);
  if (!response.ok) throw new Error((await response.text()).trim());
  return response.json();
}

const config = () => data?.config;
const isClash = () => ["mihomo", "singbox"].includes(config()?.engine);
const isXray = () => config()?.engine === "xray";
const switching = () => status?.state === "switching";
const isSelector = (group) => group?.type?.toLowerCase() === "selector";

function showNotice(message, failed = true) {
  const notice = $("notice");
  clearTimeout(noticeTimer);
  notice.textContent = message;
  notice.classList.toggle("success", !failed);
  notice.hidden = !message;
  if (message) noticeTimer = setTimeout(() => { notice.hidden = true; }, 5000);
}

function stopPolling() {
  clearTimeout(pollTimer);
  pollRequest?.abort();
  pollRequest = undefined;
}

function stopTests(keepReport = false) {
  clearTimeout(tests?.timer);
  tests?.request.abort();
  lastBatch?.stop();
  if (!keepReport) lastBatch = undefined;
  tests = undefined;
}

async function poll(force = false) {
  if (!session || busy || exiting || pollRequest) return;
  clearTimeout(pollTimer);
  const request = new AbortController();
  const { signal } = request;
  const started = performance.now();
  pollRequest = request;
  try {
    const base = status;
    const next = await api(statusPath(base), signal);
    const snapshot = force || next.revision !== data?.status.revision ? await api("state", signal) : data;
    // The state response was requested second and includes a full probe snapshot.
    const current = snapshot === data ? mergeProbeUpdates(base, next) : snapshot.status;
    const clash = ["mihomo", "singbox"].includes(snapshot.config.engine);
    const live = clash && current.running && current.state !== "switching";
    const [traffic, groups] = live ? await Promise.all([
      api("mihomo/overview", signal).catch(() => null),
      api("mihomo/proxies", signal).catch(() => null),
    ]) : [];
    if (signal.aborted) return;
    if (tests && (current.state === "switching" || (clash && !current.running))) stopTests();
    const previousRevision = data?.status.revision;
    if (snapshot !== data) {
      const changed = !data || !sameNodeSource(config(), snapshot.config);
      if (changed || config().delay_test_url !== snapshot.config.delay_test_url) {
        stopTests();
        delays.clear();
      }
      if (changed) {
        inspectedGroup = "";
        favoritesOnly = false;
        resetNodeBrowser();
        const cfg = snapshot.config;
        const nodes = cfg.engine === "xray" ? snapshot.xray_nodes || [] : cfg.engine === "https"
          ? (cfg.profiles || []).filter(node => (node.feed || "") === (cfg.active_feed_id || "")) : [];
        nodeNumbers = duplicateNodeNumbers(nodes);
      }
    }
    data = snapshot;
    status = current;
    if (typeof status.theme === "string") data.config.theme = status.theme;
    overview = traffic;
    proxies = groups ?? (live && previousRevision === current.revision ? proxies : snapshot.clash_proxies || {});
    render();
  } catch (error) {
    if (!signal.aborted) showNotice(error.message || "本地控制服务暂时不可用");
  } finally {
    if (pollRequest === request) {
      pollRequest = undefined;
      pollTimer = setTimeout(poll, Math.max(0, 2000 - (performance.now() - started)));
    }
  }
}

function setPopoverVisible(visible) {
  if (visible === Boolean(session)) return;
  if (visible) {
    session = new AbortController();
    render();
    void poll(true);
  } else {
    stopPolling();
    stopTests();
    session.abort();
    session = undefined;
    busy = false;
    exiting = false;
    clearTimeout(copyTimer);
    $("copy").textContent = "复制终端代理";
    resetNodeBrowser();
    showNotice("");
  }
}

function setTheme() {
  const saved = config()?.theme;
  const theme = saved === "light" || saved === "dark" ? saved : "system";
  root.dataset.theme = theme === "system" ? (systemTheme.matches ? "dark" : "light") : theme;
  if (busy !== "theme") $("theme").value = theme;
}


export function formatDuration(seconds) {
  return [seconds / 3600, seconds / 60 % 60, seconds % 60]
    .map((value) => String(Math.floor(value)).padStart(2, "0")).join(":");
}

function formatBytes(value) {
  if (!Number.isFinite(value)) return "—";
  const units = ["B", "KB", "MB", "GB", "TB", "PB"];
  let number = Math.max(0, value);
  let unit = 0;
  while (number >= 1024 && unit < units.length - 1) {
    number /= 1024;
    unit++;
  }
  return `${number.toLocaleString("zh-CN", { maximumFractionDigits: unit ? 1 : 0 })} ${units[unit]}`;
}

function feedID() {
  return config().active_feed_id || "";
}

function renderSubscription() {
  const feeds = config().feeds || [];
  const feed = feeds.find(({ id }) => id === feedID());
  const name = $("feed-name");
  name.textContent = feed?.name ?? "手动节点";
  name.title = name.textContent;
  name.hidden = false;
  const manage = $("import");
  manage.textContent = feeds.length ? "管理订阅 →" : "导入订阅 →";
  manage.hidden = false;

  const sync = $("sync");
  sync.hidden = !feed?.url;
  sync.disabled = Boolean(busy || !feed?.url);
  sync.title = feed?.url ? "同步订阅" : "此订阅没有在线同步链接";
  const quota = $("quota");
  quota.hidden = !feed;
  if (!feed) return;
  const sub = feed.subscription || {};
  const estimated = Math.max(0, sub.upload_bytes ?? 0) + Math.max(0, sub.download_bytes ?? 0);
  const hasUsage = Number.isFinite(sub.upload_bytes) || Number.isFinite(sub.download_bytes);
  const total = sub.total_bytes;
  const finiteQuota = total > 0 && hasUsage;
  const remaining = Math.max(0, total - estimated);
  const ratio = finiteQuota ? estimated / total : 0;
  $("remaining").dataset.tone = ratio >= 1 ? "bad" : ratio >= .9 ? "warn" : "";
  $("remaining").textContent = finiteQuota ? (remaining === 0 ? "流量已用尽" : `剩余 ${formatBytes(remaining)}`)
    : total === 0 ? "不限流量" : total > 0 ? `配额 ${formatBytes(total)}` : "未提供流量配额";
  const usedText = formatBytes(estimated);
  const totalText = formatBytes(total);
  const used = usedText.endsWith(totalText.slice(totalText.lastIndexOf(" "))) ? usedText.split(" ")[0] : usedText;
  $("usage").textContent = finiteQuota ? `已用 ${used} / ${totalText}` : hasUsage ? `已用 ${usedText}` : "";
  const progress = $("quota-progress");
  progress.hidden = !finiteQuota;
  if (finiteQuota) {
    progress.max = total;
    progress.value = Math.min(estimated, total);
    progress.dataset.tone = $("remaining").dataset.tone;
  }

  const expiry = $("expiry");
  const date = new Date(sub.expire_time * 1000);
  if (sub.expire_time > 0 && sub.expire_time < 253402300800) {
    const days = Math.ceil((date.getTime() - Date.now()) / 86400000);
    const day = new Intl.DateTimeFormat("sv-SE").format(date);
    expiry.textContent = `${day} · ${days <= 0 ? "已到期" : days === 1 ? "24 小时内到期" : `${days} 天后到期`}`;
    expiry.dataset.tone = days <= 0 ? "bad" : days <= 7 ? "warn" : "";
  } else {
    expiry.textContent = sub.expire_time === 0 ? "无到期限制" : "未提供到期时间";
    delete expiry.dataset.tone;
  }
}

function policyTable() {
  if (isClash()) return proxies;
  if (isXray() && config().mode === "rule") return data.xray_proxies || emptyTable;
  return emptyTable;
}

function groupsFor(table) {
  return Object.entries(table).filter(([, group]) => group.all?.length);
}

function mainGroup(groups) {
  const names = groups.map(([name]) => name);
  if (isXray() && names.includes(data.xray_main_group)) return data.xray_main_group;
  if (config().mode === "global" && names.includes("GLOBAL")) return "GLOBAL";
  const selectors = groups.filter(([, group]) => isSelector(group));
  const label = (name) => name.toLowerCase().replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, "");
  const preferred = ["节点选择", "代理", "proxy", "select", "代理选择"]
    .map((key) => selectors.find(([name]) => label(name) === key)?.[0]).find(Boolean);
  return preferred || selectors.find(([name]) => name !== "GLOBAL")?.[0]
    || groups.find(([name]) => name !== "GLOBAL")?.[0] || names[0] || "";
}

function resolve(table, name) {
  const visited = new Set();
  let entry = own(table, name);
  while (entry?.all?.length) {
    if (!entry.now || visited.has(name)) return "";
    visited.add(name);
    name = entry.now;
    entry = own(table, name);
  }
  return name;
}

function testID(table, name) {
  const target = resolve(table, name);
  if (isXray()) return own(table, target)?.node_id;
  const type = own(table, target)?.type?.toLowerCase() || target.toLowerCase();
  return target && !builtIns.has(type) ? target : undefined;
}

// Snapshot the public fields once per source or policy change. Measurements update
// frequently and only the visible page needs button state and formatting.
function nodeCatalog() {
  const table = policyTable();
  if (catalog?.source === data && catalog.table === table && catalog.groupName === inspectedGroup) return catalog;
  const groups = groupsFor(table);
  const primary = mainGroup(groups);
  const groupName = groups.some(([name]) => name === inspectedGroup) ? inspectedGroup : primary;
  if (groupName !== inspectedGroup) nodePage = 0;
  inspectedGroup = groupName;
  const group = groupName && own(table, groupName);
  const selected = group?.now ?? (isXray() ? data.xray_active : config().active);
  const flat = group ? [] : isXray() ? data.xray_nodes || [] : isClash()
    ? Object.entries(table).map(([name, entry]) => ({ id: name, name, protocol: entry.type }))
    : (config().profiles || []).filter(({ feed }) => (feed || "") === feedID());
  const favorites = new Set(own(config().source_states || {}, feedID())?.favorites?.[config().engine] || []);
  const starred = [], others = [];
  const push = (id, name, protocol, test, server) => {
    const nested = own(table, id)?.all?.length;
    const favorite = !nested && favorites.has(test);
    const number = nested ? null : nodeNumbers.get(test);
    const row = { id, name, number, protocol, test, favorite, server };
    (favorite ? starred : others).push(row);
  };
  if (group) {
    for (const name of group.all) push(name, name, own(table, name)?.type, testID(table, name));
  } else {
    for (const node of flat) {
      const protocol = node.protocol || (config().engine === "https" ? "HTTPS" : "");
      const server = node.host && !/[@/?#\\]/.test(node.host)
        ? [node.port ? `${node.host}:${node.port}` : node.host, node.line_type, node.upstream_ip].filter(Boolean).join(" ") : "";
      push(node.id, node.name, protocol, isClash() ? testID(table, node.id) : node.id, server);
    }
  }
  if (!starred.length) favoritesOnly = false;
  const node = primary ? null : flat.find(({ id }) => id === selected);
  const target = primary ? resolve(table, primary) : node?.name;
  const current = config().mode === "direct" ? undefined : primary ? testID(table, primary) : node?.id;
  const rows = starred.length ? starred.concat(others) : others;
  const selectedIndex = selected == null ? -1 : rows.findIndex(row => row.id === selected);
  catalog = { source: data, table, groups, groupName, primary, rows, starred, selectedIndex, current,
    target: numberedName(target, nodeNumbers.get(current)), selected, canSelect: group ? isSelector(group) : !isClash() };
  return catalog;
}

function nodeModel() {
  const source = nodeCatalog();
  const candidates = favoritesOnly ? source.starred : source.rows;
  const query = browsing ? $("node-query").value.trim().toLowerCase() : "";
  if (nodeFilter?.candidates !== candidates || nodeFilter.query !== query) {
    const terms = query.split(/\s+/u).filter(Boolean);
    const matches = terms.length ? candidates.filter(row => {
      row.search ??= [numberedName(row.name, row.number), row.protocol, row.server].filter(Boolean).join(" ").toLowerCase();
      return terms.every(term => row.search.includes(term));
    }) : candidates;
    nodeFilter = { candidates, query, matches };
  }
  const matches = nodeFilter.matches;
  const pages = Math.ceil(matches.length / nodePageSize);
  nodePage = Math.max(0, Math.min(nodePage, pages - 1));
  const start = nodePage * nodePageSize;
  return { ...source, rows: matches.slice(start, start + nodePageSize), query, start, total: matches.length,
    count: candidates.length, hasFavorites: source.starred.length > 0, paged: pages > 1 };
}

function latency(id) {
  if (!id) return { value: "—", tone: "" };
  let result = delays.get(id);
  const probe = config().engine === "https" ? own(status.probes || {}, id) : undefined;
  if (probe && (!result || Date.parse(probe.at) >= result.at)) {
    result = { value: probe.latency_ms, error: probe.error };
  }
  const value = result?.value ?? own(proxies, id)?.history?.slice(-1)[0]?.delay;
  if (tests?.ids.has(id)) return { value: "测速中", tone: "testing" };
  if (result?.error) {
    const timeout = delayFailureState(result.error) === "timeout";
    return { value: timeout ? "超时" : "失败", tone: timeout ? "warn" : "bad", reason: result.error };
  }
  if (!(value > 0)) return { value: "未测速", tone: "" };
  return { value: `${value} ms`, tone: value < 300 ? "good" : value <= 1000 ? "warn" : "bad",
    reason: delayMethod(config().engine).detail };
}

function makeButton(text, className) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = text;
  button.className = className;
  return button;
}

function makeSpan(text, className) {
  const span = document.createElement("span");
  span.textContent = text;
  span.className = className;
  return span;
}

function updateButtons(list, signature, makeItems) {
  const encoded = JSON.stringify(signature);
  if (list.dataset.rendered === encoded) return;
  list.dataset.rendered = encoded;
  const focused = list.contains(document.activeElement) ? document.activeElement.dataset.key : undefined;
  const scroll = [list.scrollLeft, list.scrollTop];
  const items = makeItems();
  list.replaceChildren(...items);
  list.scrollTo(...scroll);
  items.find((item) => item.dataset.key === focused)?.focus({ preventScroll: true });
}

function resetNodeBrowser() {
  browsing = false;
  nodePage = 0;
  root.removeAttribute("data-browsing");
  $("node-finder").hidden = true;
  $("node-query").value = "";
  $("nodes").scrollTop = 0;
}

function browseNodes(enabled) {
  if (!data) return;
  if (enabled) {
    browsing = true;
    root.setAttribute("data-browsing", "");
  } else {
    resetNodeBrowser();
  }
  render();
  if (enabled) {
    $("node-query").focus();
    $("node-query").select();
  } else $("node-browse").focus();
}

function showNodePage(index, focus) {
  nodePage = index;
  $("nodes").scrollTop = 0;
  renderNodes(nodeModel());
  if (focus) focusNode(focus);
}

function focusNode(which) {
  const buttons = $("nodes").querySelectorAll(".node");
  const button = which === "selected" ? $("nodes").querySelector('[aria-pressed="true"]')
    : which === "last" ? buttons[buttons.length - 1] : buttons[0];
  if (!button) return;
  button.focus({ preventScroll: true });
  button.scrollIntoView({ block: "nearest" });
}

function renderNodeFinder(model) {
  const browse = $("node-browse");
  browse.hidden = !model.count && !browsing;
  browse.setAttribute("aria-expanded", String(browsing));
  const browseLabel = browsing ? "完成查找" : `查找节点，共 ${model.count} 个`;
  browse.setAttribute("aria-label", browseLabel);
  browse.title = browsing ? "完成查找 (Esc)" : "查找节点 (⌘F)";
  const label = browsing ? "完成" : model.paged ? String(model.count) : "";
  if ($("browse-label").textContent !== label) $("browse-label").textContent = label;
  $("node-finder").hidden = !browsing;
  if (!browsing) return;
  const { total, start, rows, groupName, paged, selectedIndex } = model;
  const feed = (config().feeds || []).find(item => item.id === feedID());
  const scope = [groupName || feed?.name || "手动节点", favoritesOnly ? "收藏" : ""].filter(Boolean).join(" · ");
  if ($("node-source").textContent !== scope) {
    $("node-source").textContent = scope;
    $("node-source").title = scope;
  }
  const result = paged ? `${start + 1}–${start + rows.length} / ${total}` : `${total} 个节点`;
  if ($("node-results").textContent !== result) $("node-results").textContent = result;
  $("node-locate").disabled = selectedIndex < 0;
  $("node-pager").hidden = !paged;
  $("node-prev").disabled = !start;
  $("node-next").disabled = start + rows.length >= total;
}

function renderNodes(model) {
  renderNodeFinder(model);
  const { groups, groupName, selected, rows, canSelect } = model;
  const list = $("groups");
  list.hidden = !groups.length;
  updateButtons(list, [groups.map(([name]) => name), groupName], () => groups.map(([name]) => {
    const button = makeButton("", "truncate");
    button.innerHTML = groupLabelHTML(name);
    button.dataset.key = name;
    button.title = name;
    button.setAttribute("aria-pressed", String(name === groupName));
    button.addEventListener("click", () => {
      inspectedGroup = name;
      nodePage = 0;
      $("nodes").scrollTop = 0;
      render();
    });
    return button;
  }));
  const paused = isClash() && !status.running;
  const unavailable = busy || exiting || switching();
  $("favorites").hidden = !model.hasFavorites;
  $("favorites").setAttribute("aria-pressed", String(favoritesOnly));
  $("test").disabled = Boolean(unavailable || (!tests && (paused || !rows.some((row) => row.test))));
  $("test").textContent = tests ? `停止 ${tests.total - tests.ids.size}/${tests.total}` : model.paged ? "测本页" : "测速";
  $("test").title = tests ? "停止测速" : paused ? "启动代理后可测速" : model.paged ? "仅测试当前页的节点" : "测试筛选后的节点";
  $("page-report").hidden = !lastBatch || Boolean(tests);
  if (lastBatch && !tests) {
    const label = $("page-counts");
    const retry = $("page-retry");
    label.textContent = `本轮 ${lastBatch.done}/${lastBatch.total} · ${lastBatch.details}`;
    label.title = label.textContent;
    retry.disabled = Boolean(unavailable || paused);
    retry.hidden = lastBatch.retryCount === 0;
    retry.textContent = `${lastBatch.count.pending ? "继续未测" : "重测异常"} ${lastBatch.retryCount}`;
    retry.title = "仅测试上次选中的节点，不受翻页和搜索影响";
  }
  const message = $("node-message");
  message.hidden = rows.length > 0;
  message.textContent = switching() ? "正在切换代理内核…" : model.query ? "未找到节点，请调整关键词或筛选条件。" : "当前没有可用节点";
  const nodes = $("nodes");
  nodes.hidden = !message.hidden;
  const values = rows.map(row => [row.id, row.name, row.protocol, row.favorite, row.number, row.number ? row.server : null]);
  updateButtons(nodes, [config().engine, groupName, selected, Boolean(canSelect && !unavailable), values], () =>
    values.map(([id, name, proto, favorite, number, server]) => {
      const button = makeButton("", "node");
      const checked = id === selected;
      button.dataset.key = id;
      button.title = [numberedName(name, number), server, favorite ? "已收藏" : ""].filter(Boolean).join(" · ");
      button.disabled = Boolean(unavailable || !canSelect);
      button.setAttribute("aria-pressed", String(checked));
      const check = makeSpan(checked ? "✓" : favorite ? "★" : "", "check");
      check.setAttribute("aria-hidden", "true");
      const protocol = makeSpan(proto || (config().engine === "https" ? "HTTPS" : "—"), "protocol truncate");
      protocol.title = protocol.textContent;
      const value = makeSpan("", "node-delay muted");
      const label = makeSpan("", "node-title");
      const title = makeSpan("", "truncate");
      title.innerHTML = flagLabelHTML(flaggedName(name));
      label.append(title);
      if (number) label.append(makeSpan("#" + number, "ordinal"));
      button.append(check, label, protocol, value);
      button.addEventListener("click", () => {
        if (checked) return;
        const feed_id = feedID();
        if (isClash()) void mutate("mihomo-select", { group: groupName, name: id, feed_id });
        else if (isXray() && groupName) void mutate("xray-group-select", { group: groupName, name: id, feed_id });
        else void mutate(isXray() ? "xray-select" : "select", { id, feed_id });
      });
      return button;
    }));
  // A probe only changes its measurement. Preserve menu focus and scroll position.
  nodes.querySelectorAll(".node-delay").forEach((element, index) => {
    const delay = latency(rows[index].test);
    if (element.textContent !== delay.value) element.textContent = delay.value;
    if (element.dataset.tone !== delay.tone) element.dataset.tone = delay.tone;
    if (element.title !== (delay.reason || "")) element.title = delay.reason || "";
  });
}

function render() {
  const cfg = config();
  if (!cfg || !status) return;
  setTheme();
  const unavailable = Boolean(busy || exiting || switching());
  const displayState = busy === "run" || busy === "engine" ? "switching" : status.state;
  const uptime = $("uptime");
  uptime.hidden = displayState !== "running" || !status.started_at;
  if (!uptime.hidden) {
    const seconds = Math.max(0, Math.floor(Date.now() / 1000) - status.started_at);
    uptime.textContent = formatDuration(seconds);
    uptime.dateTime = `PT${seconds}S`;
  }
  $("state").dataset.state = displayState;
  const stateLabel = states[displayState] || states.stopped;
  if ($("state").textContent !== stateLabel) $("state").textContent = stateLabel;
  $("run").disabled = unavailable;
  $("run").textContent = status.running ? "停止" : "启动";
  $("run").dataset.running = String(status.running);
  const sample = status.running && !switching() ? (isClash() ? overview?.traffic : status.traffic) : undefined;
  $("up").textContent = sample ? `${formatBytes(sample.up)}/s` : "—";
  $("down").textContent = sample ? `${formatBytes(sample.down)}/s` : "—";

  for (const [key, buttons] of [["mode", modeButtons], ["engine", engineButtons]]) {
    for (const control of buttons) {
      control.disabled = unavailable;
      control.setAttribute("aria-pressed", String(control.dataset[key] === cfg[key]));
    }
  }
  $("system-proxy").disabled = unavailable || !data.system_proxy_supported;
  $("system-proxy").setAttribute("aria-checked", String(Boolean(cfg.settings.system_proxy)));
  $("system-proxy").title = status.system_proxy_active ? "系统代理已接入 FlyxMesh"
    : cfg.settings.system_proxy ? "启动本地代理后生效" : "系统代理未接入 FlyxMesh";
  $("allow-lan").disabled = unavailable;
  $("allow-lan").setAttribute("aria-checked", String(Boolean(cfg.allow_lan)));
  $("theme").disabled = Boolean(busy || exiting);
  $("quit").disabled = Boolean(busy || exiting);
  $("copy").disabled = Boolean(exiting);
  const model = nodeModel();
  $("runtime").textContent = [engines[cfg.engine], cfg.mode !== "direct" ? model.primary : "",
    Number.isInteger(overview?.connections) ? `${overview.connections} 连接` : ""].filter(Boolean).join(" · ");
  $("routing-state").hidden = !data.system_proxy_supported;
  $("routing-state").textContent = displayState === "switching" ? "系统代理和 TUN · 切换中"
    : `系统代理 ${status.system_proxy_active ? "已接入" : "未接入"} · TUN ${status.tun_active ? "已接管" : "未接管"}`;
  const currentNode = $("active-node");
  const target = cfg.mode === "direct" ? "DIRECT" : model.target;
  const currentName = target === "DIRECT" ? "直连" : target === "REJECT" ? "拒绝"
    : target ? flaggedName(target) : model.primary ? "等待策略组选择节点" : "尚未配置节点";
  if (currentNode.title !== currentName) {
    currentNode.innerHTML = flagLabelHTML(currentName);
    currentNode.title = currentName;
  }
  const value = latency(model.current);
  $("delay-value").textContent = value.value;
  $("delay-value").dataset.tone = value.tone;
  const method = delayMethod(cfg.engine);
  $("current-delay").setAttribute("aria-label", `${value.value} · 测试当前节点延迟 · ${method.label}`);
  $("current-delay").title = value.reason || method.detail;
  $("current-delay").hidden = !model.current;
  $("current-delay").disabled = Boolean(unavailable || tests || !model.current || (isClash() && !status.running));
  renderSubscription();
  renderNodes(model);
}

async function mutate(action, payload) {
  if (!session || busy || exiting || !data) return;
  const current = session;
  stopPolling();
  if (action !== "theme") stopTests();
  showNotice("");
  busy = action;
  render();
  try {
    if (["run", "mode", "engine"].includes(action)) payload = { ...payload, previous_revision: status.revision };
    await api(action, current.signal, payload);
    if (current.signal.aborted) return;
    if (action === "quit") exiting = true;
    if (action === "sync") showNotice("订阅已同步", false);
  } catch (error) {
    if (!current.signal.aborted) showNotice(error.message || "操作失败");
  } finally {
    if (session === current) {
      busy = false;
      if (!exiting) await poll(true);
      render();
    }
  }
}

async function testNodes(ids, batch = false, resume = false) {
  if (!session || busy || tests || exiting || switching()) return;
  const unique = [...new Set(ids.filter(Boolean))];
  if (!unique.length) return;
  if (batch && !resume) lastBatch = new LatencyBatch(unique);
  if (batch) lastBatch.start(unique);
  const request = batch ? lastBatch.request : new AbortController();
  const { signal } = request;
  tests = { request, ids: new Set(unique), total: unique.length };
  const queue = unique.values();
  const clash = isClash();
  const action = clash ? "mihomo-delay" : isXray() ? "xray-test" : "test";
  render();
  async function worker() {
    for (const id of queue) {
      if (signal.aborted) return;
      let value, failure;
      try {
        const result = await api(action, signal, clash ? { name: id } : { id });
        failure = result.error;
        value = result.delay ?? result.latency_ms;
      } catch (error) {
        failure = error.message || "测速失败";
      }
      if (signal.aborted) return;
      const error = failure || (!Number.isFinite(value) || value < 0 || (clash && !value) ? "测速未返回有效延迟" : "");
      delays.set(id, { value, error, at: Date.now() });
      lastBatch?.record(id, error ? delayFailureState(error) : "available");
      tests.ids.delete(id);
      if (tests.timer === undefined) {
        tests.timer = setTimeout(() => {
          tests.timer = undefined;
          render();
        }, 80);
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(4, unique.length) }, worker));
  if (!signal.aborted) {
    stopTests(true);
    render();
  }
}

if (inPopover) {
  window.__flyxPopoverVisibility = setPopoverVisible;
  setTheme();
  systemTheme.addEventListener("change", setTheme);
  $("run").addEventListener("click", () => mutate("run", { running: !status.running }));
  $("system-proxy").addEventListener("click", () => mutate("system-proxy", { enabled: !config().settings.system_proxy }));
  $("allow-lan").addEventListener("click", () => mutate("allow-lan", { enabled: !config().allow_lan }));
  $("theme").addEventListener("change", (event) => mutate("theme", { theme: event.target.value }));
  $("quit").addEventListener("click", () => mutate("quit", {}));
  $("sync").addEventListener("click", () => mutate("sync", { id: feedID() }));
  $("current-delay").addEventListener("click", () => testNodes([nodeModel().current]));
  $("node-browse").addEventListener("click", () => browseNodes(!browsing));
  $("node-query").addEventListener("input", event => {
    if (!event.isComposing) showNodePage(0);
  });
  $("node-query").addEventListener("compositionend", () => showNodePage(0));
  $("node-locate").addEventListener("click", () => {
    const { selectedIndex } = nodeCatalog();
    if (selectedIndex < 0) return;
    favoritesOnly = false;
    $("node-query").value = "";
    showNodePage(Math.floor(selectedIndex / nodePageSize), "selected");
  });
  $("node-prev").addEventListener("click", () => showNodePage(nodePage - 1, "first"));
  $("node-next").addEventListener("click", () => showNodePage(nodePage + 1, "first"));
  $("favorites").addEventListener("click", () => {
    favoritesOnly = !favoritesOnly;
    showNodePage(0);
  });
  $("test").addEventListener("click", () => {
    if (tests) {
      stopTests(true);
      render();
    } else void testNodes(nodeModel().rows.map((row) => row.test), true);
  });
  $("page-retry").addEventListener("click", () => {
    if (!lastBatch || tests) return;
    void testNodes(lastBatch.nextIDs(), true, true);
    $("test").focus({ preventScroll: true });
  });
  $("page-dismiss").addEventListener("click", () => {
    lastBatch = undefined;
    render();
    ($("test").disabled ? $("node-browse") : $("test")).focus({ preventScroll: true });
  });
  for (const button of modeButtons) {
    button.addEventListener("click", () => {
      if (button.dataset.mode !== config().mode) void mutate("mode", { mode: button.dataset.mode });
    });
  }
  for (const button of engineButtons) {
    button.addEventListener("click", () => {
      if (button.dataset.engine !== config().engine) void mutate("engine", { engine: button.dataset.engine });
    });
  }
  for (const button of document.querySelectorAll("[data-open]")) {
    button.addEventListener("click", () => {
      if (native) native.postMessage({ action: "open-main", tab: button.dataset.open });
      else location.assign("/");
    });
  }
  document.addEventListener("keydown", event => {
    if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape") {
      if (browsing) {
        event.preventDefault();
        if ($("node-query").value) {
          $("node-query").value = "";
          showNodePage(0);
          $("node-query").focus();
        } else browseNodes(false);
      } else native?.postMessage({ action: "close-popover" });
      return;
    }
    if (event.altKey || !data) return;
    if (event.metaKey || event.ctrlKey) {
      if (!event.shiftKey && event.key.toLowerCase() === "f" && !$("node-browse").hidden) {
        event.preventDefault();
        browseNodes(true);
      }
      return;
    }
    const query = event.target === $("node-query");
    const list = $("nodes");
    if (!query && !list.contains(event.target)) return;
    if (event.key === "Enter" && query && list.childElementCount === 1) {
      event.preventDefault();
      list.firstElementChild.click();
    } else if (browsing && (event.key === "PageUp" || event.key === "PageDown")) {
      const forward = event.key === "PageDown";
      if (!$(forward ? "node-next" : "node-prev").disabled) {
        event.preventDefault();
        showNodePage(nodePage + (forward ? 1 : -1), "first");
      }
    } else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      const down = event.key === "ArrowDown";
      const next = down ? event.target.nextElementSibling : event.target.previousElementSibling;
      event.preventDefault();
      if (query) focusNode(down ? "first" : "last");
      else if (next) next.focus();
      else if (browsing && down && !$("node-next").disabled) showNodePage(nodePage + 1, "first");
      else if (browsing && !down && nodePage) showNodePage(nodePage - 1, "last");
      else if (browsing && !down) $("node-query").focus();
    }
  });

  $("copy").addEventListener("click", async () => {
    const current = session;
    const proxyURL = `http://127.0.0.1:${config().http_port}`;
    try {
      await navigator.clipboard.writeText(`export HTTP_PROXY=${proxyURL} HTTPS_PROXY=${proxyURL}`);
      if (!current || current !== session) return;
      const button = $("copy");
      button.textContent = "✓ 已复制";
      clearTimeout(copyTimer);
      copyTimer = setTimeout(() => { button.textContent = "复制终端代理"; }, 1500);
    } catch (error) {
      if (current && current === session) showNotice(error.message || "复制失败");
    }
  });

  if (!native) {
    const syncVisibility = () => window.__flyxPopoverVisibility(!document.hidden);
    document.addEventListener("visibilitychange", syncVisibility);
    syncVisibility();
  }
}
