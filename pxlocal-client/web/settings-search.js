// Search only the built-in catalogue. Never index URLs, credentials or user-provided labels.
const destinations = [
  ["外观主题", "settings", "#appearance-choices :checked", "主题颜色 深色 浅色 跟随系统 暗色 夜间 白天 皮肤 theme light dark system waiguanzhuti anse shense qianse"],
  ["侧边栏布局", "settings", "#sidebar-choices :checked", "侧栏 导航 精简 展开 跟随窗口 宽度 sidebar navigation cebianlan daohang"],
  ["HTTP 与 SOCKS5 监听端口", "overview", "#ports [name=http_port]", "本地代理 本机 端口号 监听地址 port localhost 127.0.0.1 7890 7891 bendidaili jiantingduankou"],
  ["系统代理绕过名单", "settings", "#proxy-bypass-value", "排除代理 跳过 局域网 白名单 例外 直连 bypass no_proxy raoguo baimingdan"],
  ["系统代理", "overview", "[data-setting=system_proxy]", "系统集成 系统接入 proxy xitongdaili", "system"],
  ["TUN 透明代理", "overview", "[data-setting=tun]", "系统集成 虚拟网卡 流量接管 VPN 管理员 toumingdaili", "desktop"],
  ["允许局域网连接", "overview", "#allow-lan", "本地代理 共享 其他设备 局域网代理 LAN juyuwang gongxiang"],
  ["终端代理命令", "overview", "#terminal-proxy button", "本地代理 命令行 环境 bash git curl shell powershell cmd terminal zhongduan"],
  ["用户环境变量", "overview", "[data-setting=env_vars]", "系统集成 代理 HTTP_PROXY HTTPS_PROXY env huanjingbianliang", "windows"],
  ["开机自启", "overview", "[data-setting=auto_start]", "系统集成 登录启动 自动启动 自启动 startup kaijiziqi", "windows"],
  ["全局快捷键", "overview", "#global-hotkeys summary", "系统集成 键盘 热键 快捷方式 shortcut hotkey kuaijiejian rejian", "windows"],
  ["切换代理内核", "sidebar", ".engine-switch [aria-pressed=true]", "引擎 HTTPS Mihomo Clash sing-box Xray engine core dailineihe qiehuanneihe"],
  ["分流模式", "sidebar", "#modes [aria-pressed=true]", "代理模式 全局 直连 规则 路由 mode fenliumoshi zhilian quanju"],
  ["自动故障转移", "profiles", "#auto-failover", "节点设置 自动切换 备用节点 可用性 断线 failover fallback zidongguzhangzhuanyi zidongqiehuan"],
  ["切换时断开旧连接", "settings", "#settings-interrupt-switch", "节点设置 切换节点 关闭连接 中断 断开连接 interrupt qiehuan duankailianjie"],
  ["延迟测速地址", "settings", "#delay-test-preset", "节点测速 延迟 测速网址 测速链接 网络 URL 204 latency ping test cesudizhi yanchiceshi"],
  ["节点布局", "profiles", "#node-display [aria-pressed=true]", "节点显示 卡片 列表 布局 排列 layout list jiedianbuju kapian liebiao"],
  ["订阅排除关键词", "profiles", "#node-feed-filter", "节点设置 节点筛选 过滤 隐藏 排除关键字 filter paichuguanjianci guolv", "feed"],
  ["配置备份与迁移", "settings", "#backup-export", "导入配置 导出配置 恢复数据 脱敏 完整备份 backup restore json peizhibeifen qianyi daoru daochu"],
  ["客户端更新", "settings", "#check-updates", "FlyxMesh 关于 当前版本 检查更新 升级 安装包 下载 校验 发布页 SHA256 update version guanyu banben gengxin shengji xiazai anzhuang"],
  ["代理内核版本", "settings", "#core-versions-title", "内核更新 引擎 信息 HTTPS Mihomo Clash sing-box Xray core version neihebanben"],
  ["分流规则", "rules", "#rules h1", "自定义规则 订阅规则 路由 直连 拦截 域名 rule fenliuguize luyou"],
  ["订阅管理", "subscriptions", "#subscriptions h1", "同步 添加 订阅链接 导入 本地配置 来源 subscription dingyueguanli laqu tongbu"],
  ["域名链路诊断", "site-probes", "#domain-trace-target", "出口 检测 DNS 握手 HTTPS trace yuming lianluzhenduan"],
  ["运行日志", "logs", "#log-search", "调试 诊断 报告 排查 日志级别 log debug yunxingrizhi"],
];
const places = { settings: "设置与更新", overview: "概览", sidebar: "内核与模式", profiles: "节点", rules: "分流规则",
  subscriptions: "订阅", "site-probes": "检测", logs: "日志" };
