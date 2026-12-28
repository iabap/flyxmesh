const $ = selector => document.querySelector(selector);

// Record the physical key. Shift and Alt can change the typed character independently of its virtual key.
function chord(event) {
  const key = /^(Key[A-Z]|Digit[0-9])$/.test(event.code) ? event.code.slice(-1) : event.key.toUpperCase();
  const mods = [event.ctrlKey && "Ctrl", event.altKey && "Alt", event.shiftKey && "Shift", event.metaKey && "Win"].filter(Boolean);
  if (!mods.length || !/^(?:[A-Z0-9]|F(?:[1-9]|1[0-2]))$/.test(key)) return null;
  return [...mods, key].join("+");
}

export function bindHotkeys({ perform, api, refresh, notify }) {
  const form = $("#hotkey-form");
  const inputs = [...form.querySelectorAll("input")];
  const save = form.querySelector('[type="submit"]');
  const undo = $("#hotkey-undo");
  const clearAll = $("#hotkey-clear-all");
  const error = $("#hotkey-error");
  const read = () => Object.fromEntries(inputs.map(({ name, value }) => [name, value]));
  const same = (a, b) => inputs.every(({ name }) => (a[name] || "") === (b[name] || ""));
  let current = {}, baseline = {}, saving = false, feedback = "";

  function update() {
    const values = read();
    const dirty = !same(values, current);
    if (!dirty) baseline = current;
    const stale = !same(baseline, current);
    const conflicts = inputs.filter(input => input.value && inputs.some(other => input !== other && other.value === input.value));
    for (const input of inputs) {
      input.disabled = saving;
      input.title = input.value;
      input.setAttribute("aria-invalid", String(conflicts.includes(input)));
      input.closest(".hotkey-row").querySelector("button").disabled = saving || !input.value;
    }
    const count = inputs.filter(input => input.value).length;
    const summary = $("#hotkey-summary");
    summary.textContent = dirty ? "未保存" : count ? `已设置 ${count} 项` : "未设置";
    summary.classList.toggle("warning-chip", dirty);
    clearAll.disabled = saving || !count;
    undo.hidden = !dirty;
    undo.disabled = saving;
    save.disabled = saving || !dirty || stale || conflicts.length > 0;
    const duplicate = conflicts.length ? `${conflicts[0].value} 同时用于` + conflicts
      .filter(field => field.value === conflicts[0].value)
      .map(field => `「${field.labels[0].textContent}」`).join("和") + "，请换一个组合。" : "";
    const message = stale ? "快捷键已在其他位置更改。点「还原」载入最新设置。" : duplicate || feedback;
    if (message !== error.textContent) error.textContent = message;
    error.hidden = !message;
  }

  function reset() {
    baseline = current;
    feedback = "";
    for (const input of inputs) input.value = current[input.name] || "";
    update();
  }

  form.onkeydown = event => {
    const input = event.target;
    if (!inputs.includes(input) || event.key === "Tab" || event.isComposing) return;
    event.preventDefault();
    event.stopPropagation();
    if (event.repeat || ["Control", "Alt", "Shift", "Meta"].includes(event.key)) return;
    const value = ["Backspace", "Escape", "Delete"].includes(event.key) ? "" : chord(event);
    if (value !== null) input.value = value;
    feedback = value === null ? "请按住修饰键，再按字母、数字或 F1–F12。" : "";
    update();
  };
  form.onclick = event => {
    const clear = event.target.closest("[data-clear-hotkey]");
    if (!clear) return;
    const input = form.elements[clear.dataset.clearHotkey];
    feedback = "";
    input.value = "";
    update();
    input.focus({ preventScroll: true });
  };
  clearAll.onclick = () => {
    feedback = "";
    for (const input of inputs) input.value = "";
    update();
    inputs[0].focus({ preventScroll: true });
  };
  undo.onclick = () => {
    reset();
    inputs[0].focus({ preventScroll: true });
  };

  form.onsubmit = event => {
    event.preventDefault();
    if (save.disabled) return;
    perform(async () => {
      const bindings = read();
      saving = true;
      feedback = "";
      update();
      try {
        await api("hotkeys", { ...bindings, previous: baseline });
        baseline = current = bindings;
        notify("已保存快捷键");
      } catch (err) {
        feedback = err.message || "保存快捷键失败";
      } finally {
        saving = false;
        update();
      }
      await refresh();
    });
  };
  return saved => {
    const editing = !same(read(), baseline);
    current = saved || {};
    if (editing || saving) update();
    else reset();
  };
}
