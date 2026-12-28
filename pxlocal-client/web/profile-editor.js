const $ = selector => document.querySelector(selector);
const keys = ["name", "host", "port", "username", "password", "sni", "upstream_ip", "insecure"];

function address(text) {
  if (text.includes(":")) {
    if (!/^[0-9a-f:.]+$/i.test(text)) return false;
    try { return !!new URL(`http://[${text}]/`).hostname; } catch { return false; }
  }
  const parts = text.split(".");
  return parts.length === 4 && parts.every(part => /^(0|[1-9]\d{0,2})$/.test(part) && Number(part) <= 255);
}

function host(value) {
  if (value.startsWith("[") && value.endsWith("]")) return address(value.slice(1, -1));
  const text = value.replace(/\.$/, "");
  if (text.includes(":") || /^[0-9]+(?:\.[0-9]+){3}$/.test(text)) return address(text);
  return text.length <= 253 && text.split(".").every(label => /^(?!-)[a-z0-9_-]{1,63}$/i.test(label) && !label.endsWith("-"));
}

function errors(draft) {
  const issues = {};
  if (!draft.host.trim()) issues.host = "请填写主机名或 IP 地址。";
  else if (!host(draft.host.trim())) issues.host = "请检查地址，无需协议、端口或路径。";
  if (!/^\d+$/.test(draft.port.trim()) || Number(draft.port) < 1 || Number(draft.port) > 65535) {
    issues.port = "整数 1–65535";
  }
  if (draft.sni.trim() && !host(draft.sni.trim())) issues.sni = "请填写有效的主机名或 IP。";
  if (draft.upstream_ip.trim() && !address(draft.upstream_ip.trim())) issues.upstream_ip = "请填写 IPv4 或 IPv6 地址。";
  if (draft.username.includes(":")) issues.username = "用户名不能含冒号。";
  if (draft.username && !draft.password) issues.password = "请同时填写密码。";
  if (draft.password && !draft.username) issues.username = "请同时填写用户名。";
  for (const key of ["username", "password"]) {
    if (/\p{Cc}/u.test(draft[key])) issues[key] = "请移除制表符等控制字符。";
  }
  return issues;
}

