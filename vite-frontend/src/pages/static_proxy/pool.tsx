import type { StaticProxyItem } from "@/api/static_proxy";

import { useCallback, useEffect, useMemo, useState } from "react";
import toast from "react-hot-toast";
import {
  Activity,
  Pencil,
  Plus,
  RefreshCw,
  Trash2,
  Upload,
} from "lucide-react";

import {
  deleteStaticProxy,
  listStaticProxies,
  probeStaticProxy,
  probeStaticProxyBatch,
  MAX_STATIC_PROXY_BATCH_PROBE,
} from "@/api/static_proxy";
import { AnimatedPage } from "@/components/animated-page";
import {
  EmptyHint,
  FilterPills,
  ListRow,
  PageHeader,
  PageToolbar,
  ToolbarSelect,
  formatDate,
  type RowStatus,
} from "@/components/page-kit";
import { PageLoadingState } from "@/components/page-state";
import { useI18n } from "@/i18n";
import { StaticProxyImportModal } from "@/pages/static_proxy/import-modal";
import { ProxyFormModal } from "@/pages/static_proxy/proxy-form";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Chip } from "@/shadcn-bridge/heroui/chip";

type StatusFilter = "all" | "online" | "offline" | "unknown";
const ROWS_PER_BATCH = 100;

function rowStatusOf(item: StaticProxyItem): RowStatus {
  if (!item.enabled || item.expired) return "off";
  if (item.status === "online") return "ok";
  if (item.status === "offline") return "bad";

  return "warn";
}