const normalize = value => value.normalize("NFKC").toLowerCase().replace(/[-_]/gu, "");
const entries = destinations.map(([title, pane, selector, aliases, availability]) => ({
  title, pane, selector, availability, key: normalize(title), index: normalize(`${title} ${aliases} ${places[pane]}`),
}));

export function bindSettingsSearch({ available, reveal, conceal }) {
  const $ = selector => document.querySelector(selector);
  const input = $("#settings-search");
  const clear = $("#settings-clear");
  const options = $("#settings-options");
  const stack = $("#settings .settings-stack");
  const shortcut = $("#settings-shortcut");
  const results = $("#settings-matches");
  let matches = [];
  let current = -1;
  let highlight;

  function select(index, scroll = false) {
    if (!matches.length) return;
    options.children[current]?.setAttribute("aria-selected", "false");
    current = (index + matches.length) % matches.length;
    const choice = options.children[current];
    choice.setAttribute("aria-selected", "true");
    input.setAttribute("aria-activedescendant", choice.id);
    if (scroll) choice.scrollIntoView({ block: "nearest" });
  }

  function render() {
    const terms = normalize(input.value).trim().split(/\s+/u).filter(Boolean);
    const searching = !!terms.length;
    const flags = available();
    clear.hidden = !input.value;
    shortcut.hidden = !!input.value;
    if (searching && results.hidden) conceal();
    results.hidden = !searching;
    stack.hidden = searching;
    input.removeAttribute("aria-activedescendant");
    current = -1;
    matches = searching ? entries.filter(item => (!item.availability || flags[item.availability])
      && terms.every(term => item.index.includes(term))) : [];
    const score = item => terms.reduce((sum, term) => {
      if (item.key === term) return sum + 3;
      if (item.key.startsWith(term)) return sum + 2;
      return sum + Number(item.key.includes(term));
    }, 0);
    matches.sort((a, b) => score(b) - score(a));
    input.setAttribute("aria-expanded", String(!!matches.length));
    options.hidden = $("#settings-input-help").hidden = !matches.length;
    $("#settings-no-match").hidden = !!matches.length;
    $("#settings-count").textContent = matches.length ? `找到 ${matches.length} 项设置` : "没有匹配的设置";
    options.replaceChildren(...matches.map(({ title, pane }, index) => {
      const row = document.createElement("div");
      row.id = `setting-choice-${index}`;
      row.dataset.index = index;
      row.setAttribute("role", "option");
      row.setAttribute("aria-selected", "false");
      const label = document.createElement("span");
      const name = document.createElement("strong");
      name.textContent = title;
      const location = document.createElement("span");
      location.className = "small";
      location.textContent = places[pane];
      label.append(name, location);
      row.append(label);
      return row;
    }));
    select(0);
  }

  function reset() {
    if (!input.value && results.hidden) return;
    input.value = "";
    render();
  }

  function jump(index) {
    const entry = matches[index];
    if (!entry) return;
    const { pane, selector, availability } = entry;
    if (availability && !available()[availability]) return render();
    reset();
    reveal(pane, selector);
    const control = $(selector);
    if (!control || control.closest("[hidden]")) return;
    const details = control.closest("details");
    if (details) details.open = true;
    // A locked field must still lead to its explanation, never toggle an
    // adjacent setting or run a check on behalf of the user.
    const group = control.closest("label.setting, [role=group], [role=radiogroup], details, form, section.surface") || control;
    const focus = control.disabled ? details?.querySelector("summary") || group : control;
    if (focus.tabIndex < 0 && !focus.hasAttribute("tabindex")) focus.tabIndex = -1;
    focus.focus({ preventScroll: true });
    focus.scrollIntoView({ block: "center", inline: "nearest" });
    highlight?.();
    group.classList.add("setting-jump");
    const end = () => {
      group.classList.remove("setting-jump");
      focus.removeEventListener("blur", end);
      clearTimeout(timer);
    };
    const timer = setTimeout(end, 2400);
    focus.addEventListener("blur", end);
    highlight = end;
  }

  input.addEventListener("input", render);
  input.addEventListener("keydown", event => {
    if (event.isComposing || event.altKey || event.ctrlKey || event.metaKey) return;
    if (event.key === "Escape" && input.value) reset();
    else if (event.key === "Enter" && matches.length) jump(current);
    else if (event.key === "ArrowDown" && matches.length) select(current + 1, true);
    else if (event.key === "ArrowUp" && matches.length) select(current - 1, true);
    else return;
    event.preventDefault();
  });
  options.addEventListener("mousedown", event => event.preventDefault());
  options.addEventListener("click", event => {
    const row = event.target.closest("[role=option]");
    if (row) jump(Number(row.dataset.index));
  });
  clear.onclick = () => { reset(); input.focus(); };
  return {
    focus() { input.focus(); input.select(); },
    sync(mac) {
      shortcut.textContent = mac ? "⌘ K" : "Ctrl K";
      if (input.value) render();
    },
    reset,
  };
}
