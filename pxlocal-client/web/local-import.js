const $ = selector => document.querySelector(selector);
const privateLabel = /:\/\/|[?@/\\\p{Cc}\p{Bidi_Control}]|(?:token|password|secret|passwd|sig(?:nature)?|api[-_]?key|access[-_]?key)\s*[:=]|[a-z0-9_-]{32,}/iu;
const byteCount = text => new TextEncoder().encode(text).byteLength;
const formats = { flyx: "FLYX JSON", mihomo: "Mihomo YAML", singbox: "sing-box JSON", xray: "Xray 链接" };

function safeLabel(name) {
  return name.length <= 120 && !privateLabel.test(name);
}

function bindDraft(form, { bytes, notify, invalidate, preview }) {
  const kind = form.dataset.kind;
  const limit = kind === "flyx" ? 2 : 8;
  const max = limit * 1024 * 1024;
  const text = form.elements.text;
  const name = form.elements.namedItem("name");
  const file = form.elements.files;
  const content = form.querySelector(".offline-content");
  const reveal = form.querySelector(".offline-show");
  const clear = form.querySelector(".offline-clear");
  const submit = form.querySelector("button[type=submit]");
  let draft = "";
  let open = false;

  function render() {
    const selected = file.files[0];
    const masked = Boolean(draft) && !open;
    text.closest("label").hidden = masked || Boolean(selected);
    content.hidden = !selected && !draft;
    reveal.hidden = Boolean(selected) || draft.length > 128 * 1024;
    reveal.textContent = open ? "隐藏原文" : "查看原文";
    content.querySelector("span").textContent = selected ? `已选择文件 · ${bytes(selected.size)}` :
      draft ? `${open ? "正在编辑" : "已隐藏原文"} · ${bytes(byteCount(draft))}` : "";
    const list = form.querySelector(".file-list");
    list.textContent = selected && safeLabel(selected.name) ? selected.name : "";
    list.hidden = !list.textContent;
    file.closest(".dropzone").hidden = Boolean(draft);
    if (!open) text.value = "";
  }

  function hide() {
    if (!open && !text.value) return;
    draft = text.value;
    open = false;
    render();
  }

  function reset() {
    draft = "";
    open = false;
    form.reset();
    render();
  }

  function capture(value) {
    if (value.length > max || byteCount(value) > max) {
      notify(`内容不能超过 ${limit} MB`, true);
      return;
    }
    if (!value.trim() || file.files.length) return;
    invalidate();
    draft = value;
    open = false;
    render();
    (reveal.hidden ? clear : reveal).focus({ preventScroll: true });
  }
  text.addEventListener("paste", event => {
    if (!event.clipboardData || open) return;
    event.preventDefault();
    capture(event.clipboardData.getData("text/plain"));
  });
  text.addEventListener("input", () => {
    invalidate();
    if (!open) {
      if (text.value.length > 1) {
        const value = text.value;
        text.value = "";
        capture(value);
      } else open = Boolean(text.value);
    }
  });
  text.addEventListener("blur", event => {
    if (event.relatedTarget !== reveal && event.relatedTarget !== clear) hide();
  });
  reveal.addEventListener("click", () => {
    if (open) { hide(); return; }
    text.value = draft;
    open = true;
    render();
    text.focus();
  });
  clear.addEventListener("click", () => {
    invalidate();
    draft = text.value = file.value = "";
    open = false;
    render();
    text.focus();
  });
  name.addEventListener("input", invalidate);
  file.addEventListener("change", () => {
    invalidate();
    if (file.files[0]?.size > max) {
      file.value = "";
      notify(`文件不能超过 ${limit} MB`, true);
    }
    render();
  });
  form.addEventListener("submit", event => {
    event.preventDefault();
    hide();
    const selected = file.files[0];
    if (!selected && !draft.trim()) {
      notify("请粘贴配置内容或选择文件", true);
      text.focus();
      return;
    }
    const label = name.value.trim();
    if (!safeLabel(label)) {
      notify("请使用简短的配置名称，避免包含链接、密钥或路径", true);
      name.focus();
      return;
    }
    const fallback = kind !== "flyx" && selected && safeLabel(selected.name) ? selected.name : "";
    preview({ kind, name: label || fallback, draft, selected, limit, submit });
  });
  return { reset, hide };
}

