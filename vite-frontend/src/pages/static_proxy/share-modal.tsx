import type {
  StaticProxyBindingItem,
  StaticProxyBindingShareEntry,
  StaticProxyItem,
} from "@/api/static_proxy";

import { useEffect, useState } from "react";
import toast from "react-hot-toast";
import { Copy, KeyRound, QrCode, RefreshCw } from "lucide-react";

import {
  getStaticProxyBindingShare,
  manageStaticProxyBindingExportToken,
  rebindStaticProxyBinding,
  setStaticProxyBindingGroups,
} from "@/api/static_proxy";
import { useI18n } from "@/i18n";
import { QrImage, copyText, panelOrigin } from "@/pages/inbound/share";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Checkbox } from "@/shadcn-bridge/heroui/checkbox";
import { Chip } from "@/shadcn-bridge/heroui/chip";
import {
  Modal,
  ModalBody,
  ModalContent,
  ModalFooter,
  ModalHeader,
} from "@/shadcn-bridge/heroui/modal";
import { Select, SelectItem } from "@/shadcn-bridge/heroui/select";

export function BindingShareModal({
  binding,
  onClose,
  onUpdated,
}: {
  binding: StaticProxyBindingItem | null;
  onClose: () => void;
  onUpdated: () => void;
}) {
  const { t } = useI18n();
  const [entries, setEntries] = useState<StaticProxyBindingShareEntry[]>([]);
  const [loading, setLoading] = useState(false);
  const [qrText, setQrText] = useState("");
  const [subPath, setSubPath] = useState("");
  const [format, setFormat] = useState("clash");
  const [tokenBusy, setTokenBusy] = useState(false);

  const bindingId = binding?.id;

  useEffect(() => {
    if (!bindingId) return;
    let current = true;

    setEntries([]);
    setLoading(true);
    void getStaticProxyBindingShare(bindingId)
      .then((res) => {
        if (!current) return;
        if (res.code === 0) setEntries(res.data?.entries ?? []);
        else toast.error(res.msg || t("获取分享链接失败"));
      })
      .catch(() => {
        if (current) toast.error(t("获取分享链接失败"));
      })
      .finally(() => {
        if (current) setLoading(false);
      });

    return () => {
      current = false;
    };
  }, [bindingId, t]);

  const handleIssueToken = async (revoke = false) => {
    if (!binding) return;
    setTokenBusy(true);
    try {
      const res = await manageStaticProxyBindingExportToken(binding.id, revoke);

      if (res.code !== 0) {
        toast.error(res.msg || t("操作失败"));

        return;
      }
      if (revoke) {
        setSubPath("");
        toast.success(t("已撤销独立订阅链接"));
      } else if (res.data.path) {
        setSubPath(res.data.path);
        toast.success(t("已生成新的独立订阅链接"));
      }
      onUpdated();
    } catch {
      toast.error(t("操作失败"));
    } finally {
      setTokenBusy(false);
    }
  };

  const fullSubURL = subPath
    ? `${panelOrigin()}${subPath}?format=${format}`
    : "";

  return (
    <Modal
      backdrop="blur"
      isOpen={Boolean(binding)}
      scrollBehavior="inside"
      size="lg"
      onOpenChange={(open) => !open && onClose()}
    >
      <ModalContent>
        <ModalHeader>
          {t("单节点导出与独立订阅")} · {binding?.name}
        </ModalHeader>
        <ModalBody className="space-y-4">
          <div className="space-y-2">
            <div className="text-xs font-medium text-default-500">
              {t("单跳节点分享（已隐藏上游静态 IP 与账密）")}
            </div>
            {loading ? (
              <div className="py-4 text-center text-xs text-default-400">
                {t("正在生成...")}
              </div>
            ) : entries.length === 0 ? (
              <div className="rounded-lg border border-divider p-3 text-xs text-default-400">
                {t("暂无可导出入口")}
              </div>
            ) : (
              entries.map((entry, idx) => {
                const text = entry.uri || entry.surge;

                return (
                  <div
                    key={`${entry.host}:${entry.port}:${idx}`}
                    className="space-y-2 rounded-lg border border-divider p-3"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <div className="min-w-0">
                        <div className="flex items-center gap-2">
                          <Chip
                            color={
                              entry.kind === "relay" ? "secondary" : "primary"
                            }
                            size="sm"
                            variant="flat"
                          >
                            {entry.kind === "relay" ? t("中转") : t("直连")}
                          </Chip>
                          <span className="truncate text-sm font-medium">
                            {entry.name}
                          </span>
                        </div>
                        <div className="mt-0.5 font-mono text-xs text-default-400">
                          {entry.host}:{entry.port}
                        </div>
                      </div>
                      <div className="flex shrink-0 gap-1.5">
                        {text && (
                          <Button
                            size="sm"
                            startContent={<Copy className="h-3.5 w-3.5" />}
                            variant="flat"
                            onPress={() => void copyText(text)}
                          >
                            {t("复制链接")}
                          </Button>
                        )}
                        {entry.surge && entry.uri && (
                          <Button
                            size="sm"
                            variant="flat"
                            onPress={() => void copyText(entry.surge)}
                          >
                            Surge
                          </Button>
                        )}
                        {text && (
                          <Button
                            isIconOnly
                            aria-label={t("二维码")}
                            size="sm"
                            variant="flat"
                            onPress={() =>
                              setQrText((cur) => (cur === text ? "" : text))
                            }
                          >
                            <QrCode className="h-4 w-4" />
                          </Button>
                        )}
                      </div>
                    </div>
                  </div>
                );
              })
            )}
          </div>

          {qrText && (
            <div className="flex justify-center rounded-lg border border-divider p-3">
              <QrImage size={200} text={qrText} />
            </div>
          )}

          <div className="space-y-2 rounded-lg border border-divider p-3">
            <div className="flex items-center justify-between gap-2">
              <div className="text-xs font-medium">
                {t("独立订阅链接（仅含当前组合）")}
              </div>
              {binding?.hasExportToken && !subPath && (
                <Chip color="success" size="sm" variant="flat">
                  {t("已签发（仅展示哈希摘要，重置后可重新查看）")}
                </Chip>
              )}
            </div>

            <div className="flex flex-wrap items-center gap-2">
              <Select
                aria-label={t("订阅格式")}
                className="w-36"
                selectedKeys={[format]}
                size="sm"
                variant="bordered"
                onSelectionChange={(keys) => {
                  const v = Array.from(keys)[0];

                  if (v) setFormat(String(v));
                }}
              >
                <SelectItem key="clash">Clash / Mihomo</SelectItem>
                <SelectItem key="singbox">sing-box</SelectItem>
                <SelectItem key="surge">Surge</SelectItem>
                <SelectItem key="base64">Base64</SelectItem>
              </Select>
              <Button
                color="primary"
                isLoading={tokenBusy}
                size="sm"
                startContent={<KeyRound className="h-3.5 w-3.5" />}
                onPress={() => void handleIssueToken(false)}
              >
                {binding?.hasExportToken ? t("轮换链接") : t("生成订阅链接")}
              </Button>
              {binding?.hasExportToken && (
                <Button
                  color="danger"
                  isLoading={tokenBusy}
                  size="sm"
                  variant="flat"
                  onPress={() => void handleIssueToken(true)}
                >
                  {t("撤销")}
                </Button>
              )}
            </div>

            {fullSubURL && (
              <div className="flex items-center gap-2 rounded bg-default-100 p-2 font-mono text-xs dark:bg-default-100/20">
                <span className="min-w-0 flex-1 break-all">{fullSubURL}</span>
                <Button
                  isIconOnly
                  aria-label={t("复制")}
                  size="sm"
                  variant="light"
                  onPress={() => void copyText(fullSubURL)}
                >
                  <Copy className="h-3.5 w-3.5" />
                </Button>
              </div>
            )}
          </div>
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("关闭")}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}

