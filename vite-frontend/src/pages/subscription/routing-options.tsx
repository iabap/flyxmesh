import type { RuleLibrary, RuleLibraryDraft, SubRouting } from "@/api";

import { useEffect, useState } from "react";
import { ArrowUp, Plus, X } from "lucide-react";

import { saveRuleLibrary } from "@/api";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Input, Textarea } from "@/shadcn-bridge/heroui/input";
import { Section, ToggleRow } from "@/pages/subscription/controls";

export const routingSelectStyle =
  "min-w-0 rounded-lg border border-divider bg-background px-2 h-9 text-sm";

const metaBase =
  "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/";

export const publicRulePresets: RuleLibraryDraft[] = [
  {
    name: "GFWList",
    url: metaBase + "geosite/gfw.yaml",
    format: "clash",
    intervalHours: 24,
  },
  {
    name: "国内 IP",
    url: metaBase + "geoip/cn.yaml",
    format: "clash",
    intervalHours: 24,
  },
  {
    name: "Apple 国内",
    url: metaBase + "geosite/apple-cn.yaml",
    format: "clash",
    intervalHours: 24,
  },
  {
    name: "AI 服务",
    url: metaBase + "geosite/category-ai-!cn.yaml",
    format: "clash",
    intervalHours: 24,
  },
];

type OptionsProps = {
  routing: SubRouting;
  patch: (changes: Partial<SubRouting>) => void;
};
type LibraryProps = OptionsProps & {
  libraries: RuleLibrary[];
  onReload: () => Promise<void>;
};