export function bindLocalImport({ api, perform, refresh, notify, showDialog, navigateTabs, engines, bytes }) {
  const dialog = $("#import-dialog");
  const close = $("#close-import");
  const title = $("#import-title");
  const review = $("#import-review");
  const submit = $("#offline-save");
  const back = $("#offline-back");
  const activate = $("#offline-activate");
  const replace = $("#offline-replace");
  const copy = $("#offline-copy");
  const tabs = [...dialog.querySelectorAll("[role=tab]")];
  let controller;
  let current;
  let saving = false;

  function invalidate() {
    controller?.abort();
    dialog.querySelector(".dialog-notice").hidden = true;
  }

  const drafts = [...dialog.querySelectorAll(".import")].map(form => bindDraft(form, { bytes, notify, invalidate, preview }));
  const conceal = () => drafts.forEach(draft => draft.hide());
  window.addEventListener("blur", conceal);
  document.addEventListener("visibilitychange", () => { if (document.hidden) conceal(); });
  function selectTab(selected) {
    invalidate();
    conceal();
    for (const tab of tabs) {
      const active = tab === selected;
      tab.setAttribute("aria-selected", String(active));
      tab.tabIndex = active ? 0 : -1;
      document.getElementById(tab.getAttribute("aria-controls")).hidden = !active;
    }
  }
  tabs.forEach(tab => { tab.onclick = () => selectTab(tab); });
  $("#import-tabs").onkeydown = event => navigateTabs(event, tabs, "horizontal", selectTab);

  function edit(restore) {
    const button = current?.opener;
    current = null;
    review.hidden = true;
    $("#import-edit").hidden = false;
    $("#offline-name").textContent = "";
    title.textContent = "离线导入配置";
    invalidate();
    if (restore) button?.focus();
  }
  function wipe() {
    edit(false);
    drafts.forEach(draft => draft.reset());
    $("#offline-impact").textContent = "";
  }
  $("#setup-offline").onclick = $("#open-import").onclick = () => {
    wipe();
    showDialog(dialog);
    $("#import-tabs [aria-selected=true]").focus();
  };
  close.onclick = () => { if (!saving) dialog.close(); };
  dialog.addEventListener("close", () => { if (!dialog.open) wipe(); });
  dialog.addEventListener("cancel", event => {
    if (!current && !saving) return;
    event.preventDefault();
    if (!saving) edit(true);
  });
  back.onclick = () => edit(true);

  async function preview({ kind, name, draft, selected, limit, submit: opener }) {
    invalidate();
    controller = new AbortController();
    const { signal } = controller;
    opener.disabled = true;
    opener.textContent = "正在解析…";
    try {
      let text = draft;
      if (selected) {
        const raw = await selected.arrayBuffer();
        if (signal.aborted) return;
        try { text = new TextDecoder("utf-8", { fatal: true }).decode(raw); }
        catch { throw new Error("无法读取该文件，请使用 UTF-8 文本。"); }
      }
      if (byteCount(text) > limit * 1024 * 1024) throw new Error(`内容不能超过 ${limit} MB`);
      const input = { kind, name, texts: [text] };
      const plan = await api("import-preview", input, signal);
      if (signal.aborted || !dialog.open) return;
      current = { input, opener, plan, mode: plan.copy_name ? "copy" : "create" };
      $("#offline-origin").textContent = `${selected ? "本地文件" : "粘贴内容"} · ${bytes(byteCount(text))}`;
      showReview(plan);
    } catch (error) {
      if (!signal.aborted && dialog.open) {
        notify(error.message || "无法解析，请检查格式", true);
        dialog.querySelector(".dialog-notice").scrollIntoView({ block: "nearest" });
      }
    } finally {
      opener.disabled = false;
      opener.textContent = "预览导入";
    }
  }

  function showReview(p) {
    title.textContent = p.duplicate ? "已导入相同配置" : "确认离线导入";
    $("#import-edit").hidden = true;
    review.hidden = false;
    $("#offline-name").textContent = p.name;
    $("#offline-format").textContent = formats[p.kind];
    const summary = $("#offline-summary");
    const stats = [["本地节点", p.nodes], ["策略组", p.groups], ["规则", p.rules]];
    if (["flyx", "xray"].includes(p.kind)) stats.splice(1, 2, ["已跳过", p.skipped]);
    else if (p.remote) stats.push(["远程资源", p.remote]);
    summary.replaceChildren(...stats.map(([label, count]) => {
      const pair = document.createElement("div");
      const term = document.createElement("dt");
      const value = document.createElement("dd");
      term.textContent = label;
      value.textContent = count.toLocaleString();
      pair.append(term, value);
      return pair;
    }));
    const notes = [];
    if (p.replace_blocked && !p.duplicate) notes.push(p.replace_blocked);
    if (p.remote) notes.push("未下载远程资源，实际可用数量以启动内核后为准。");
    if (p.skipped) notes.push(p.kind === "flyx" ? `已合并 ${p.skipped} 条重复节点，保留首次出现的配置。` :
      p.kind === "xray" ? `已跳过 ${p.skipped} 条重复或不支持的链接。` : `统计未计入 ${p.skipped} 条重名或无名称的记录。`);
    if (p.insecure) notes.push(`${p.insecure} 个节点关闭了证书验证，请确认来源可信。`);
    const banner = $("#offline-notes");
    banner.hidden = !notes.length;
    banner.replaceChildren(...notes.map(text => {
      const row = document.createElement("li");
      row.textContent = text;
      return row;
    }));
    $("#offline-choices").hidden = p.duplicate || !p.can_replace;
    const previous = p.previous_partial ? `至少 ${p.previous_nodes}` : p.previous_nodes;
    $("#offline-conflict").textContent = `${p.active ? "与当前配置同名" : "已有同名配置"} · 原有 ${previous} 个本地节点`;
    activate.checked = p.activate_default;
    updateDecision();
    dialog.scrollTop = 0;
    $("#offline-name").focus({ preventScroll: true });
  }

  function updateDecision() {
    const { plan: p, mode } = current;
    const replacing = mode === "replace";
    const updating = replacing && p.active;
    copy.setAttribute("aria-pressed", String(!replacing));
    replace.setAttribute("aria-pressed", String(replacing));
    $("#offline-activate-row").hidden = p.duplicate || !p.can_activate || updating;
    const impact = $("#offline-impact");
    const lines = [];
    if (p.duplicate) {
      lines.push("已有相同内容的离线订阅。没有写入文件，当前来源和线路未变。");
    } else {
      if (mode === "copy") lines.push(`将另存为「${p.copy_name}」，保留原配置。`);
      if (replacing) {
        lines.push("将覆盖原内容，保留已有的节点排除和规则设置。");
        if (p.replace_hidden) lines.push(`现有规则会隐藏 ${p.replace_hidden} 个本地节点。`);
      }
      if (updating) lines.push("当前来源将使用新配置。");
      else if (!p.can_activate) {
        lines.push("仅保存，不切换当前来源。");
        lines.push(p.nodes || p.remote_nodes ? `使用时请选择 ${engines[p.engine]} 内核。` : "未识别到本地节点。");
      }
      else lines.push(activate.checked ? "将切换到此来源。" : "当前来源和线路保持不变。");
      if (p.running && (updating || activate.checked)) lines.push("代理正在运行，现有连接可能中断。");
    }
    impact.textContent = lines.join("");
    impact.dataset.caution = String(replacing || p.running && activate.checked);
    submit.textContent = p.duplicate ? "完成" : replacing ? "确认替换" : mode === "copy" ? "另存为副本" : "确认导入";
    submit.classList.toggle("danger", replacing);
  }
  copy.onclick = () => { current.mode = "copy"; updateDecision(); };
  replace.onclick = () => { current.mode = "replace"; updateDecision(); };
  activate.onchange = updateDecision;

  review.addEventListener("submit", event => {
    event.preventDefault();
    if (!current || saving) return;
    const { input, mode, plan } = current;
    if (plan.duplicate) { dialog.close(); return; }
    const change = activate.checked && !$("#offline-activate-row").hidden;
    const updating = mode === "replace" && plan.active;
    perform(async () => {
      saving = true;
      dialog.dataset.saving = "";
      for (const control of [activate, close, back, copy, replace]) control.disabled = true;
      submit.textContent = "正在保存…";
      try {
        await api(`import-${plan.kind}`, { ...input, review: plan.review, mode, activate: change });
      } catch (error) {
        if (error.message?.includes("重新预览")) edit(true);
        throw error;
      } finally {
        saving = false;
        delete dialog.dataset.saving;
        for (const control of [activate, close, back, copy, replace]) control.disabled = false;
        if (current) updateDecision();
      }
      dialog.close();
      const message = updating ? "已更新当前来源" : change ? "已导入并设为当前来源" : "已保存，当前来源和线路未变";
      try {
        await refresh();
        notify(`${message} · ${plan.nodes} 个本地节点`, false, 5200);
      } catch {
        notify(`${message}。列表暂时无法刷新，请稍后重试。`, true);
      }
    }, submit);
  });
}
