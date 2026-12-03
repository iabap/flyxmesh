import type {
  StaticProxyBindingItem,
  StaticProxyItem,
  StaticProxySourcesData,
} from "@/api/static_proxy";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import toast from "react-hot-toast";
import {
  Activity,
  FolderGit2,
  Layers,
  Pencil,
  Plus,
  RefreshCw,
  RotateCw,
  Share2,
  Trash2,
} from "lucide-react";

import {
  deleteStaticProxyBinding,
  getStaticProxyBindingSources,
  listStaticProxies,
  listStaticProxyBindings,
  probeStaticProxyBinding,
  retryStaticProxyBindingSync,
  toggleStaticProxyBinding,
} from "@/api/static_proxy";
import { AnimatedPage } from "@/components/animated-page";
import {
  EmptyHint,
  FilterPills,
  ListRow,
  PageHeader,
  PageToolbar,
  type RowStatus,
} from "@/components/page-kit";
import { PageLoadingState } from "@/components/page-state";
import { useI18n } from "@/i18n";
import {
  BatchBindingModal,
  BindingFormModal,
} from "@/pages/static_proxy/binding-form";
import {
  BindingGroupsModal,
  BindingShareModal,
  RebindModal,
} from "@/pages/static_proxy/share-modal";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Chip } from "@/shadcn-bridge/heroui/chip";
import { Switch } from "@/shadcn-bridge/heroui/switch";

type SyncFilter = "all" | "applied" | "pending" | "failed";

function bindingRowStatus(item: StaticProxyBindingItem): RowStatus {
  if (!item.enabled || !item.staticProxyActive) return "off";
  if (item.syncStatus === "failed") return "bad";
  if (item.syncStatus === "pending") return "warn";

  return "ok";
}

