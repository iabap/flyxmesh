import { escapeHTML as escape } from "./popover.js";

const $ = (selector) => document.querySelector(selector);
const phases = {
  preparing: "正在确认更新包",
  downloading: "正在下载更新包",
  verifying: "正在校验 SHA-256",
  extracting: "正在解压更新包",
  staging: "正在核对架构并暂存文件",
  cancelling: "正在取消更新",
  installing: "正在安装更新",
  restarting: "校验通过，正在重启",
};

function updateBadge(item, badge) {
  if (item.error || !item.latest) return badge("检查失败", "danger-chip");
  if (!item.current) return badge("未安装");
  if (item.current === "dev") return badge("开发版");
  if (item.has_update) return badge("可更新", "active");
  return badge("暂无更新", "good-chip");
}

// The same controls move with the user between the banner and Settings.
// Neither tab changes nor progress polls should collapse notes or steal focus.
export function bindUpdates({ api, askConfirm, badge, button, bytes, replaceMarkup, exiting, restarting, notify }) {
  const banner = $("#update-banner");
  const check = $("#check-updates");
  const message = $("#update-status");
  const panel = $("#app-update-result");
  const cores = $("#update-results");
  const title = $("#update-banner-title");
  const symbol = banner.querySelector(".update-symbol path");
  const detail = $("#update-banner-desc");
  const install = $("#update-banner-install");
  const cancel = $("#update-banner-cancel");
  const release = $("#update-banner-open");
  const dismiss = $("#update-banner-dismiss");
  const notes = $("#update-release-notes");
  const meter = $("#update-banner-progress");
  const bar = meter.querySelector("progress");
  const amount = $("#update-banner-progress-text");
  let settings = false;
  let dismissed = false;
  let latest = null;
  let lookup;
  let progress;
  let checking = false;
  let confirming = false;
  let pollTimer;
  let pollRequest;
  let pollFailures = 0;
  let requestingCancel = false;
  let checkFailed = false;
  let manualCheckStarted = false;

  const running = () => !!progress && Object.hasOwn(phases, progress.phase);
  const setMessage = (text, failed = false) => {
    message.hidden = !text;
    message.textContent = text;
    message.classList.toggle("update-warning", failed);
  };

  function render() {
    const active = running();
    const phase = progress?.phase;
    const failed = phase === "error" || phase === "interrupted";
    const updated = phase === "updated";
    const stopped = phase === "cancelled";
    const available = !!latest?.has_update;
    const version = progress?.version || latest?.latest || "";
    const canInstall = available && latest.can_install && /^[0-9a-f]{64}$/i.test(latest.sha256 || "");
    const recheck = !!progress?.recheck || ((stopped || failed) && !available);
    const focused = document.activeElement;

    check.disabled = active || confirming;
    check.textContent = checking ? "取消检查" : checkFailed || recheck ? "重新检查" : "检查更新";
    check.classList.toggle("primary", !checking && !active);
    $("#nav-update-badge").hidden = !(available || active);
    banner.hidden = !(active || ((settings || !dismissed) && (available || failed || stopped || updated || (settings && latest))));
    panel.hidden = !settings || banner.hidden;
    if (banner.hidden) return;

    const mode = active ? phase : failed || latest?.error ? "error" : stopped ? "cancelled" : available ? "available" : "current";
    if (banner.dataset.phase !== mode) {
      banner.dataset.phase = mode;
      symbol.setAttribute("d", mode === "current" ? "m5 12 4 4L19 6"
        : mode === "error" ? "M12 8v5m0 3h.01M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0"
        : "M12 3v12m-5-5 5 5 5-5M4 15v3a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-3");
    }
    const current = latest?.current ? `已安装 ${latest.current}` : "";
    const size = latest?.size > 0 ? bytes(latest.size) : "";
    let heading;
    let description;
    if (active) {
      heading = [version, phases[phase]].filter(Boolean).join(" · ");
      description = phase === "cancelling" ? "正在清理本次下载的文件。"
        : ["installing", "restarting"].includes(phase) ? "请稍候，应用将自动重新打开。"
        : "校验完成后将自动安装并重启，保留现有订阅和配置。";
    } else if (updated) {
      heading = `已更新至 FlyxMesh ${version}`;
      description = "应用已重新启动。";
    } else if (failed) {
      heading = [version, "更新未完成"].filter(Boolean).join(" · ");
      description = progress.error || "请稍后重试或查看发布页。";
    } else if (stopped && !available) {
      heading = "已取消更新";
      description = "重新检查后可再次选择安装包。";
    } else if (available) {
      heading = stopped ? `已取消更新 · ${version}` : `FlyxMesh ${version} 可用`;
      const note = latest.install_note || (canInstall ? "安装前校验 SHA-256" : "请从发布页下载匹配的安装包");
      description = [settings ? "" : current, size, note].filter(Boolean).join(" · ");
      if (latest.older_manifest || checkFailed) description += "（上次检查结果）";
    } else {
      heading = latest.error || !latest.latest ? "暂时无法确认版本" :
        latest.current === "dev" ? "当前为开发版" : "暂无可用更新";
      description = latest.error || (latest.latest ? `发布版本 ${latest.latest}` : "未获取到有效版本，请稍后重试。");
    }
    if (title.textContent !== heading) title.textContent = heading;
    if (detail.textContent !== description) detail.textContent = description;
    install.hidden = active || !(recheck || canInstall);
    install.disabled = checking || confirming;
    install.textContent = recheck ? "重新检查" : failed ? "重试更新" : "更新并重启";
    install.dataset.recheck = String(recheck);
    cancel.hidden = !["preparing", "downloading", "verifying", "extracting", "staging"].includes(phase) || !progress?.attempt;
    cancel.disabled = requestingCancel;
    cancel.textContent = phase === "downloading" ? "取消下载" : "取消更新";
    release.hidden = active;
    dismiss.hidden = active || settings;
    dismiss.textContent = failed || updated || stopped ? "关闭" : "稍后";
    notes.hidden = !available || !latest.notes || recheck;
    const content = notes.querySelector(".update-notes");
    const text = notes.hidden ? "" : latest.notes;
    if (content.textContent !== text) {
      notes.open = false;
      content.textContent = text;
    }
    meter.hidden = !active;
    if (active) {
      const done = Math.max(0, progress.downloaded || 0);
      const total = progress.total || 0;
      if (phase === "downloading" && total > 0) {
        bar.max = total;
        bar.value = Math.min(done, total);
        amount.textContent = `${bytes(done)} / ${bytes(total)} · ${Math.floor(100 * bar.value / total)}%`;
      } else {
        bar.removeAttribute("value");
        amount.textContent = phase === "downloading" && done ? `已下载 ${bytes(done)}` : "";
      }
      if (pollFailures) amount.textContent = "暂时无法读取进度，正在重试…";
    }
    if (banner.contains(focused) && focused.hidden) {
      const next = [cancel, install, release, title].find(node => !node.hidden && !node.disabled);
      next.focus({ preventScroll: true });
    }
  }

  function renderCores(items) {
    replaceMarkup(cores, items.map(item => `
      <li>
        <div class="update-detail">
          <strong>${escape(item.name)}</strong>
          <span class="small">${escape([item.current ? "当前 " + item.current : "", item.latest && item.latest !== item.current ? "发布 " + item.latest : ""].filter(Boolean).join(" · "))}</span>
          ${item.error ? `<span class="small update-warning">${escape(item.error)}</span>` : ""}
        </div>
        <div class="update-actions">
          ${updateBadge(item, badge)}
          ${item.has_update || !item.current || item.error ? button("查看发布页", "open-release", item.id, "quiet") : ""}
        </div>
      </li>`).join(""));
    cores.hidden = !items.length;
    $("#core-versions").hidden = items.length > 0;
    if (items.length) $("#core-version-note").textContent = "内置 HTTPS 随客户端更新。以下是其他内核的已安装版本和上游发布版本。";
  }

  function cancelCheck() {
    lookup?.abort();
    lookup = undefined;
    checking = false;
    setMessage("已取消检查");
    render();
  }

  async function checkUpdates(silent = false) {
    if (exiting() || confirming || running() || checking || (silent && manualCheckStarted)) return;
    lookup?.abort();
    const request = new AbortController();
    lookup = request;
    const timeout = setTimeout(() => request.abort(), 26000);
    if (!silent) {
      manualCheckStarted = true;
      checking = true;
      setMessage("正在检查客户端及内核版本…");
      render();
    }
    try {
      const { items, checked_at: checkedAt } = await api("check-updates", {}, request.signal);
      if (lookup !== request || exiting() || running()) return;
      const app = Array.isArray(items) && items.find(item => item?.id === "flyxmesh");
      if (!app || (!app.error && !app.latest)) throw new Error("未获取到有效的版本信息");
      if (silent && !app.has_update) return;
      latest = app;
      progress = undefined;
      dismissed = false;
      checkFailed = !!app.error;
      const coreItems = items.filter(item => ["mihomo", "singbox", "xray"].includes(item?.id));
      renderCores(coreItems);
      const date = Number.isFinite(Date.parse(checkedAt)) ? new Date(checkedAt) : new Date();
      const time = date.toLocaleTimeString("zh-CN", { hour: "2-digit", minute: "2-digit", hour12: false });
      const failures = items.filter(item => item?.error || !item?.latest).length;
      const upgrades = coreItems.filter(item => item.has_update).length;
      setMessage([`${time} 已检查`, upgrades ? `${upgrades} 个内核可更新` : "",
        failures ? `${failures} 项未能确认` : ""].filter(Boolean).join(" · "), failures > 0);
    } catch {
      if (lookup === request && !silent && !exiting()) {
        checkFailed = true;
        setMessage((request.signal.aborted ? "检查超时，请重试。" : "检查失败，请稍后重试。") +
          (latest ? "已保留上次结果。" : ""), true);
      }
    } finally {
      clearTimeout(timeout);
      if (lookup === request) {
        lookup = undefined;
        checking = false;
        render();
      }
    }
  }

  function stopPolling() {
    clearTimeout(pollTimer);
    pollRequest?.abort();
    pollRequest = undefined;
  }

  function acceptProgress(next) {
    if (!next?.phase || exiting()) return;
    progress = next;
    pollFailures = 0;
    if (next.phase === "cancelled") setMessage("已取消更新，临时文件已清理。");
    if (next.phase === "error") setMessage("更新未完成", true);
    render();
    if (next.phase === "restarting") {
      restarting();
      return;
    }
    if (running()) pollTimer = setTimeout(poll, 420);
  }

  async function poll(restore = false) {
    if (exiting()) return;
    stopPolling();
    const request = new AbortController();
    pollRequest = request;
    const timeout = setTimeout(() => request.abort(), 5500);
    try {
      const next = await api("update-progress", undefined, request.signal);
      if (pollRequest !== request || exiting()) return;
      const recent = next?.phase === "updated" || next?.phase === "interrupted";
      if (restore && !Object.hasOwn(phases, next?.phase) && !(recent && !manualCheckStarted)) return;
      if (!next?.phase) throw new Error();
      if (restore && !recent) {
        lookup?.abort();
        lookup = undefined;
        checking = false;
        setMessage("");
      }
      acceptProgress(next);
    } catch {
      if (pollRequest !== request || exiting() || restore) return;
      pollFailures++;
      render();
      pollTimer = setTimeout(poll, Math.min(6000, 900 * pollFailures));
    } finally {
      clearTimeout(timeout);
      if (pollRequest === request) pollRequest = undefined;
    }
  }

  async function startUpdate() {
    if (checking || running() || confirming || exiting()) return;
    if (install.dataset.recheck === "true") {
      await checkUpdates();
      return;
    }
    const item = latest;
    if (!item?.can_install || !item.has_update) return;
    confirming = true;
    const accepted = await askConfirm({
      title: `更新到 FlyxMesh ${item.latest}？`,
      message: `将下载${item.size > 0 ? " " + bytes(item.size) + " " : ""}更新包并校验 SHA-256。安装时会短暂断开代理并自动重启，订阅和配置将保留。`,
      confirmLabel: "更新并重启",
    });
    confirming = false;
    if (!accepted || item !== latest || running() || exiting()) return;
    stopPolling();
    const expected = { version: item.latest, sha256: item.sha256, size: item.size || 0 };
    progress = { version: item.latest, phase: "preparing" };
    dismissed = false;
    pollFailures = 0;
    setMessage("");
    render();
    try {
      const state = await api("install-update", expected);
      if (!state?.phase) throw new Error();
      acceptProgress(state);
    } catch {
      // The response may have been lost after the request reached the native client.
      progress = { phase: "error", version: item.latest, error: "无法确认更新是否开始，请重新检查。", recheck: true };
      render();
      await poll(true);
    }
  }

  async function cancelUpdate() {
    if (requestingCancel || !running() || !progress.attempt || cancel.hidden || exiting()) return;
    requestingCancel = true;
    stopPolling();
    render();
    try {
      const state = await api("cancel-update", { attempt: progress.attempt });
      if (!state?.phase) throw new Error();
      acceptProgress(state);
    } catch {
      notify("未能取消更新，正在刷新进度。", true);
      await poll();
    } finally {
      requestingCancel = false;
      render();
    }
  }

  check.onclick = () => checking ? cancelCheck() : void checkUpdates();
  install.onclick = () => void startUpdate();
  cancel.onclick = () => void cancelUpdate();
  dismiss.onclick = () => {
    dismissed = true;
    render();
  };

  return {
    startup() {
      void poll(true);
      setTimeout(() => { if (!progress) void checkUpdates(true); }, 3000);
    },
    setTab(name) {
      if (settings === (name === "settings")) return;
      settings = name === "settings";
      (settings ? panel : $("#update-slot")).append(banner);
      render();
    },
  };
}
