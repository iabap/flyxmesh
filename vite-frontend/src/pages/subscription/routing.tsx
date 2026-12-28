import type {
  SubRouting,
  SubRoutingPreview,
  SubRuleGroup,
  RuleLibrary,
  SubscriptionDraft,
} from "@/api";

import { useRef, useState } from "react";
import { Search } from "lucide-react";

import { previewSubscriptionRouting } from "@/api";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Input, Textarea } from "@/shadcn-bridge/heroui/input";
import { Section, Segmented, ToggleRow } from "@/pages/subscription/controls";
import {
  RoutingLibraries,
  RoutingGFW,
  NativeOptions,
  DNSOptions,
  routingSelectStyle as selectStyle,
} from "@/pages/subscription/routing-options";
import { RoutingValidation } from "@/pages/subscription/routing-validation";

export const routingModes = {
  smart: "国内直连",
  gfw: "GFWList",
  list: "名单代理",
  proxy: "默认代理",
  direct: "默认直连",
};

export function defaultRouting(): SubRouting {
  return {
    mode: "smart",
    services: {
      ads: "reject",
      ai: "🇺🇸 美国",
      github: "proxy",
      youtube: "proxy",
      google: "proxy",
      telegram: "proxy",
      netflix: "proxy",
      apple: "direct",
      microsoft: "direct",
      games: "direct",
    },
    localDns: "ali",
    resolveCN: true,
    parallelDns: true,
    ipv6: "compat",
  };
}

const resolverNames: Record<string, string> = {
  system: "系统 DNS",
  intranet: "内网 DNS",
  parallel: "并行解析",
  ali: "阿里 DNS",
  tencent: "腾讯 DNS",
  cloudflare: "Cloudflare",
  google: "Google",
  quad9: "Quad9",
  reject: "拒绝解析",
};

const actions = { direct: "直连", proxy: "代理", reject: "拦截" };

type Action = keyof typeof actions;
const actionKeys: Action[] = ["direct", "proxy", "reject"];

type ClientTrace = {
  domain: string;
  engine: string;
  action: Action;
  estimated: boolean;
  mode: string;
};
function parseClientTrace(raw: string): ClientTrace | undefined {
  if (raw.length > 2048) return;
  try {
    const data = JSON.parse(raw);

    if (
      data?.type === "flyx-routing-v1" &&
      typeof data.domain === "string" &&
      data.domain.length <= 253 &&
      /^[a-zA-Z0-9.:-]+$/.test(data.domain) &&
      ["https", "mihomo", "singbox", "xray"].includes(data.engine) &&
      actionKeys.includes(data.action) &&
      typeof data.estimated === "boolean" &&
      typeof data.mode === "string"
    ) {
      return data as ClientTrace;
    }
  } catch {
    return;
  }
}

