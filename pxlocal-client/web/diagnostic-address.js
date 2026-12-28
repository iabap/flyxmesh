// A shortened display value is never a request target. Only the explicit
// "仅保留站点" action replaces the user's original path and parameters.
function privateAddress(input) {
  const raw = input.trim();
  const tail = raw.replace(/^https?:\/\//i, "");
  if (!/[?#@\\]/.test(tail) && !tail.replace(/\/$/, "").includes("/")) return null;
  try {
    const url = new URL(raw.includes("://") ? raw : "https://" + raw);
    if (!["http:", "https:"].includes(url.protocol) || !url.hostname || /[\\\s]/.test(raw) ||
        raw.startsWith("//") || tail.startsWith("/") || url.port === "0") return {};
    return { origin: url.origin, credentials: !!(url.username || url.password) };
  } catch {
    return {};
  }
}

export function siteTraceOrigin(target) {
  if (target.id === "custom" && target.url) {
    try {
      const url = new URL(target.url);
      if (url.protocol === "http:" || url.protocol === "https:") return url.origin;
    } catch { /* Fall back to the validated host in an older probe result. */ }
  }
  return target.host;
}

export function bindDiagnosticAddress(input, changed = () => {}) {
  const note = document.getElementById(input.getAttribute("aria-describedby"));
  const caption = note.querySelector("span");
  const shorten = note.querySelector("button");
  let value = input.value;

  function render() {
    const details = privateAddress(value);
    const masked = !!details && document.activeElement !== input;
    const display = masked ? details.origin ? details.origin + "/…" : "地址已隐藏" : value;
    if (input.value !== display) input.value = display;
    input.toggleAttribute("data-masked", masked);
    note.hidden = !details;
    if (!details) return;
    const hint = !details.origin ? "请核对 HTTP(S) 地址" : details.credentials
      ? "请移除地址中的登录信息" : "将按完整地址检测";
    const action = details.origin ? "仅保留站点" : "清空";
    // WebKit can drop the click if blur replaces its pressed text node.
    if (caption.textContent !== hint) caption.textContent = hint;
    if (shorten.textContent !== action) shorten.textContent = action;
  }

  function set(next) {
    value = next;
    render();
  }
  function conceal() {
    if (document.activeElement === input && privateAddress(value)) input.blur();
    render();
  }

  input.addEventListener("focus", () => {
    const masked = input.hasAttribute("data-masked");
    render();
    if (masked) input.select();
  });
  input.addEventListener("blur", render);
  input.addEventListener("input", () => { set(input.value); changed(); });
  shorten.onclick = () => {
    set(privateAddress(value)?.origin || "");
    changed();
    input.focus({ preventScroll: true });
  };
  window.addEventListener("blur", conceal);
  document.addEventListener("visibilitychange", () => { if (document.hidden) conceal(); });
  render();
  return { get: () => value, set, conceal };
}
