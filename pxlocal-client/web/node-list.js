// Keep rendering bounded independently for every expanded policy and the flat list.
// The caller retains all matches for totals, navigation and batch operations.
const size = 24;
const pagers = new WeakMap();

// The controller returns fresh objects even when only a delay or the current
// choice changed. Preserve search rows only for identical ordered membership.
export function samePolicyLayout(before, rows, after, names) {
  if (names.length !== rows.length) return false;
  for (let index = 0; index < names.length; index++) {
    const name = names[index];
    if (name !== rows[index].id) return false;
    const previous = before[name], next = after[name];
    if (previous.type !== next.type || previous.node_id !== next.node_id) return false;
    if (previous.all === next.all) continue;
    if (previous.all?.length !== next.all?.length) return false;
    if (previous.all?.some((member, i) => next.all[i] !== member)) return false;
  }
  return true;
}

function createPager(grid, render) {
  const state = { page: 0, render };
  const controls = (top) => {
    const bar = document.createElement("div");
    bar.className = "node-pages";
    bar.setAttribute("role", "group");
    bar.setAttribute("aria-label", "节点分页");
    bar.innerHTML = `<span class="small" ${top ? 'role="status"' : ""}></span>
      <button class="quiet" type="button" data-go="locate">定位当前</button>
      <div class="actions">
        <button class="quiet" type="button" data-go="prev">上一页</button>
        <label><input type="number" min="1" inputmode="numeric" aria-label="页码，回车跳转"><span></span></label>
        <button class="quiet" type="button" data-go="next">下一页</button>
      </div>`;
    const entry = bar.querySelector("input");
    const prev = bar.querySelector('[data-go="prev"]');
    const next = bar.querySelector('[data-go="next"]');
    const locate = bar.querySelector('[data-go="locate"]');
    const count = bar.firstElementChild;
    const total = entry.nextElementSibling;

    function move(page, direction) {
      state.page = Math.min(state.last, Math.max(0, page));
      entry.value = String(state.page + 1);
      render();
      if (direction === "locate") {
        const card = grid.querySelector(".selected");
        if (card) {
          card.scrollIntoView({ block: "center" });
          card.querySelector("button:enabled")?.focus({ preventScroll: true });
          return;
        }
      }
      const head = state.head.element;
      head.scrollIntoView({ block: "nearest" });
      const focus = direction ? head.querySelector(`[data-go="${direction}"]:enabled`) : head.querySelector("input");
      (focus || head.querySelector("button:enabled"))?.focus({ preventScroll: true });
      if (focus?.tagName === "INPUT") focus.select();
    }

    prev.onclick = () => move(state.page - 1, "prev");
    next.onclick = () => move(state.page + 1, "next");
    locate.onclick = () => move(state.current, "locate");
    entry.onkeydown = (event) => {
      if (event.key === "Enter" && !event.isComposing) {
        event.preventDefault();
        const page = entry.valueAsNumber;
        move(Number.isInteger(page) ? page - 1 : state.page);
      } else if (event.key === "Escape") {
        entry.value = String(state.page + 1);
      }
    };
    entry.onblur = () => { entry.value = String(state.page + 1); };

    return {
      element: bar,
      update(length, start) {
        count.textContent = `${start + 1}–${Math.min(length, start + size)} / ${length}`;
        total.textContent = `/ ${state.last + 1}`;
        entry.max = String(state.last + 1);
        if (entry !== document.activeElement) entry.value = String(state.page + 1);
        locate.hidden = state.current < 0;
        prev.disabled = !state.page;
        next.disabled = state.page === state.last;
      },
    };
  };
  state.head = controls(true);
  state.foot = controls(false);
  grid.before(state.head.element);
  grid.after(state.foot.element);
  return state;
}

export function nodePage(grid, nodes, key, selected, render) {
  let state = pagers.get(grid);
  if (nodes.length <= size) {
    if (state) {
      state.head.element.remove();
      state.foot.element.remove();
      pagers.delete(grid);
    }
    return nodes;
  }
  if (!state) {
    state = createPager(grid, render);
    pagers.set(grid, state);
  }
  if (state.key !== key) {
    state.page = 0;
    state.key = key;
  }
  state.last = Math.floor((nodes.length - 1) / size);
  state.page = Math.min(state.page, state.last);
  const start = state.page * size;
  state.current = selected == null ? -1 : Math.floor(nodes.findIndex(node => (node.member ?? node.id) === selected) / size);
  const revision = `${start}/${nodes.length}/${state.current}`;
  if (state.revision !== revision) {
    state.revision = revision;
    state.head.update(nodes.length, start);
    state.foot.update(nodes.length, start);
  }
  return nodes.slice(start, start + size);
}