export function bindProfileEditor({ config, revision, notify, api, perform, refresh, resetNodeFilters, showDialog, askConfirm }) {
  const dialog = $("#profile-dialog");
  const form = $("#profile-form");
  const input = form.elements;
  const submit = $("#profile-save");
  const copy = $("#profile-copy");
  const remove = $("#profile-delete");
  const reload = $("#profile-reload");
  const reveal = $("#profile-reveal");
  let original = null, startingValues, attempted = false, saving = false;
  const touched = new Set();
  const hints = new Map();
  for (const key of keys) {
    if (["name", "insecure"].includes(key)) continue;
    const hint = document.createElement("span");
    hint.id = "profile-" + key + "-error";
    hint.className = "profile-error";
    hint.hidden = true;
    input[key].parentElement.append(hint);
    input[key].setAttribute("aria-describedby", hint.id);
    hints.set(key, hint);
  }

  function read() {
    const values = Object.fromEntries(keys.map(key => [key, input[key].value]));
    return { ...values, insecure: input.insecure.checked, id: original?.id || "" };
  }
  const dirty = () => {
    const values = read();
    return keys.some(key => values[key] !== startingValues[key]);
  };
  const current = () => config().profiles.find(node => node.id === original?.id);
  const stale = () => {
    if (!original) return false;
    const node = current();
    return !node || [...keys, "source", "feed", "protocol", "line_type"].some(key => node[key] !== original[key]);
  };

  function displayPassword(visible) {
    input.password.type = visible ? "text" : "password";
    reveal.setAttribute("aria-pressed", String(visible));
    reveal.textContent = visible ? "隐藏" : "显示";
  }

  function render() {
    if (!dialog.open) return;
    const conflict = stale();
    const issues = errors(read());
    for (const [key, hint] of hints) {
      const message = attempted || touched.has(key) ? issues[key] : "";
      hint.hidden = !message;
      hint.textContent = message || "";
      input[key].setAttribute("aria-invalid", String(!!message));
    }
    $("#tls-warning").hidden = !input.insecure.checked;
    const banner = $("#profile-conflict");
    const becameStale = conflict && banner.hidden;
    banner.hidden = !conflict;
    if (conflict) {
      const missing = !current();
      reload.hidden = missing;
      $("#profile-conflict-text").textContent = missing
        ? "节点已移除。草稿仍在这里，无法写回原节点。"
        : "节点已更新。加载最新内容会替换当前草稿。";
      if (becameStale) {
        displayPassword(false);
        dialog.scrollTop = 0;
      }
    }
    submit.disabled = conflict || saving || (!!original && !dirty());
    copy.disabled = remove.disabled = conflict || saving;
    reload.disabled = saving;
    for (const key of keys) {
      if (key === "insecure") input[key].disabled = saving;
      else input[key].readOnly = saving;
    }
    reveal.disabled = saving || !input.password.value;
    if (reveal.disabled) displayPassword(false);
  }

  function open(profile = null) {
    form.reset();
    touched.clear();
    attempted = false;
    original = profile;
    input.id.value = profile?.id || "";
    for (const key of keys) {
      if (key === "insecure") input.insecure.checked = !!profile?.insecure;
      else input[key].value = profile?.[key] ?? (key === "port" ? "443" : "");
    }
    displayPassword(false);
    startingValues = read();
    const feed = profile?.feed && config().feeds.find(item => item.id === profile.feed);
    $("#profile-title").textContent = original ? "编辑 HTTPS 节点" : "新增 HTTPS 节点";
    $("#profile-source").title = $("#profile-source").textContent = feed ? "订阅 · " + feed.name : "手动节点";
    $("#sync-warning").hidden = !profile?.feed;
    remove.hidden = copy.hidden = !original;
    copy.textContent = profile?.feed ? "另存为手动节点" : "保存副本";
    dialog.querySelector(".dialog-notice").hidden = true;
    if (!dialog.open) showDialog(dialog);
    render();
    dialog.scrollTop = 0;
    input.name.focus({ preventScroll: true });
  }

  async function close() {
    if (saving || !dialog.open) return;
    displayPassword(false);
    if (dirty() && !await askConfirm({
      title: "放弃未保存的修改？", message: "关闭后将丢失本次填写的内容。", confirmLabel: "放弃修改", danger: true,
    })) return;
    dialog.close();
  }

  async function save(action, button) {
    if (saving || stale() || !dialog.open) return render();
    const draft = read();
    if (action !== "delete-profile") {
      attempted = true;
      render();
      const first = form.querySelector('[aria-invalid="true"]');
      if (first) { first.focus(); return; }
    }
    const payload = { previous_revision: revision() };
    if (action !== "save-profile") payload.id = original.id;
    if (action === "delete-profile") {
      displayPassword(false);
      const endpoint = original.host.includes(":") ? `[${original.host}]:${original.port}` : `${original.host}:${original.port}`;
      const hint = original.feed ? "下次同步时可能重新添加。" : "删除后无法撤销。";
      if (!await askConfirm({ title: "删除此节点？", message: `将移除「${original.name}」(${endpoint})。${hint}`, confirmLabel: "删除节点", danger: true })) return;
    } else {
      payload.profile = { ...draft, port: Number(draft.port) };
    }
    await perform(async () => {
      saving = true;
      displayPassword(false);
      render();
      try {
        await api(action, payload);
      } catch (error) {
        await refresh().catch(() => {});
        if (stale()) dialog.scrollTop = 0;
        throw error;
      } finally {
        saving = false;
      }
      if ((!draft.id || action === "copy-profile") && !config().active_feed_id) resetNodeFilters();
      dialog.close();
      await refresh();
      notify(action === "copy-profile" ? "已将当前内容保存为手动节点，原节点未更改。" :
        action === "delete-profile" ? "节点已删除" : "节点已保存");
    }, button);
    render();
  }

  reveal.onclick = () => displayPassword(input.password.type === "password");
  window.addEventListener("blur", () => displayPassword(false));
  document.addEventListener("visibilitychange", () => { if (document.hidden) displayPassword(false); });
  form.oninput = render;
  form.addEventListener("focusout", e => { if (e.target.name) touched.add(e.target.name); render(); });
  form.onsubmit = event => { event.preventDefault(); if (!submit.disabled) void save("save-profile", submit); };
  remove.onclick = () => save("delete-profile", remove);
  copy.onclick = () => save("copy-profile", copy);
  reload.onclick = async () => {
    displayPassword(false);
    if (dirty() && !await askConfirm({ title: "重新加载节点？", message: "将用最新保存的配置替换当前草稿。", confirmLabel: "重新加载" })) return;
    const latest = current();
    if (latest) open(latest);
    else render();
  };
  $("#close-profile").onclick = close;
  dialog.addEventListener("cancel", event => { event.preventDefault(); void close(); });
  dialog.addEventListener("close", () => {
    if (dialog.open) return;
    form.reset();
    displayPassword(false);
    original = startingValues = null;
  });
  return { open, close, render };
}