export function RoutingGFW({
  routing,
  patch,
  libraries,
  onReload,
}: LibraryProps) {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [downloadedId, setDownloadedId] = useState<number>();
  const preset = publicRulePresets[0];

  // A download can finish after other edits or a switch away from GFW mode.
  // Apply it to the current draft only if the picker is still empty.
  useEffect(() => {
    if (!downloadedId) return;
    setDownloadedId(undefined);
    if (
      !routing.gfwLibraryId &&
      !routing.libraries?.some((ref) => ref.id === downloadedId) &&
      libraries.some((row) => row.id === downloadedId)
    )
      patch({ gfwLibraryId: downloadedId });
  }, [downloadedId, libraries, patch, routing]);

  const install = async () => {
    setBusy(true);
    setError("");
    try {
      const res = await saveRuleLibrary(preset);

      if (res.code !== 0 || !res.data?.id) {
        setError(res.msg || t("下载失败"));

        return;
      }
      await onReload();
      setDownloadedId(res.data.id);
    } catch {
      setError(t("下载失败"));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-2">
      <label className="flex flex-wrap items-center justify-between gap-2 text-sm">
        {t("GFW 规则库")}
        <select
          className={routingSelectStyle + " w-1/2 max-w-60"}
          value={routing.gfwLibraryId ?? ""}
          onChange={(e) =>
            patch({ gfwLibraryId: Number(e.target.value) || undefined })
          }
        >
          <option value="">{t("请选择已下载的名单")}</option>
          {libraries.map((row) => (
            <option
              key={row.id}
              disabled={routing.libraries?.some((ref) => ref.id === row.id)}
              value={row.id}
            >
              {row.name} · {row.count}
            </option>
          ))}
        </select>
      </label>
      {!routing.gfwLibraryId && (
        <div className="flex flex-wrap items-center gap-2">
          {!libraries.some((l) => l.name === preset.name) && (
            <Button
              isLoading={busy}
              size="sm"
              variant="flat"
              onPress={() => void install()}
            >
              {t("下载 GFWList")}
            </Button>
          )}
          <span className="text-xs text-default-500">
            {t("来源为 MetaCubeX，面板每天刷新。也可选择自己的代理名单。")}
          </span>
        </div>
      )}
      {error && (
        <p className="text-xs text-danger" role="alert">
          {error}
        </p>
      )}
    </div>
  );
}

export function RoutingLibraries({ routing, patch, libraries }: LibraryProps) {
  const { t } = useI18n();
  const refs = routing.libraries ?? [];
  const available = libraries.filter(
    (l) =>
      !refs.some((ref) => ref.id === l.id) &&
      (routing.mode !== "gfw" || l.id !== routing.gfwLibraryId),
  );
  const remaining = 4 - refs.length - (routing.mode === "gfw" ? 1 : 0);

  return (
    <Section
      collapsible
      defaultOpen={false}
      hint={t(
        "按顺序匹配，排在手动例外之后、服务策略之前。每个方案最多引用 4 个库，含 GFW 名单。",
      )}
      summary={t("已选 {count} 个", { count: refs.length })}
      title={t("引用规则库")}
    >
      {refs.map((ref, i) => {
        const lib = libraries.find((l) => l.id === ref.id);

        return (
          <div key={ref.id} className="flex items-center gap-1.5">
            <div className="min-w-0 flex-1 text-sm">
              <div className="truncate">{lib?.name ?? t("规则库缺失")}</div>
              {lib && (
                <div className="text-xs text-default-500">
                  {t("{count} 条规则", { count: lib.count })}
                  {lib.lastError && " · " + t("使用上次成功版本")}
                </div>
              )}
            </div>
            <select
              aria-label={t("规则库出口")}
              className={routingSelectStyle}
              value={ref.target}
              onChange={(e) =>
                patch({
                  libraries: refs.map((x, j) =>
                    i === j
                      ? { ...x, target: e.target.value as typeof ref.target }
                      : x,
                  ),
                })
              }
            >
              <option value="direct">{t("直连")}</option>
              <option value="proxy">{t("代理")}</option>
              <option value="reject">{t("拦截")}</option>
            </select>
            <Button
              isIconOnly
              aria-label={t("上移")}
              isDisabled={!i}
              size="sm"
              variant="light"
              onPress={() => {
                const next = refs.slice();

                [next[i - 1], next[i]] = [next[i], next[i - 1]];
                patch({ libraries: next });
              }}
            >
              <ArrowUp size={15} />
            </Button>
            <Button
              isIconOnly
              aria-label={t("移除")}
              size="sm"
              variant="light"
              onPress={() =>
                patch({ libraries: refs.filter((_, j) => i !== j) })
              }
            >
              <X size={15} />
            </Button>
          </div>
        );
      })}
      {remaining > 0 && available.length > 0 && (
        <label className="flex items-center gap-2 text-sm">
          <Plus size={15} />
          <select
            aria-label={t("添加规则库")}
            className={routingSelectStyle + " flex-1"}
            value=""
            onChange={(e) => {
              if (e.target.value)
                patch({
                  libraries: [
                    ...refs,
                    { id: Number(e.target.value), target: "direct" },
                  ],
                });
            }}
          >
            <option value="">{t("添加规则库")}</option>
            {available.map((l) => (
              <option key={l.id} value={l.id}>
                {l.name} · {l.count}
              </option>
            ))}
          </select>
        </label>
      )}
      {!available.length && remaining > 0 && (
        <p className="text-xs text-default-500">
          {t("在「订阅 → 分流 → 规则库」添加域名或网段名单后即可引用。")}
        </p>
      )}
    </Section>
  );
}

export function DNSOptions({ routing, patch }: OptionsProps) {
  const { t } = useI18n();
  const ipv6 = routing.ipv6 ?? (routing.proxyIPv4Only ? "compat" : "dual");

  return (
    <>
      <div className="grid grid-cols-2 gap-3">
        {(["localTransport", "remoteTransport"] as const).map((key, i) => {
          const system =
            !i && (!routing.localDns || routing.localDns === "system");

          return (
            <label key={key} className="grid gap-1 text-sm">
              {t(i ? "代理 DNS 协议" : "直连 DNS 协议")}
              <select
                className={routingSelectStyle}
                disabled={system}
                value={system ? "system" : (routing[key] ?? "doh")}
                onChange={(e) => patch({ [key]: e.target.value })}
              >
                {system ? (
                  <option value="system">{t("跟随系统")}</option>
                ) : (
                  <>
                    <option value="doh">DoH</option>
                    <option value="dot">DoT</option>
                  </>
                )}
              </select>
            </label>
          );
        })}
      </div>
      <label className="grid gap-1 text-sm">
        {t("IPv6 策略")}
        <select
          className={routingSelectStyle}
          value={ipv6}
          onChange={(e) =>
            patch({
              ipv6: e.target.value as SubRouting["ipv6"],
              proxyIPv4Only: undefined,
            })
          }
        >
          <option value="compat">{t("智能兼容 · 直连双栈，代理 IPv4")}</option>
          <option value="ipv4">{t("仅 IPv4")}</option>
          <option value="dual">{t("IPv4 / IPv6 双栈")}</option>
        </select>
      </label>
      <p className="text-xs text-default-500">
        {t(
          "兼容模式在代理 DNS 过滤 IPv6 相关记录。使用系统解析或直接连接 IP 时，应用仍可能发起 IPv6 连接。",
        )}
      </p>
      {routing.mode === "smart" && !routing.inlineOnly && (
        <>
          <p className="text-xs text-default-500">
            {t(
              "国内直连模式在支持的客户端上使用 FakeIP。国内域名由直连 DNS 解析，境外域名由代理 DNS 解析。",
            )}
          </p>
          <ToggleRow
            disabled={!!routing.parallelDns}
            hint={t(
              "未匹配的域名先解析，再按中国 IP 库判断是否直连。可能增加首次连接耗时。",
            )}
            id="sub-routing-resolve-cn"
            label={t("按解析结果补充国内直连")}
            value={!!routing.resolveCN || !!routing.parallelDns}
            onChange={(resolveCN) => patch({ resolveCN })}
          />
          <ToggleRow
            hint={t(
              "未知域名会同时发送给直连和代理 DNS。sing-box 1.14+ 最多等 500 毫秒，未获得国内 IP 时改用代理 DNS 的结果。Mihomo 用本机 GeoIP 筛选，旧版 sing-box 沿用单路解析。",
            )}
            id="sub-routing-parallel"
            label={t("并行解析未知域名")}
            value={!!routing.parallelDns}
            onChange={(parallelDns) => patch({ parallelDns })}
          />
        </>
      )}
    </>
  );
}

export function NativeOptions({ routing, patch }: OptionsProps) {
  const { t } = useI18n();
  const platforms = {
    auto: "通用",
    linux: "Linux",
    windows: "Windows",
    macos: "macOS",
    android: "Android",
    ios: "iOS",
  };
  const tunnels = { inherit: "沿用原生默认", on: "开启", off: "关闭" };

  return (
    <Section
      collapsible
      defaultOpen={false}
      hint={t(
        "适用于 Mihomo 和 sing-box 原生配置。托管内核的客户端可自行接管 TUN、监听端口和控制器。",
      )}
      summary={
        t(platforms[routing.platform ?? "auto"]) +
        " · TUN " +
        t(tunnels[routing.tun ?? "inherit"])
      }
      title={t("平台与高级设置")}
    >
      <div className="grid grid-cols-2 gap-3">
        <label className="grid gap-1 text-sm">
          {t("运行平台")}
          <select
            className={routingSelectStyle}
            value={routing.platform ?? "auto"}
            onChange={(e) =>
              patch({ platform: e.target.value as SubRouting["platform"] })
            }
          >
            {Object.entries(platforms).map(([k, v]) => (
              <option key={k} value={k}>
                {t(v)}
              </option>
            ))}
          </select>
        </label>
        <label className="grid gap-1 text-sm">
          TUN
          <select
            className={routingSelectStyle}
            value={routing.tun ?? "inherit"}
            onChange={(e) =>
              patch({ tun: e.target.value as SubRouting["tun"] })
            }
          >
            {Object.entries(tunnels).map(([k, v]) => (
              <option key={k} value={k}>
                {t(v)}
              </option>
            ))}
          </select>
        </label>
      </div>
      <p className="text-xs text-default-500">
        {t(
          "默认保留 sing-box 的 TUN 入站，Mihomo 交给客户端。显式开启时按平台调整路由或 MTU。",
        )}
      </p>
      <label className="grid gap-1 text-sm">
        {t("sing-box 目标版本")}
        <select
          className={routingSelectStyle}
          value={routing.singboxVersion ?? "auto"}
          onChange={(e) =>
            patch({
              singboxVersion: e.target.value as SubRouting["singboxVersion"],
            })
          }
        >
          <option value="auto">{t("自动识别 · 未知版本兼容 1.12")}</option>
          <option value="1.12">1.12+</option>
          <option value="1.14">1.14+</option>
        </select>
      </label>
      <p className="text-xs text-default-500">
        {t(
          "仅当所有设备都支持时固定为 1.14+。选择 1.12 时不下发并行解析、Tailscale 和 Snell 节点。",
        )}
      </p>
      <Input
        label={t("内网 DNS 地址")}
        placeholder="192.168.1.1"
        value={routing.intranetDns ?? ""}
        onChange={(e) => patch({ intranetDns: e.target.value.trim() })}
      />
      {(routing.intranetDns || routing.intranetDomains) && (
        <Textarea
          label={t("额外内网域名")}
          minRows={2}
          placeholder="office.example corp.example"
          value={routing.intranetDomains ?? ""}
          onChange={(e) => patch({ intranetDomains: e.target.value })}
        />
      )}
      <p className="text-xs text-default-500">
        {t(
          "填写私网 IP 后，局域网域名和此处的域名后缀优先直连并使用该 DNS。多个后缀用空格或换行分隔。",
        )}
      </p>
      <ToggleRow
        hint={t(
          "仅监听 127.0.0.1。每条订阅的控制密码随配置下发，重置订阅链接时更新。",
        )}
        id="sub-routing-controller"
        label="Clash API"
        value={routing.clashApiPort !== undefined}
        onChange={(on) => patch({ clashApiPort: on ? 9090 : undefined })}
      />
      {routing.clashApiPort !== undefined && (
        <Input
          label={t("本地控制端口")}
          max={65535}
          min={1024}
          type="number"
          value={String(routing.clashApiPort || "")}
          onChange={(e) => patch({ clashApiPort: Number(e.target.value) })}
        />
      )}
      <ToggleRow
        disabled={routing.singboxVersion === "1.12"}
        hint={t(
          "需要带 Tailscale 支持的 sing-box 1.14+。首次在设备上登录，面板不保存密钥。",
        )}
        id="sub-routing-tailscale"
        label="Tailscale / MagicDNS"
        value={routing.singboxVersion !== "1.12" && !!routing.tailscale}
        onChange={(tailscale) => patch({ tailscale })}
      />
    </Section>
  );
}
