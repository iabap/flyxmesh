import type { RoutingCheckData, SubRouting, SubscriptionDraft } from "@/api";

import { useState } from "react";
import { FileCheck2 } from "lucide-react";

import { checkRoutingConfig } from "@/api";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";

export function RoutingValidation({
  routing,
  subscription,
}: {
  routing: SubRouting;
  subscription?: SubscriptionDraft;
}) {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);
  const [check, setCheck] = useState<{
    key: string;
    data?: RoutingCheckData;
    error?: string;
  }>();
  const key = JSON.stringify([routing, subscription]);
  const current = check?.key === key ? check : undefined;
  const sample = !subscription?.groupIds.length;
  const run = async () => {
    setBusy(true);
    setCheck(undefined);
    try {
      const res = await checkRoutingConfig(
        sample ? { routing } : { subscription },
      );

      if (res.code === 0 && res.data?.results)
        setCheck({ key, data: res.data });
      else setCheck({ key, error: res.msg || t("校验失败") });
    } catch {
      setCheck({ key, error: t("校验失败") });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-2 border-t border-divider pt-4">
      <div className="flex flex-wrap items-center gap-3">
        <Button
          isLoading={busy}
          size="sm"
          startContent={<FileCheck2 size={15} />}
          variant="flat"
          onPress={() => void run()}
        >
          {t("校验配置")}
        </Button>
        <span className="min-w-40 flex-1 text-xs leading-relaxed text-default-500">
          {t(
            sample
              ? "使用示例节点检查生成的配置，不测试连通性。"
              : "按所选节点组检查生成的配置，不测试连通性。",
          )}
        </span>
      </div>
      <div aria-live="polite" className="space-y-1 text-xs">
        {current?.error && <p className="text-danger">{current.error}</p>}
        {current?.data?.results.map((r) => (
          <div key={r.format} className="flex items-baseline gap-2 py-1">
            <strong className="w-20 shrink-0">
              {r.format === "singbox"
                ? routing.singboxVersion === "1.12"
                  ? "sing-box 1.12"
                  : "sing-box 1.14+"
                : "Mihomo"}
            </strong>
            <span
              className={
                "min-w-0 flex-1 " +
                (r.status === "failed"
                  ? "text-danger"
                  : r.status === "passed"
                    ? "text-success"
                    : "text-default-600")
              }
            >
              {t(r.message)}
            </span>
            {!!r.bytes && (
              <span className="tabular-nums text-default-500">
                {(r.bytes / 1024).toFixed(1)} KiB
              </span>
            )}
          </div>
        ))}
      </div>
    </div>
  );
}