export function RoutingCheck({
  routing,
  profileId,
}: {
  routing: SubRouting;
  profileId?: number;
}) {
  const { t } = useI18n();
  const [destination, setDestination] = useState("");
  const request = useRef(0);
  const [check, setCheck] = useState<{
    routing: SubRouting;
    result?: SubRoutingPreview;
    trace?: ClientTrace;
    error?: string;
  }>();
  // A response applies only to the exact draft that was checked.
  const current = check?.routing === routing ? check : undefined;
  const result = current?.result;
  const busy = !!current && !result && !current.error;

  const run = async (input: string, trace?: ClientTrace) => {
    const host = input.trim();

    if (!host) return;
    const id = ++request.current;

    setDestination(host);
    setCheck({ routing });
    try {
      const res = await previewSubscriptionRouting(routing, host, profileId);

      if (id !== request.current) return;
      if (res.code === 0 && res.data?.target) {
        setCheck({ routing, result: res.data, trace });
      } else {
        setCheck({ routing, error: res.msg || t("预演失败") });
      }
    } catch {
      if (id === request.current) setCheck({ routing, error: t("预演失败") });
    }
  };

  const sources: Record<string, string> = {
    lan: "局域网保护",
    custom: "手动例外",
    library: "规则库",
    gfw: "GFWList",
    intranet: "内网域名",
    cn: "国内常用域名",
    noncn: "非中国域名",
    final: "兜底规则",
  };
  const target = result?.target;
  const trace = current?.trace;
  const match =
    trace?.action ===
    (target === "DIRECT" ? "direct" : target === "REJECT" ? "reject" : "proxy");

  return (
    <div className="space-y-2">
      <div className="flex items-center gap-2">
        <div className="min-w-0 flex-1">
          <Input
            aria-label={t("预演域名或 IP")}
            autoCapitalize="none"
            autoComplete="off"
            placeholder={t("输入域名或 IP 查看走向")}
            spellCheck={false}
            value={destination}
            onChange={(e) => {
              request.current++;
              setDestination(e.target.value);
              setCheck(undefined);
            }}
            onKeyDown={(e) => {
              if (e.key === "Enter" && !e.nativeEvent.isComposing) {
                e.preventDefault();
                void run(destination);
              }
            }}
            onPaste={(e) => {
              const raw = e.clipboardData.getData("text").trim();

              if (!raw.startsWith("{")) return;
              e.preventDefault();
              const trace = parseClientTrace(raw);

              if (!trace) {
                request.current++;
                setCheck({
                  routing,
                  error: t("请粘贴 FlyxMesh 客户端复制的分流摘要。"),
                });

                return;
              }
              void run(trace.domain, trace);
            }}
          />
        </div>
        <Button
          color="primary"
          disabled={!destination.trim()}
          isLoading={busy}
          startContent={<Search size={15} />}
          type="button"
          variant="flat"
          onPress={() => void run(destination)}
        >
          {t("预演")}
        </Button>
      </div>
      <div className="flex flex-wrap items-center gap-x-3 text-xs text-default-500">
        <span>{t("试一试")}</span>
        {[
          ["京东", "img14.360buyimg.com"],
          ["抖音", "v3.douyinvod.com"],
          ["ChatGPT", "chatgpt.com"],
        ].map(([name, host]) => (
          <button
            key={host}
            className="py-1 text-primary hover:underline"
            title={host}
            type="button"
            onClick={() => void run(host)}
          >
            {t(name)}
          </button>
        ))}
      </div>
      <p className="text-xs text-default-500">
        {t("也可粘贴 FlyxMesh 客户端的分流摘要。摘要中仅域名或 IP 会发送给面板预演。")}
      </p>
      <div aria-live="polite">
        {current?.error && (
          <p className="break-words text-xs text-danger">{current.error}</p>
        )}
        {result && target && (
          <div className="space-y-1 rounded-lg bg-default-100 px-3 py-2 text-xs">
            <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
              <strong className="text-sm">
                {target === "DIRECT"
                  ? t("直连")
                  : target === "REJECT"
                    ? t("拦截")
                    : t("代理")}
              </strong>
              {target !== "DIRECT" && target !== "REJECT" && (
                <span>{t(target)}</span>
              )}
              {result.preferred && <span>→ {t(result.preferred)}</span>}
              <span className="text-default-500">
                {t(sources[result.source] ?? "服务策略")}
                {result.library && " · " + result.library}
              </span>
              {result.value && (
                <code className="break-all">{result.value}</code>
              )}
              {result.dns && (
                <span className="text-default-600">
                  DNS · {t(resolverNames[result.dns] ?? result.dns)}
                </span>
              )}
            </div>
            {trace && (
              <p className="break-words text-default-600">
                {trace.engine} · {trace.mode} ·{" "}
                {t(trace.estimated ? "客户端估算" : "客户端诊断")} ·{" "}
                {t(actions[trace.action])} ·{" "}
                {t(
                  result.conditional
                    ? "预演未覆盖远程规则，暂无法对比"
                    : match
                      ? "与预演一致"
                      : "与预演不同，请检查运行模式、订阅更新时间和本地覆盖规则。",
                )}
              </p>
            )}
            {result.conditional && (
              <p className="text-default-600">
                {t(
                  "未命中内置条目，仅显示兜底。客户端的远程规则或 IP 库可能改变结果。",
                )}
              </p>
            )}
            {result.preferred &&
              !["节点选择", "自动选择"].includes(result.preferred) && (
                <p className="text-default-600">
                  {t("该地区没有可用节点时回到「节点选择」。")}
                </p>
              )}
          </div>
        )}
      </div>
    </div>
  );
}

