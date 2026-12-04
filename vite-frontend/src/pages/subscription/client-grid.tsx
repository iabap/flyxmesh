import { useState } from "react";
import toast from "react-hot-toast";
import { Copy } from "lucide-react";

import { copyText } from "@/pages/inbound/share";
import { IS_DEMO } from "@/demo";
import { Button } from "@/shadcn-bridge/heroui/button";
import { PXLOCAL_CLIENT, SUB_CLIENTS } from "@/pages/subscription/clients";

/**
 * One tile per client: pressing it opens the app's own import (or copies
 * the link where the app has none), the button on its right copies the
 * link. With routing rules, clients that take a full configuration get it.
 */
export function SubClientGrid({
  link,
  name,
  rules,
  configClients = [],
}: {
  /** The subscription link for a ?format= value ("" for auto). */
  link: (format: string) => string;
  name: string;
  rules: boolean;
  /** Clients rendered from a template: they get a full configuration too. */
  configClients?: string[];
}) {
  return (
    <>
      <div className="flex flex-wrap gap-1.5 sm:grid sm:grid-cols-4">
        {SUB_CLIENTS.map((c) => {
          const url = link(c.format);
          const isConfig =
            c.configImportURL !== undefined &&
            (rules || configClients.includes(c.key));
          const importURL = isConfig
            ? (c.configImportURL ?? null)
            : c.importURL;
          const open = () => {
            if (importURL) {
              window.location.href = importURL(url, name);
            } else {
              copyText(
                url,
                isConfig
                  ? `${c.label}配置链接已复制，在 App 的配置里从 URL 下载`
                  : `${c.label}订阅已复制`,
              );
            }
          };

          return (
            <div
              key={c.key}
              className="relative flex h-9 items-center rounded-md border border-divider transition-colors hover:bg-default-50"
            >
              <button
                className="h-full min-w-0 flex-1 truncate px-3 text-left text-xs sm:pl-2.5 sm:pr-7"
                title={
                  importURL
                    ? `导入到 ${c.label}`
                    : isConfig
                      ? `复制 ${c.label} 配置链接`
                      : "复制通用订阅"
                }
                type="button"
                onClick={open}
              >
                {c.label}
              </button>
              <button
                aria-label={`复制 ${c.label} 订阅链接`}
                className="absolute right-1 top-1/2 hidden -translate-y-1/2 rounded p-1 text-default-300 hover:bg-default-100 hover:text-foreground sm:block"
                type="button"
                onClick={() => copyText(url, `${c.label} 订阅已复制`)}
              >
                <Copy className="h-3 w-3" />
              </button>
            </div>
          );
        })}
      </div>
      <PxLocalExport link={link(PXLOCAL_CLIENT.format)} name={name} />
    </>
  );
}

function PxLocalExport({ link, name }: { link: string; name: string }) {
  const [loading, setLoading] = useState(false);

  async function exportJSON(download: boolean) {
    setLoading(true);
    try {
      let data: { version: number; nodes: unknown[] };

      if (IS_DEMO) {
        data = { version: 1, nodes: [] };
      } else {
        const response = await fetch(link, {
          cache: "no-store",
          credentials: "omit",
        });

        if (!response.ok) {
          throw new Error(`无法读取订阅（HTTP ${response.status}）`);
        }
        data = await response.json();
      }
      if (data.version !== 1 || !Array.isArray(data.nodes)) {
        throw new Error("订阅返回了无效的 FLYXMESH 配置");
      }
      if (!data.nodes.length) {
        throw new Error("此订阅没有可导入的 HTTPS 代理节点");
      }
      const text = JSON.stringify(data, null, 2);

      if (download) {
        const url = URL.createObjectURL(
          new Blob([text], { type: "application/json" }),
        );
        const file = document.createElement("a");

        file.href = url;
        file.download = `${name.replace(/[^\p{L}\p{N}._-]+/gu, "-") || "flyx"}-pxlocal.json`;
        file.click();
        window.setTimeout(() => URL.revokeObjectURL(url), 1000);
      } else {
        await copyText(text, "FLYXMESH 配置已复制");
      }
    } catch (error) {
      toast.error(
        error instanceof Error ? error.message : "导出 FLYXMESH 配置失败",
      );
    } finally {
      setLoading(false);
    }
  }

  return (
    <details className="rounded-md border border-divider p-3 text-xs">
      <summary className="cursor-pointer font-medium">
        {PXLOCAL_CLIENT.label}
      </summary>
      <p className="my-2 text-default-500">
        解压后双击 FLYXMESH.exe。完整绿色包支持内置 HTTPS、Mihomo、sing-box 和
        Xray，可在窗口或托盘切换。在「节点与订阅」粘贴 FLYX
        链接可同步四个内核的配置， 并查看流量配额和到期时间。 离线 JSON 供内置
        HTTPS 内核使用。配置包含代理凭据，请妥善保管。
      </p>
      <div className="flex flex-wrap items-center gap-2">
        <Button
          size="sm"
          variant="flat"
          onPress={() => copyText(link, "FLYXMESH 订阅链接已复制")}
        >
          复制订阅链接
        </Button>
        <Button
          isDisabled={loading}
          size="sm"
          variant="flat"
          onPress={() => exportJSON(false)}
        >
          复制 JSON
        </Button>
        <Button
          isDisabled={loading}
          size="sm"
          variant="flat"
          onPress={() => exportJSON(true)}
        >
          下载 JSON
        </Button>
        <a
          className="text-primary underline underline-offset-2"
          href="https://github.com/iabap/flyxmesh/releases"
          rel="noreferrer"
          target="_blank"
        >
          发布页 · FLYXMESH-windows-amd64.zip
        </a>
      </div>
    </details>
  );
}
