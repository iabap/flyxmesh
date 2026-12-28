const $ = selector => document.querySelector(selector);
const google = "https://www.gstatic.com/generate_204";
const cloudflare = "https://cp.cloudflare.com/generate_204";

function presetFor(raw) {
  if (!raw || raw === google) return "default";
  return raw === cloudflare ? "cloudflare" : "custom";
}

// Give feedback without making a request or echoing a path, credentials or query parameters.
// The Go service also checks the complete address (including reserved IP ranges) before saving.
function preview(text) {
  const invalid = { error: "请填写不含账号和密码的公网 HTTP 或 HTTPS 地址。" };
  if (!text) return { hint: "请输入可信、直接返回 HTTP 204 的公网地址。" };
  if (text.length > 2048 || new TextEncoder().encode(text).length > 2048) return { error: "测速地址不能超过 2048 字节。" };
  const authority = /^https?:\/\/([^/?#]+)/i.exec(text)?.[1];
  if (!authority || authority.endsWith(":") || /[@%]/.test(authority) || /[\s\\\x00-\x1f\x7f-\x9f]/u.test(text)) return invalid;
  let url;
  try { url = new URL(text); } catch { return invalid; }
  const host = url.hostname.toLowerCase().replace(/\.$/, "");
  if (!host || url.port === "0" || host.includes("_") ||
      /(^|\.)(localhost|local|lan|home\.arpa)$/.test(host) || !host.startsWith("[") && !host.includes(".")) return invalid;
  if (/^\[(?:::1?|f[cd][a-f0-9]{2}:.*|fe[89ab][a-f0-9]:.*|ff[a-f0-9]{2}:.*)\]$/i.test(host)) return invalid;
  if (/^\d+(\.\d+){3}$/.test(host)) {
    const [a, b] = host.split(".").map(Number);
    if ([0, 10, 127].includes(a) || a >= 224 || a === 100 && b >= 64 && b <= 127 ||
        a === 169 && b === 254 || a === 172 && b >= 16 && b <= 31 || a === 192 && b === 168) return invalid;
  }
  const notes = [];
  if (url.protocol === "http:") notes.push("HTTP 明文传输，建议改用 HTTPS");
  if (text.split("#", 1)[0].includes("?")) notes.push("脱敏备份将省略此地址");
  return { hint: [url.origin, ...notes].join(" · "), caution: !!notes.length };
}

export function bindDelaySettings({ perform, api, refresh, notify }) {
  const form = $("#delay-test-form");
  const select = $("#delay-test-preset");
  const field = $("#delay-test-url");
  const reveal = $("#delay-test-visibility");
  const clear = $("#delay-test-clear");
  const save = $("#delay-test-save");
  const undo = $("#delay-test-undo");
  const status = $("#delay-test-status");
  let current, original = "", saving = false, failure = "";
  const customValue = raw => presetFor(raw) === "custom" ? raw : "";
  const edited = () => select.value !== presetFor(original) || field.value !== customValue(original);
  const address = () => select.value === "custom" ? field.value.trim() : select.value === "cloudflare" ? cloudflare : "";

  function displayURL(visible) {
    field.type = visible ? "text" : "password";
    reveal.textContent = visible ? "隐藏地址" : "显示地址";
    reveal.setAttribute("aria-pressed", String(visible));
  }

  function update() {
    const custom = select.value === "custom";
    const value = address();
    const result = custom ? preview(value) : {};
    const stale = current !== original;
    const error = stale ? "测速地址已在其他位置更改。点「还原」载入最新设置。" : result.error || failure;
    const message = error || result.hint || "";
    $("#delay-test-custom").hidden = !custom;
    field.setAttribute("aria-invalid", String(!!result.error));
    field.disabled = select.disabled = undo.disabled = saving;
    reveal.disabled = clear.disabled = saving || !field.value;
    save.disabled = saving || stale || !!result.error || custom && !value || (value || google) === (current || google);
    undo.hidden = !stale && !edited();
    if (status.textContent !== message) status.textContent = message;
    status.hidden = !message;
    status.classList.toggle("issue", !!error);
    status.classList.toggle("caution", !error && !!result.caution);
  }

  function reset() {
    original = current || "";
    failure = "";
    displayURL(false);
    select.value = presetFor(original);
    field.value = customValue(original);
    update();
  }

  function hide() {
    if (field.type !== "password") displayURL(false);
  }
  window.addEventListener("blur", hide);
  document.addEventListener("visibilitychange", () => { if (document.hidden) hide(); });
  select.onchange = () => {
    hide();
    failure = "";
    update();
    if (select.value === "custom") field.focus({ preventScroll: true });
  };
  field.oninput = () => {
    failure = "";
    if (!field.value) hide();
    update();
  };
  reveal.onclick = () => displayURL(field.type === "password");
  clear.onclick = () => {
    field.value = "";
    field.oninput();
    field.focus({ preventScroll: true });
  };
  undo.onclick = () => {
    reset();
    select.focus({ preventScroll: true });
  };
  form.onsubmit = event => {
    event.preventDefault();
    if (save.disabled) return;
    perform(async () => {
      saving = true;
      failure = "";
      hide();
      update();
      const url = address();
      try {
        await api("delay-test-url", { url, previous_delay_url: original });
        current = url;
        reset();
        notify("延迟测速地址已保存");
      } catch (err) {
        failure = err.message || "保存测速地址失败";
      } finally {
        saving = false;
        update();
      }
      await refresh();
    });
  };
  return {
    hide,
    render(saved = "") {
      if (current === saved) return;
      current = saved;
      if (!edited() || !saving && (address() || google) === (saved || google)) reset();
      else update();
    },
  };
}