export default function StaticProxyPoolPage() {
  const { t } = useI18n();
  const [loading, setLoading] = useState(true);
  const [items, setItems] = useState<StaticProxyItem[]>([]);
  const [query, setQuery] = useState("");
  const [statusFilter, setStatusFilter] = useState<StatusFilter>("all");
  const [protoFilter, setProtoFilter] = useState("all");
  const [visibleCount, setVisibleCount] = useState(ROWS_PER_BATCH);
  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<StaticProxyItem | null>(null);
  const [importOpen, setImportOpen] = useState(false);
  const [probingId, setProbingId] = useState<number | null>(null);
  const [batchProbing, setBatchProbing] = useState(false);

  const load = useCallback(
    async (silent = false) => {
      try {
        // Search, counts and batch probes operate on the entire pool.
        const res = await listStaticProxies();

        if (res.code === 0) {
          setItems(res.data?.items ?? []);
        } else if (!silent) {
          toast.error(res.msg || t("加载静态 IP 池失败"));
        }
      } catch {
        if (!silent) toast.error(t("加载静态 IP 池失败"));
      } finally {
        setLoading(false);
      }
    },
    [t],
  );

  useEffect(() => {
    void load();
  }, [load]);

  const counts = useMemo(() => {
    let online = 0;
    let offline = 0;
    let unknown = 0;

    for (const item of items) {
      if (item.status === "online") online++;
      else if (item.status === "offline") offline++;
      else unknown++;
    }

    return { all: items.length, online, offline, unknown };
  }, [items]);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();

    return items.filter((item) => {
      if (statusFilter !== "all" && item.status !== statusFilter) return false;
      if (protoFilter !== "all" && item.protocol !== protoFilter) return false;
      if (!q) return true;

      return (
        item.name.toLowerCase().includes(q) ||
        item.host.toLowerCase().includes(q) ||
        item.exitIp.toLowerCase().includes(q) ||
        item.region.toLowerCase().includes(q) ||
        item.countryCode.toLowerCase().includes(q) ||
        item.remark.toLowerCase().includes(q) ||
        (item.tags || []).some((tg) => tg.toLowerCase().includes(q))
      );
    });
  }, [items, query, statusFilter, protoFilter]);

  useEffect(() => {
    setVisibleCount(ROWS_PER_BATCH);
  }, [query, statusFilter, protoFilter]);

  const handleProbeOne = async (item: StaticProxyItem) => {
    setProbingId(item.id);
    try {
      const res = await probeStaticProxy(item.id);

      if (res.code !== 0) {
        toast.error(res.msg || t("测活失败"));

        return;
      }
      if (res.data.result.ok) {
        toast.success(
          t("在线 · 出口 {ip} · {ms}ms", {
            ip: res.data.result.exitIp || "-",
            ms: res.data.result.latencyMs ?? "-",
          }),
        );
      } else {
        toast.error(res.data.result.error || t("代理不可达"));
      }
      await load(true);
    } catch {
      toast.error(t("测活请求失败"));
    } finally {
      setProbingId(null);
    }
  };

  const handleProbeBatch = async () => {
    const ids = filtered.map((x) => x.id);

    if (ids.length === 0) return;
    setBatchProbing(true);
    try {
      const res = await probeStaticProxyBatch(
        ids.slice(0, MAX_STATIC_PROXY_BATCH_PROBE),
      );

      if (res.code !== 0) {
        toast.error(res.msg || t("批量测活失败"));

        return;
      }
      toast.success(
        t("测活完成：在线 {ok} / 离线 {bad}", {
          ok: res.data.onlineCount,
          bad: res.data.offlineCount,
        }),
      );
      const omitted =
        Math.max(0, ids.length - MAX_STATIC_PROXY_BATCH_PROBE) +
        res.data.omittedCount;

      if (omitted > 0) {
        toast(t("本次未探测 {count} 个静态 IP", { count: omitted }));
      }
      await load(true);
    } catch {
      toast.error(t("批量测活失败"));
    } finally {
      setBatchProbing(false);
    }
  };

  const handleDelete = async (item: StaticProxyItem) => {
    if (
      !window.confirm(
        t("确认删除静态 IP「{name}」？", {
          name: item.name,
        }),
      )
    ) {
      return;
    }
    try {
      const res = await deleteStaticProxy(item.id);

      if (res.code !== 0) {
        toast.error(res.msg || t("删除失败"));

        return;
      }
      toast.success(t("已删除"));
      await load(true);
    } catch {
      toast.error(t("删除失败"));
    }
  };

  return (
    <AnimatedPage className="px-4 py-6 lg:px-10 lg:py-8">
      <PageHeader
        description={t(
          "集中纳管第三方静态住宅/ISP 代理（SOCKS5 / HTTP），支持批量导入与出口测活",
        )}
        primary={{
          key: "add",
          label: t("新增静态 IP"),
          icon: <Plus className="h-4 w-4" />,
          onPress: () => {
            setEditing(null);
            setFormOpen(true);
          },
        }}
        secondary={{
          key: "import",
          label: t("批量导入"),
          icon: <Upload className="h-4 w-4" />,
          onPress: () => setImportOpen(true),
        }}
        title={t("静态 IP 池")}
      />

      <PageToolbar
        more={[
          {
            key: "refresh",
            label: t("刷新列表"),
            icon: <RefreshCw className="h-4 w-4" />,
            onPress: () => void load(),
          },
        ]}
        placeholder={t("搜索名称、代理地址、出口 IP、地区或标签")}
        primary={{
          key: "probe-all",
          label: batchProbing ? t("测活中...") : t("一键测活"),
          icon: <Activity className="h-4 w-4" />,
          disabled: batchProbing || filtered.length === 0,
          onPress: () => void handleProbeBatch(),
        }}
        search={query}
        onSearch={setQuery}
      >
        <ToolbarSelect
          ariaLabel={t("协议筛选")}
          options={[
            { value: "all", label: t("全部协议") },
            { value: "socks5", label: "SOCKS5" },
            { value: "http", label: "HTTP" },
          ]}
          value={protoFilter}
          onChange={setProtoFilter}
        />
      </PageToolbar>

      <div className="mb-3">
        <FilterPills<StatusFilter>
          items={[
            { key: "all", label: t("全部"), count: counts.all },
            {
              key: "online",
              label: t("在线"),
              count: counts.online,
              tone: "success",
            },
            {
              key: "offline",
              label: t("离线"),
              count: counts.offline,
              tone: "danger",
            },
            {
              key: "unknown",
              label: t("未检测"),
              count: counts.unknown,
              tone: "warning",
            },
          ]}
          value={statusFilter}
          onChange={setStatusFilter}
        />
      </div>

      {loading ? (
        <PageLoadingState message={t("正在加载静态 IP 池...")} />
      ) : filtered.length === 0 ? (
        <EmptyHint
          action={{
            key: "add-empty",
            label: t("批量导入静态 IP"),
            icon: <Upload className="h-4 w-4" />,
            onPress: () => setImportOpen(true),
          }}
          text={t(
            "暂无匹配的静态 IP 代理，可点击右上角新增或批量导入第三方 SOCKS5/HTTP 代理。",
          )}
        />
      ) : (
        <div className="rounded-xl border border-divider bg-background">
          {filtered.slice(0, visibleCount).map((item) => {
            const expiryText = item.expiresAt
              ? formatDate(item.expiresAt)
              : t("长期");

            return (
              <ListRow
                key={item.id}
                badges={
                  <>
                    <Chip size="sm" variant="flat">
                      {item.protocol.toUpperCase()}
                    </Chip>
                    {item.udpEnabled ? (
                      <Chip color="primary" size="sm" variant="flat">
                        UDP
                      </Chip>
                    ) : (
                      <Chip size="sm" variant="flat">
                        TCP-Only
                      </Chip>
                    )}
                    {item.countryCode && (
                      <Chip size="sm" variant="flat">
                        {item.countryCode}
                      </Chip>
                    )}
                    {item.expired && (
                      <Chip color="danger" size="sm" variant="flat">
                        {t("已到期")}
                      </Chip>
                    )}
                    {!item.enabled && (
                      <Chip color="default" size="sm" variant="flat">
                        {t("已停用")}
                      </Chip>
                    )}
                    {item.bindingCount > 0 && (
                      <Chip color="secondary" size="sm" variant="flat">
                        {t("{n} 绑定", { n: item.bindingCount })}
                      </Chip>
                    )}
                  </>
                }
                meta={
                  <span className="font-mono">
                    {item.host}:{item.port}
                    {item.username ? ` · ${item.username}` : ""}
                    {item.exitIp ? ` · 出口 ${item.exitIp}` : ""}
                    {item.latencyMs ? ` · ${item.latencyMs}ms` : ""}
                    {item.region ? ` · ${item.region}` : ""}
                    {` · 到期 ${expiryText}`}
                    {item.probeReason && item.probeReason !== "ok"
                      ? ` · ${item.probeReason}`
                      : ""}
                  </span>
                }
                right={
                  <div className="flex items-center gap-1">
                    <Button
                      isLoading={probingId === item.id}
                      size="sm"
                      variant="flat"
                      onPress={() => void handleProbeOne(item)}
                    >
                      {t("测活")}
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
                status={rowStatusOf(item)}
                statusTitle={item.status}
                title={item.name}
                onPress={() => {
                  setEditing(item);
                  setFormOpen(true);
                }}
              />
            );
          })}
          {visibleCount < filtered.length && (
            <div className="flex justify-center p-3">
              <Button
                size="sm"
                variant="flat"
                onPress={() => setVisibleCount((n) => n + ROWS_PER_BATCH)}
              >
                {t("加载更多")} ({visibleCount} / {filtered.length})
              </Button>
            </div>
          )}
        </div>
      )}

      <ProxyFormModal
        editing={editing}
        isOpen={formOpen}
        onClose={() => setFormOpen(false)}
        onSaved={() => void load(true)}
      />
      <StaticProxyImportModal
        isOpen={importOpen}
        onClose={() => setImportOpen(false)}
        onImported={() => void load(true)}
      />
    </AnimatedPage>
  );
}