// Arrow keys browse without applying a route. Follow the visible card columns
// instead of assuming the viewport or the number of columns in a nested group.
export function moveNodeFocus(event) {
  if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || event.isComposing) return;
  const from = event.target.closest(".node-choice");
  const grid = from?.closest(".node-grid");
  if (!grid || !["Home", "End", "PageUp", "PageDown", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"].includes(event.key)) return;
  const choices = () => [...grid.querySelectorAll(".node-choice")];
  let items = choices();
  const at = items.indexOf(from);
  const columns = Math.max(1, getComputedStyle(grid).gridTemplateColumns.split(/\s+/).length);
  let index = at;
  switch (event.key) {
    case "Home": index = 0; break;
    case "End": index = items.length - 1; break;
    case "ArrowLeft": index--; break;
    case "ArrowRight": index++; break;
    case "ArrowUp": index -= columns; break;
    case "ArrowDown": index += columns; break;
    default: {
      const pager = pagers.get(grid);
      if (!pager) return;
      const page = pager.page + (event.key === "PageDown" ? 1 : -1);
      if (page < 0 || page > pager.last) return;
      pager.page = page;
      pager.render();
      items = choices();
      break;
    }
  }
  event.preventDefault();
  index = Math.max(0, Math.min(index, items.length - 1));
  const target = items[index];
  if (target && !target.disabled) {
    target.focus({ preventScroll: true });
    target.closest(".node-card").scrollIntoView({ block: "nearest" });
  }
}

// Names from subscription files stay as text. Only local indexes are exposed as button values.
export function chooseNodeGroup({ node, choices, showDialog }) {
  const dialog = document.getElementById("node-groups-dialog");
  const search = dialog.querySelector("input");
  const list = dialog.querySelector("#node-groups-list");
  const hint = dialog.querySelector("#node-groups-hint");
  dialog.querySelector("#node-groups-context").textContent = node;
  dialog.querySelector(".close-dialog").onclick = () => dialog.close();
  const hasGroup = choices.some(choice => choice.group != null);
  hint.textContent = !hasGroup
    ? choices.length ? "此节点未加入策略组，可用于全局模式。" : "此节点未加入策略组，可测速、收藏或指定为分流规则的出口。"
    : choices.some(({ enabled }) => enabled) ? "点击需要切换到此节点的策略组。"
      : "当前已选中此节点，或所在的组由内核自动选择。";
  search.value = "";
  search.hidden = choices.length <= 8;
  let selection;
  function update() {
    const term = search.value.trim().toLocaleLowerCase();
    const fragment = document.createDocumentFragment();
    for (const [index, item] of choices.entries()) {
      if (term && !item.title.toLocaleLowerCase().includes(term)) continue;
      const button = document.createElement("button");
      button.type = "button";
      button.value = String(index);
      button.disabled = !item.enabled;
      button.setAttribute("aria-pressed", String(item.current));
      const label = document.createElement("strong");
      label.textContent = item.title;
      const subtitle = document.createElement("span");
      subtitle.textContent = item.detail;
      button.append(label, subtitle);
      fragment.append(button);
    }
    if (!fragment.childElementCount && term) fragment.append("没有匹配的策略组。");
    list.replaceChildren(fragment);
    list.scrollTop = 0;
  }
  search.oninput = update;
  list.onclick = (event) => {
    const button = event.target.closest("button:enabled");
    if (!button) return;
    selection = choices[Number(button.value)];
    dialog.close();
  };
  update();
  showDialog(dialog);
  if (!search.hidden) search.focus();
  return new Promise((resolve) => {
    dialog.addEventListener("close", () => {
      list.onclick = search.oninput = null;
      list.replaceChildren();
      search.value = "";
      resolve(selection);
    }, { once: true });
  });
}