export default function StaticProxyBindingsPage() {
  const { t } = useI18n();
  const [loading, setLoading] = useState(true);
  const [items, setItems] = useState<StaticProxyBindingItem[]>([]);
  const [proxies, setProxies] = useState<StaticProxyItem[]>([]);
  const [sources, setSources] = useState<StaticProxySourcesData | null>(null);
  const [query, setQuery] = useState("");
  const [syncFilter, setSyncFilter] = useState<SyncFilter>("all");
  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<StaticProxyBindingItem | null>(null);
  const [batchOpen, setBatchOpen] = useState(false);
  const [shareItem, setShareItem] = useState<StaticProxyBindingItem | null>(
    null,
  );
  const [rebindItem, setRebindItem] = useState<StaticProxyBindingItem | null>(
    null,
  );
  const [groupsItem, setGroupsItem] = useState<StaticProxyBindingItem | null>(
    null,
  );
  const [probingId, setProbingId] = useState<number | null>(null);
  const [retrying, setRetrying] = useState(false);

  const loadSequence = useRef(0);

  const load = useCallback(
    async (silent = false) => {
      const sequence = ++loadSequence.current;

      try {
        const [bindRes, poolRes, srcRes] = await Promise.all([
          listStaticProxyBindings(),
          listStaticProxies({ page: 1, pageSize: 500 }),
          getStaticProxyBindingSources(),
        ]);

        if (sequence !== loadSequence.current) return;

        setItems(bindRes.code === 0 ? (bindRes.data?.items ?? []) : []);
        setProxies(poolRes.code === 0 ? (poolRes.data?.items ?? []) : []);
        setSources(srcRes.code === 0 ? srcRes.data : null);
        const failure = [bindRes, poolRes, srcRes].find(
          (res) => res.code !== 0,
        );

        if (failure) toast.error(failure.msg || t("加载组合列表失败"));
      } catch {
        if (sequence !== loadSequence.current) return;
        setItems([]);
        setProxies([]);
        setSources(null);
        if (!silent) toast.error(t("加载组合列表失败"));
      } finally {
        if (sequence === loadSequence.current) setLoading(false);
      }
    },
    [t],
  );

  useEffect(() => {
    void load();
  }, [load]);

  const counts = useMemo(() => {
    let applied = 0;
    let pending = 0;
    let failed = 0;

    for (const item of items) {
      if (item.syncStatus === "applied") applied++;
      else if (item.syncStatus === "pending") pending++;
      else if (item.syncStatus === "failed") failed++;
    }

    return { all: items.length, applied, pending, failed };
  }, [items]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();

    return items.filter((item) => {
      if (syncFilter !== "all" && item.syncStatus !== syncFilter) return false;
      if (!q) return true;

      return (
        item.name.toLowerCase().includes(q) ||
        item.chainSummary.toLowerCase().includes(q) ||
        item.staticProxyName.toLowerCase().includes(q) ||
        item.staticProxyExitIp.toLowerCase().includes(q) ||
        item.targetNodeName.toLowerCase().includes(q) ||
        item.entryEndpoints.some((ep) => ep.toLowerCase().includes(q))
      );
    });
  }, [items, query, syncFilter]);

  const handleToggle = async (
    item: StaticProxyBindingItem,
    enabled: boolean,
  ) => {
    try {
      const res = await toggleStaticProxyBinding(item.id, enabled);

      if (res.code !== 0) {
        toast.error(res.msg || t("切换失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") toast(res.msg);
      else toast.success(enabled ? t("已启用并同步") : t("已停用并撤销账号"));
      await load(true);
    } catch {
      toast.error(t("切换失败"));
    }
  };

  const handleProbe = async (item: StaticProxyBindingItem) => {
    setProbingId(item.id);
    try {
      const res = await probeStaticProxyBinding(item.id);

      if (res.code !== 0) {
        toast.error(res.msg || t("链路探测失败"));

        return;
      }
      const d = res.data;

      if (d.ok) {
        toast.success(
          t("{mode}探测通过 · 出口 {ip} · {ms}ms", {
            mode: d.mode === "end_to_end" ? t("端到端") : t("分段"),
            ip: d.exitIp || "-",
            ms: d.latencyMs ?? d.entryLatencyMs ?? "-",
          }),
        );
      } else {
        toast.error(d.error || t("链路异常"));
      }
      await load(true);
    } catch {
      toast.error(t("链路探测失败"));
    } finally {
      setProbingId(null);
    }
  };

  const handleDelete = async (item: StaticProxyBindingItem) => {
    if (!window.confirm(t("确认删除组合「{name}」？", { name: item.name }))) {
      return;
    }
    try {
      const res = await deleteStaticProxyBinding(item.id);

      if (res.code !== 0) {
        toast.error(res.msg || t("删除失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") toast(res.msg);
      else toast.success(t("已删除并同步清理内核配置"));
      await load(true);
    } catch {
      toast.error(t("删除失败"));
    }
  };

  const handleRetryAll = async () => {
    setRetrying(true);
    try {
      const res = await retryStaticProxyBindingSync(0);

      if (res.code !== 0) {
        toast.error(res.msg || t("重试失败"));

        return;
      }
      if (res.data.warnings?.length) {
        toast.error(res.data.warnings.join("；"));
      } else {
        toast.success(t("已重试 {n} 个内核同步", { n: res.data.retriedCount }));
      }
      await load(true);
    } catch {
      toast.error(t("重试失败"));
    } finally {
      setRetrying(false);
    }
  };

  return (
    <AnimatedPage className="px-4 py-6 lg:px-10 lg:py-8">
      <PageHeader
        description={t(
          "将服务器节点或中转隧道与静态 IP 池自由组合，生成服务端链式出站与单跳直出订阅",
        )}
        primary={{
          key: "create",
          label: t("新建组合"),
          icon: <Plus className="h-4 w-4" />,
          onPress: () => {
            setEditing(null);
            setFormOpen(true);
          },
        }}
        secondary={{
          key: "batch",
          label: t("批量排列组合"),
          icon: <Layers className="h-4 w-4" />,
          onPress: () => setBatchOpen(true),
        }}
        title={t("静态 IP 组合")}
      />

      <PageToolbar
        more={[
          {
            key: "refresh",
            label: t("刷新"),
            icon: <RefreshCw className="h-4 w-4" />,
            onPress: () => void load(),
          },
        ]}
        placeholder={t("搜索组合名、隧道、节点或出口 IP")}
        primary={
          counts.pending + counts.failed > 0
            ? {
                key: "retry-sync",
                label: retrying ? t("同步中...") : t("重试失败同步"),
                icon: <RotateCw className="h-4 w-4" />,
                disabled: retrying,
                onPress: () => void handleRetryAll(),
              }
            : undefined
        }
        search={query}
        onSearch={setQuery}
      />

      <div className="mb-3">
        <FilterPills<SyncFilter>
          items={[
            { key: "all", label: t("全部"), count: counts.all },
            {
              key: "applied",
              label: t("已生效"),
              count: counts.applied,
              tone: "success",
            },
            {
              key: "pending",
              label: t("待同步"),
              count: counts.pending,
              tone: "warning",
            },
            {
              key: "failed",
              label: t("同步失败"),
              count: counts.failed,
              tone: "danger",
            },
          ]}
          value={syncFilter}
          onChange={setSyncFilter}
        />
      </div>

      {loading ? (
        <PageLoadingState message={t("正在加载静态 IP 组合...")} />
      ) : filtered.length === 0 ? (
        <EmptyHint
          action={{
            key: "create-empty",
            label: t("新建静态 IP 组合"),
            icon: <Plus className="h-4 w-4" />,
            onPress: () => {
              setEditing(null);
              setFormOpen(true);
            },
          }}
          text={t(
            "暂无静态 IP 组合绑定。先在「静态 IP 池」导入代理，再选择服务器入站或中转隧道即可自由组合。",
          )}
        />
      ) : (
        <div className="rounded-xl border border-divider bg-background">
          {filtered.map((item) => (
            <ListRow
              key={item.id}
              badges={
                <>
                  <Chip size="sm" variant="flat">
                    {item.sourceType === "tunnel" ? t("中转") : t("直连")}
                  </Chip>
                  <Chip size="sm" variant="flat">
                    {item.targetKernelType.toUpperCase()} ·{" "}
                    {item.targetInboundProtocol.toUpperCase()}
                  </Chip>
                  <Chip
                    color={
                      item.syncStatus === "applied"
                        ? "success"
                        : item.syncStatus === "failed"
                          ? "danger"
                          : "warning"
                    }
                    size="sm"
                    variant="flat"
                  >
                    {item.syncStatus === "applied"
                      ? t("已生效")
                      : item.syncStatus === "failed"
                        ? t("同步失败")
                        : t("待同步")}
                  </Chip>
                  {!item.staticProxyActive && (
                    <Chip color="danger" size="sm" variant="flat">
                      {t("上游已停用/到期")}
                    </Chip>
                  )}
                  {item.groupIds.length > 0 && (
                    <Chip color="secondary" size="sm" variant="flat">
                      {t("{n} 订阅组", { n: item.groupIds.length })}
                    </Chip>
                  )}
                </>
              }
              meta={
                <div className="space-y-0.5">
                  <div className="truncate">{item.chainSummary}</div>
                  <div className="truncate font-mono text-[11px] text-default-400">
                    入口 {item.entryEndpoints.join(", ") || "-"} · 凭据{" "}
                    {item.routeUser}
                    {item.compatibleFormats.length > 0
                      ? ` · 格式 ${item.compatibleFormats.join("/")}`
                      : ""}
                    {item.syncError ? ` · 错误: ${item.syncError}` : ""}
                  </div>
                </div>
              }
              right={
                <div className="flex items-center gap-1">
                  <Switch
                    isSelected={item.enabled}
                    size="sm"
                    onValueChange={(v) => void handleToggle(item, v)}
                  />
                  <Button
                    size="sm"
                    startContent={<RefreshCw className="h-3.5 w-3.5" />}
                    variant="flat"
                    onPress={() => setRebindItem(item)}
                  >
                    {t("换绑")}
                  </Button>
                  <Button
                    isIconOnly
                    aria-label={t("链路探测")}
                    isLoading={probingId === item.id}
                    size="sm"
                    variant="light"
                    onPress={() => void handleProbe(item)}
                  >
                    <Activity className="h-4 w-4" />
                  </Button>
                  <Button
                    isIconOnly
                    aria-label={t("分享与订阅")}
                    size="sm"
                    variant="light"
                    onPress={() => setShareItem(item)}
                  >
                    <Share2 className="h-4 w-4" />
                  </Button>
                  <Button
                    isIconOnly
                    aria-label={t("订阅节点组")}
                    size="sm"
                    variant="light"
                    onPress={() => setGroupsItem(item)}
                  >
                    <FolderGit2 className="h-4 w-4" />
                  </Button>
                  <Button
                    isIconOnly
                    aria-label={t("编辑")}
                    size="sm"
                    variant="light"
                    onPress={() => {
                      setEditing(item);
                      setFormOpen(true);
                    }}
                  >
                    <Pencil className="h-4 w-4" />
                  </Button>
                  <Button
                    isIconOnly
                    aria-label={t("删除")}
                    color="danger"
                    size="sm"
                    variant="light"
                    onPress={() => void handleDelete(item)}
                  >
                    <Trash2 className="h-4 w-4" />
                  </Button>
                </div>
              }
              status={bindingRowStatus(item)}
              statusTitle={item.syncStatus}
              title={item.name}
              onPress={() => setShareItem(item)}
            />
          ))}
        </div>
      )}

      {formOpen && (
        <BindingFormModal
          key={editing?.id ?? "new"}
          editing={editing}
          isOpen={formOpen}
          proxies={proxies}
          sources={sources}
          onClose={() => setFormOpen(false)}
          onSaved={() => void load(true)}
        />
      )}
      <BatchBindingModal
        isOpen={batchOpen}
        proxies={proxies}
        sources={sources}
        onClose={() => setBatchOpen(false)}
        onCreated={() => void load(true)}
      />
      {shareItem && (
        <BindingShareModal
          key={shareItem.id}
          binding={items.find((item) => item.id === shareItem.id) ?? shareItem}
          onClose={() => setShareItem(null)}
          onUpdated={() => void load(true)}
        />
      )}
      {rebindItem && (
        <RebindModal
          key={rebindItem.id}
          binding={rebindItem}
          proxies={proxies}
          onClose={() => setRebindItem(null)}
          onRebound={() => void load(true)}
        />
      )}
      {groupsItem && (
        <BindingGroupsModal
          key={groupsItem.id}
          binding={groupsItem}
          nodeGroups={sources?.nodeGroups ?? []}
          onClose={() => setGroupsItem(null)}
          onSaved={() => void load(true)}
        />
      )}
    </AnimatedPage>
  );
}
