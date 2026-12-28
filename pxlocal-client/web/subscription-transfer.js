// Keep a failed attempt separate from a usable update with optional format warnings.
export function subscriptionNotice(feed) {
  const message = feed.sync_error?.trim();
  if (!message) return null;
  const attempted = Date.parse(feed.attempted_at);
  const saved = Date.parse(feed.synced_at);
  const hasTime = !!feed.attempted_at && !feed.attempted_at.startsWith("0001-") && Number.isFinite(attempted);
  const partial = hasTime && attempted <= saved;
  return { title: partial ? "部分格式未更新" : "本次同步失败", partial, message,
    attempted: hasTime ? new Date(attempted).toLocaleString("zh-CN", { hour12: false }) : "" };
}

// Keep fast pulls quiet. A slow operation owns its cancel handle and never
// puts the URL, token, or full request in the DOM or persistent storage.
export async function downloadSubscription({ api, showDialog, notify, refresh, opener }, action, data) {
  const dialog = document.querySelector("#subscription-progress");
  const title = dialog.querySelector("h2");
  const detail = dialog.querySelector("p");
  const time = dialog.querySelector("time");
  const stop = dialog.querySelector("button");
  const downloadID = Array.from(crypto.getRandomValues(new Uint8Array(16)),
    value => value.toString(16).padStart(2, "0")).join("");
  const started = performance.now();
  const update = action === "sync";
  let completed = false, timer;
  function tick() {
    const seconds = Math.floor((performance.now() - started) / 1000);
    time.textContent = seconds ? `已用 ${seconds} 秒` : "正在连接";
  }
  async function cancel(event) {
    event.preventDefault();
    if (completed || stop.disabled) return;
    stop.disabled = true;
    stop.textContent = "正在取消…";
    try {
      const accepted = await api("cancel-subscription", { download_id: downloadID });
      if (completed || accepted) return;
      title.textContent = "正在完成同步";
      detail.textContent = "下载已结束，正在确认保存结果。";
      stop.textContent = "请稍候";
    } catch {
      if (completed) return;
      detail.textContent = "未能取消下载，可再次尝试。";
      stop.textContent = "重试取消";
      stop.disabled = false;
    }
  }
  const delay = setTimeout(() => {
    title.textContent = update ? "正在更新订阅" : "正在拉取订阅";
    detail.textContent = update ? "下载并检查配置，确认可用后再替换现有节点。" : "正在下载并检查节点。取消后会保留输入的地址。";
    stop.disabled = false;
    stop.textContent = "取消下载";
    stop.onclick = cancel;
    dialog.addEventListener("cancel", cancel);
    tick();
    timer = setInterval(tick, 1000);
    showDialog(dialog, opener);
  }, 450);
  let result;
  try {
    result = await api(action, { ...data, download_id: downloadID });
  } catch (error) {
    await refresh();
    throw error;
  } finally {
    completed = true;
    clearTimeout(delay);
    clearInterval(timer);
    dialog.removeEventListener("cancel", cancel);
    stop.onclick = null;
    if (dialog.open) dialog.close();
  }
  if (result?.cancelled) {
    notify("下载已取消，配置未变");
    return false;
  }
  await refresh();
  notify("订阅已同步");
  return true;
}