export function RebindModal({
  binding,
  proxies,
  onClose,
  onRebound,
}: {
  binding: StaticProxyBindingItem | null;
  proxies: StaticProxyItem[];
  onClose: () => void;
  onRebound: () => void;
}) {
  const { t } = useI18n();
  const [proxyId, setProxyId] = useState("");
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (binding) setProxyId(String(binding.staticProxyId));
  }, [binding]);

  const handleSave = async () => {
    if (!binding || !proxyId) return;
    setSaving(true);
    try {
      const res = await rebindStaticProxyBinding(binding.id, Number(proxyId));

      if (res.code !== 0) {
        toast.error(res.msg || t("热换绑失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") {
        toast(res.msg);
      } else {
        toast.success(t("已无感热换绑，客户端无需更新订阅"));
      }
      onRebound();
      onClose();
    } catch {
      toast.error(t("热换绑失败"));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Modal
      backdrop="blur"
      isOpen={Boolean(binding)}
      size="md"
      onOpenChange={(open) => !open && onClose()}
    >
      <ModalContent>
        <ModalHeader>{t("无感热换绑静态 IP")}</ModalHeader>
        <ModalBody className="space-y-3">
          <div className="text-xs text-default-500">
            {t(
              "仅更换服务端出站绑定的静态 IP，保留原入站、端口、节点名与订阅凭据，客户端无需重新导入订阅。",
            )}
          </div>
          <Select
            label={t("目标静态 IP")}
            selectedKeys={proxyId ? [proxyId] : []}
            variant="bordered"
            onSelectionChange={(keys) => {
              const v = Array.from(keys)[0];

              if (v) setProxyId(String(v));
            }}
          >
            {proxies.map((p) => (
              <SelectItem key={String(p.id)}>
                {`${p.name} (${p.protocol.toUpperCase()} ${p.exitIp || `${p.host}:${p.port}`})`}
              </SelectItem>
            ))}
          </Select>
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("取消")}
          </Button>
          <Button
            color="primary"
            isLoading={saving}
            startContent={<RefreshCw className="h-3.5 w-3.5" />}
            onPress={handleSave}
          >
            {t("确认换绑并下发")}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}

export function BindingGroupsModal({
  binding,
  nodeGroups,
  onClose,
  onSaved,
}: {
  binding: StaticProxyBindingItem | null;
  nodeGroups: Array<{ id: number; name: string }>;
  onClose: () => void;
  onSaved: () => void;
}) {
  const { t } = useI18n();
  const [selected, setSelected] = useState<number[]>([]);
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (binding) setSelected(binding.groupIds ?? []);
  }, [binding]);

  const handleSave = async () => {
    if (!binding) return;
    setSaving(true);
    try {
      const res = await setStaticProxyBindingGroups(binding.id, selected);

      if (res.code !== 0) {
        toast.error(res.msg || t("保存分组失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") toast(res.msg);
      else toast.success(t("订阅分组已更新"));
      onSaved();
      onClose();
    } catch {
      toast.error(t("保存分组失败"));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Modal
      backdrop="blur"
      isOpen={Boolean(binding)}
      size="md"
      onOpenChange={(open) => !open && onClose()}
    >
      <ModalContent>
        <ModalHeader>{t("分配到订阅节点组")}</ModalHeader>
        <ModalBody className="space-y-3">
          <div className="text-xs text-default-500">
            {t(
              "仅对未开启流量上限和在线 IP 限制的分享订阅分发静态 IP 组合节点；若订阅启用上述限制将自动撤回该组合账号。",
            )}
          </div>
          {nodeGroups.length === 0 ? (
            <div className="rounded-lg border border-divider p-3 text-xs text-default-400">
              {t("暂无节点组，请先在「订阅 → 节点组」中创建。")}
            </div>
          ) : (
            <div className="space-y-2">
              {nodeGroups.map((g) => (
                <Checkbox
                  key={g.id}
                  className="flex w-full"
                  isSelected={selected.includes(g.id)}
                  size="sm"
                  onValueChange={(c) =>
                    setSelected((prev) =>
                      c ? [...prev, g.id] : prev.filter((x) => x !== g.id),
                    )
                  }
                >
                  {g.name}
                </Checkbox>
              ))}
            </div>
          )}
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("取消")}
          </Button>
          <Button color="primary" isLoading={saving} onPress={handleSave}>
            {t("保存")}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}
