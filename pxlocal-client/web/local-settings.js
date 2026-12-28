const $ = selector => document.querySelector(selector);

function report(element, text, issue) {
  if (element.textContent !== text) element.textContent = text;
  element.classList.toggle("issue", Boolean(issue));
}

function validPort(value) {
  return /^[0-9]+$/.test(value) && Number(value) >= 1 && Number(value) <= 65535;
}

function parseBypass(input) {
  if (input.length > 4096 || new TextEncoder().encode(input).length > 4096) {
    return { error: "绕过名单不能超过 4096 字节。" };
  }
  const entries = new Map();
  let duplicate = 0;
  for (const part of input.split(/[,;\n]/)) {
    const value = part.replace(/^ +| +$/g, "");
    if (!value) continue;
    const key = value.toLowerCase();
    if (key !== "<local>" && (value.includes("://") || !/^[a-zA-Z0-9.*?_:/\[\]-]+$/.test(value))) {
      return { error: "请填写域名或地址，无需协议和网址路径。请检查空格和特殊字符。" };
    }
    if (entries.has(key)) duplicate++;
    else entries.set(key, value);
  }
  return { text: [...entries.values()].join(";"), count: entries.size, duplicate };
}

// Keep each draft independent. Status updates may arrive during an edit or
// while another local window is saving a new configuration.
export function bindLocalSettings({ perform, api, refresh, notify }) {
  const form = $("#ports");
  const { http_port: http, socks_port: socks } = form.elements;
  const portSave = form.querySelector('[type="submit"]');
  const portUndo = $("#undo-ports");
  const portDefault = $("#reset-ports");
  const bypassForm = $("#proxy-bypass-form");
  const bypass = $("#proxy-bypass-value");
  const bypassSave = bypassForm.querySelector('[type="submit"]');
  const bypassUndo = $("#proxy-bypass-undo");
  const bypassClear = $("#proxy-bypass-reset");
  let current, portBase, bypassBase;
  let locked = false;
  let saving = false;

  function updatePorts() {
    if (!current) return;
    const a = http.value.trim();
    const b = socks.value.trim();
    const stale = portBase && (portBase.http_port !== current.http_port || portBase.socks_port !== current.socks_port);
    const collision = validPort(a) && Number(a) === Number(b);
    const error = stale ? "监听端口已在其他位置更改。请先点「还原」载入新值。" :
      !validPort(a) || !validPort(b) ? "端口必须是 1–65535 之间的整数。" :
      collision ? "HTTP 和 SOCKS5 端口不能相同。" : "";
    const dirty = Number(a) !== current.http_port || Number(b) !== current.socks_port;
    if (!stale && http.value === String(current.http_port) && socks.value === String(current.socks_port)) portBase = undefined;
    http.disabled = socks.disabled = locked || saving;
    http.setAttribute("aria-invalid", String(!validPort(a) || collision));
    socks.setAttribute("aria-invalid", String(!validPort(b) || collision));
    portDefault.disabled = locked || saving || a === "7890" && b === "7891";
    portSave.disabled = locked || saving || !!error || !dirty;
    portUndo.hidden = !portBase;
    portUndo.disabled = saving;
    report($("#ports-hint"), error || (locked ? "停止代理后可修改监听端口。" :
      "默认 HTTP 7890、SOCKS5 7891。保存后生效。"), error);
  }

  function updateBypass() {
    if (!current) return;
    const saved = current.settings.proxy_bypass || "";
    const stale = bypassBase !== undefined && bypassBase !== saved;
    const result = parseBypass(bypass.value);
    if (!stale && bypass.value === saved.replaceAll(";", "\n")) bypassBase = undefined;
    const error = stale ? "绕过名单已在其他位置更改。请先点「还原」载入新值。" : result.error;
    const summary = result.count ? `去重后 ${result.count} 项${result.duplicate ? ` · 合并 ${result.duplicate} 项重复内容` : ""}`
      : "未设置自定义绕过地址。";
    report($("#proxy-bypass-summary"), error || summary, error);
    bypass.setAttribute("aria-invalid", String(!!result.error));
    bypass.disabled = saving;
    bypassSave.disabled = saving || !!error || saved === result.text;
    bypassUndo.hidden = bypassBase === undefined;
    bypassUndo.disabled = saving;
    bypassClear.disabled = saving || !bypass.value;
  }

  function readPorts() {
    portBase = undefined;
    http.value = current.http_port;
    socks.value = current.socks_port;
    updatePorts();
  }

  function readBypass() {
    bypassBase = undefined;
    bypass.value = (current.settings.proxy_bypass || "").replaceAll(";", "\n");
    updateBypass();
  }

  function editPorts() {
    portBase ??= { http_port: current.http_port, socks_port: current.socks_port };
    updatePorts();
  }
  function editBypass() {
    bypassBase ??= current.settings.proxy_bypass || "";
    updateBypass();
  }

  async function save(action, input, button, done, message) {
    if (saving || button.disabled) return;
    saving = true;
    try {
      await perform(async () => {
        updatePorts();
        updateBypass();
        await api(action, input);
        await refresh();
        done();
        notify(message);
      }, button);
    } finally {
      saving = false;
      updatePorts();
      updateBypass();
    }
  }

  form.oninput = editPorts;
  portDefault.onclick = () => {
    http.value = "7890";
    socks.value = "7891";
    editPorts();
    http.focus();
  };
  portUndo.onclick = () => { readPorts(); http.focus(); };
  form.onsubmit = event => {
    event.preventDefault();
    updatePorts();
    if (portBase) void save("ports", { http_port: Number(http.value), socks_port: Number(socks.value),
      previous_ports: portBase }, portSave, readPorts, "监听端口已保存");
  };

  bypass.oninput = editBypass;
  bypassClear.onclick = () => { bypass.value = ""; editBypass(); bypass.focus(); };
  bypassUndo.onclick = () => { readBypass(); bypass.focus(); };
  bypassForm.onsubmit = event => {
    event.preventDefault();
    updateBypass();
    if (bypassBase !== undefined) void save("proxy-bypass", { text: parseBypass(bypass.value).text,
      previous_bypass: bypassBase }, bypassSave, readBypass, "绕过名单已保存");
  };

  return {
    render(config) {
      current = config;
      if (!portBase) readPorts(); else updatePorts();
      if (bypassBase === undefined) readBypass(); else updateBypass();
    },
    setLocked(value) {
      if (locked === value) return;
      locked = value;
      updatePorts();
    },
  };
}