export function RoutingEditor({
  routing,
  services,
  regions,
  libraries,
  onReload,
  subscription,
  onChange,
}: {
  routing: SubRouting;
  services: SubRuleGroup[];
  regions: string[];
  libraries: RuleLibrary[];
  onReload: () => Promise<void>;
  subscription?: SubscriptionDraft;
  onChange: (value: SubRouting) => void;
}) {
  const { t } = useI18n();
  const [list, setList] = useState<Action>("direct");
  const patch = (changes: Partial<SubRouting>) =>
    onChange({ ...routing, ...changes });
  const modeHints = {
    smart: "京东、抖音等国内服务直连，其他流量走代理。",
    gfw: "命中 GFW 名单的域名走代理，未命中时直连。所选服务策略优先。",
    list: "仅代理指定的服务和手动代理名单，其他流量直连。",
    proxy: "局域网、手动例外与规则库优先，其他流量走代理。服务策略已暂停。",
    direct: "手动例外与规则库优先，其他流量直连。服务策略已暂停。",
  };
  const count = (key: Action) =>
    (routing[key] ?? "").split("\n").filter((line) => line.split("#")[0].trim())
      .length;
  const countSummary = actionKeys
    .map((key) => t(actions[key]) + " " + count(key))
    .join(" · ");
  const local = routing.localDns ?? "system";
  const remote = routing.remoteDns ?? "cloudflare";

  return (
    <>
      <div className="space-y-3">
        <label className="flex items-center justify-between gap-2 text-sm font-medium">
          {t("分流模式")}
          <select
            className={selectStyle + " w-[64%] max-w-60 font-normal"}
            value={routing.mode}
            onChange={(e) =>
              patch({
                mode: e.target.value as SubRouting["mode"],
                gfwLibraryId:
                  e.target.value === "gfw"
                    ? libraries.find(
                        (l) =>
                          l.name === "GFWList" &&
                          !routing.libraries?.some((ref) => ref.id === l.id),
                      )?.id
                    : undefined,
              })
            }
          >
            <option value="smart">{t("国内直连")} · Non-CN</option>
            <option value="gfw">GFWList</option>
            <option value="list">{t("名单代理")}</option>
            <option value="proxy">{t("默认代理")}</option>
            <option value="direct">{t("默认直连")}</option>
          </select>
        </label>
        <p className="text-xs leading-relaxed text-default-600">
          {t(modeHints[routing.mode])}
          {t("局域网始终直连，其次匹配手动例外。")}
        </p>
        {routing.mode === "gfw" && (
          <RoutingGFW
            libraries={libraries}
            patch={patch}
            routing={routing}
            onReload={onReload}
          />
        )}
        <RoutingCheck routing={routing} />
      </div>
      <Section
        collapsible
        defaultOpen={false}
        hint={t(
          "每行一个域名、IP 或 CIDR，共 500 条。域名包含子域，前缀 domain: 只匹配完整域名。用 # 写注释。",
        )}
        summary={countSummary}
        title={t("手动例外")}
      >
        <Segmented<Action>
          options={actionKeys.map((key) => [
            key,
            t(actions[key]) + " " + count(key),
          ])}
          value={list}
          onChange={setList}
        />
        <Textarea
          key={list}
          aria-label={t(actions[list])}
          autoCapitalize="none"
          classNames={{ input: "font-mono text-sm" }}
          minRows={4}
          placeholder={"example.com\ndomain:api.example.org\n203.0.113.0/24"}
          spellCheck={false}
          value={routing[list] ?? ""}
          onChange={(e) => patch({ [list]: e.target.value })}
        />
        <p className="text-xs text-default-500">
          {t(
            "完整域名、更具体的子域或更小的网段优先。同一条规则不能放进两个名单。",
          )}
        </p>
      </Section>
      <RoutingLibraries
        libraries={libraries}
        patch={patch}
        routing={routing}
        onReload={onReload}
      />
      {(routing.mode === "smart" ||
        routing.mode === "list" ||
        routing.mode === "gfw") && (
        <Section
          collapsible
          defaultOpen={false}
          hint={t(
            "服务组可在客户端单独指定一条线路，也可跟随「节点选择」或按地区自动测速。地区无可用节点时回到「节点选择」。直连和拦截固定生效。",
          )}
          summary={t("已选 {count} 个", {
            count: Object.keys(routing.services ?? {}).length,
          })}
          title={t("服务策略")}
        >
          <div className="grid gap-x-6 gap-y-2 sm:grid-cols-2">
            {services.map((s) => (
              <label
                key={s.key}
                className="flex items-center justify-between gap-2 text-sm"
              >
                {t(s.name)}
                <select
                  className={selectStyle + " w-3/5"}
                  value={routing.services?.[s.key] ?? ""}
                  onChange={(e) => {
                    const next = { ...routing.services };

                    if (e.target.value) next[s.key] = e.target.value;
                    else delete next[s.key];
                    patch({ services: next });
                  }}
                >
                  <option value="">{t("跟随模式")}</option>
                  <option value="proxy">{t("节点选择")}</option>
                  <option value="auto">{t("自动选择")}</option>
                  <option value="direct">{t("直连")}</option>
                  <option value="reject">{t("拦截")}</option>
                  <optgroup label={t("按地区分组")}>
                    {regions
                      .filter((r) => r !== "其他")
                      .map((r) => (
                        <option key={r} value={r}>
                          {r}
                        </option>
                      ))}
                  </optgroup>
                </select>
              </label>
            ))}
          </div>
        </Section>
      )}
      <Section
        collapsible
        defaultOpen={false}
        summary={t(resolverNames[local]) + " / " + resolverNames[remote]}
        title={t("DNS 与兼容性")}
      >
        {(routing.mode === "smart" ||
          routing.mode === "list" ||
          routing.mode === "gfw") && (
          <ToggleRow
            hint={t(
              "关闭客户端远程规则下载，保留内置域名、例外和面板缓存的规则库。未收录的国内网站可能走代理。",
            )}
            id="sub-routing-inline-only"
            label={t("仅用随订阅下发的规则")}
            value={!!routing.inlineOnly}
            onChange={(inlineOnly) => patch({ inlineOnly })}
          />
        )}
        <p className="text-xs text-default-500">
          {t(
            "以下设置适用于 Mihomo 和 sing-box 原生配置。客户端可能覆盖 DNS 设置。代理 DNS 通过「节点选择」访问。",
          )}
        </p>
        <div className="grid grid-cols-2 gap-3">
          <label className="grid gap-1 text-sm">
            {t("直连 DNS")}
            <select
              className={selectStyle}
              value={local}
              onChange={(e) =>
                patch({ localDns: e.target.value as SubRouting["localDns"] })
              }
            >
              {["system", "ali", "tencent"].map((key) => (
                <option key={key} value={key}>
                  {t(resolverNames[key])}
                </option>
              ))}
            </select>
          </label>
          <label className="grid gap-1 text-sm">
            {t("代理 DNS")}
            <select
              className={selectStyle}
              value={remote}
              onChange={(e) =>
                patch({ remoteDns: e.target.value as SubRouting["remoteDns"] })
              }
            >
              {["cloudflare", "google", "quad9"].map((key) => (
                <option key={key} value={key}>
                  {resolverNames[key]}
                </option>
              ))}
            </select>
          </label>
        </div>
        <DNSOptions patch={patch} routing={routing} />
      </Section>
      <NativeOptions patch={patch} routing={routing} />
      <RoutingValidation routing={routing} subscription={subscription} />
    </>
  );
}
