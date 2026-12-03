import type {
  StaticProxyBindingItem,
  StaticProxyItem,
  StaticProxySourceType,
  StaticProxySourcesData,
} from "@/api/static_proxy";

import { useEffect, useMemo, useState } from "react";
import toast from "react-hot-toast";

import {
  batchCreateStaticProxyBindings,
  createStaticProxyBinding,
  updateStaticProxyBinding,
} from "@/api/static_proxy";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Checkbox } from "@/shadcn-bridge/heroui/checkbox";
import { Chip } from "@/shadcn-bridge/heroui/chip";
import { Input } from "@/shadcn-bridge/heroui/input";
import {
  Modal,
  ModalBody,
  ModalContent,
  ModalFooter,
  ModalHeader,
} from "@/shadcn-bridge/heroui/modal";
import { Select, SelectItem } from "@/shadcn-bridge/heroui/select";
import { Switch } from "@/shadcn-bridge/heroui/switch";

interface BindingFormModalProps {
  isOpen: boolean;
  editing: StaticProxyBindingItem | null;
  sources: StaticProxySourcesData | null;
  proxies: StaticProxyItem[];
  onClose: () => void;
  onSaved: () => void;
}

export function BindingFormModal({
  isOpen,
  editing,
  sources,
  proxies,
  onClose,
  onSaved,
}: BindingFormModalProps) {
  const { t } = useI18n();
  const compatibleNodes = useMemo(
    () => (sources?.nodes ?? []).filter((n) => n.compatible),
    [sources],
  );
  const compatibleTunnels = useMemo(
    () => (sources?.tunnels ?? []).filter((tn) => tn.compatible),
    [sources],
  );

  const defaultType = compatibleTunnels.length ? "tunnel" : "node";
  const initialSourceType = editing?.sourceType ?? defaultType;
  const initialSourceId =
    initialSourceType === "tunnel"
      ? (editing?.sourceRelayId ?? compatibleTunnels[0]?.sourceRelayId)
      : (editing?.sourceId ?? compatibleNodes[0]?.sourceId);
  const [name, setName] = useState(editing?.name ?? "");
  const [sourceType, setSourceType] =
    useState<StaticProxySourceType>(initialSourceType);
  const [sourceKey, setSourceKey] = useState(String(initialSourceId ?? ""));
  const [staticProxyId, setStaticProxyId] = useState(
    String(editing?.staticProxyId ?? proxies[0]?.id ?? ""),
  );
  const [groupIds, setGroupIds] = useState<number[]>(editing?.groupIds ?? []);
  const [enabled, setEnabled] = useState(editing?.enabled ?? true);
  const [saving, setSaving] = useState(false);

  const handleSubmit = async () => {
    const pid = Number(staticProxyId);

    if (!proxies.some((proxy) => proxy.id === pid)) {
      toast.error(t("请选择静态 IP"));

      return;
    }
    let sourceId = 0;
    let sourceRelayId: number | null = null;

    if (sourceType === "node") {
      sourceId = Number(sourceKey);
      if (!sourceId) {
        toast.error(t("请选择落地服务器入站"));

        return;
      }
    } else {
      const relay = compatibleTunnels.find(
        (x) => String(x.sourceRelayId) === sourceKey,
      );

      if (!relay) {
        toast.error(t("请选择中转隧道线路"));

        return;
      }
      sourceId = relay.sourceId;
      sourceRelayId = relay.sourceRelayId;
    }

    if (!sources) {
      toast.error(t("无法加载组合来源"));

      return;
    }
    setSaving(true);
    try {
      const res = editing
        ? await updateStaticProxyBinding({
            id: editing.id,
            name: name.trim(),
            staticProxyId: pid,
            sourceType,
            sourceId,
            sourceRelayId,
            groupIds,
            enabled,
          })
        : await createStaticProxyBinding({
            name: name.trim(),
            staticProxyId: pid,
            sourceType,
            sourceId,
            sourceRelayId,
            groupIds,
            enabled,
          });

      if (res.code !== 0) {
        toast.error(res.msg || t("保存失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") {
        toast(res.msg);
      } else {
        toast.success(editing ? t("已更新") : t("已创建并下发"));
      }
      onSaved();
      onClose();
    } catch {
      toast.error(t("保存失败"));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Modal
      backdrop="blur"
      isOpen={isOpen}
      scrollBehavior="inside"
      size="lg"
      onOpenChange={(open) => !open && onClose()}
    >
      <ModalContent>
        <ModalHeader>
          {editing ? t("编辑静态 IP 组合") : t("新建静态 IP 组合")}
        </ModalHeader>
        <ModalBody className="space-y-3">
          <Input
            label={t("组合节点名称（留空自动生成）")}
            placeholder="HK中转 → 美国住宅 #1"
            value={name}
            variant="bordered"
            onChange={(e) => setName(e.target.value)}
          />

          <Select
            label={t("前置线路类型")}
            selectedKeys={[sourceType]}
            variant="bordered"
            onSelectionChange={(keys) => {
              const v = Array.from(keys)[0] as StaticProxySourceType;

              if (v) {
                setSourceType(v);
                setSourceKey(
                  v === "tunnel"
                    ? String(compatibleTunnels[0]?.sourceRelayId ?? "")
                    : String(compatibleNodes[0]?.sourceId ?? ""),
                );
              }
            }}
          >
            <SelectItem key="tunnel">{t("中转隧道线路")}</SelectItem>
            <SelectItem key="node">{t("服务器直连入站")}</SelectItem>
          </Select>

          {sourceType === "node" ? (
            <Select
              label={t("选择服务器入站")}
              placeholder={t("暂无兼容直连入站")}
              selectedKeys={sourceKey ? [sourceKey] : []}
              variant="bordered"
              onSelectionChange={(keys) => {
                const v = Array.from(keys)[0];

                if (v) setSourceKey(String(v));
              }}
            >
              {compatibleNodes.map((n) => (
                <SelectItem key={String(n.sourceId)}>
                  {`${n.nodeName} · ${n.inboundName} (${n.protocol.toUpperCase()} :${n.sharePort})`}
                </SelectItem>
              ))}
            </Select>
          ) : (
            <Select
              label={t("选择中转隧道线路")}
              placeholder={t("请先在「中转」页面为落地节点创建中转线路")}
              selectedKeys={sourceKey ? [sourceKey] : []}
              variant="bordered"
              onSelectionChange={(keys) => {
                const v = Array.from(keys)[0];

                if (v) setSourceKey(String(v));
              }}
            >
              {compatibleTunnels.map((tn) => (
                <SelectItem key={String(tn.sourceRelayId)}>
                  {`${tn.relayName || tn.tunnelName} → ${tn.targetNodeName}/${tn.targetInboundName} (${tn.targetProtocol.toUpperCase()})`}
                </SelectItem>
              ))}
            </Select>
          )}

          <Select
            label={t("选择落地静态 IP")}
            selectedKeys={staticProxyId ? [staticProxyId] : []}
            variant="bordered"
            onSelectionChange={(keys) => {
              const v = Array.from(keys)[0];

              if (v) setStaticProxyId(String(v));
            }}
          >
            {proxies.map((p) => (
              <SelectItem key={String(p.id)}>
                {`${p.name} (${p.protocol.toUpperCase()} ${p.exitIp || `${p.host}:${p.port}`})`}
              </SelectItem>
            ))}
          </Select>

          {(sources?.nodeGroups ?? []).length > 0 && (
            <div className="space-y-1.5 rounded-lg border border-divider p-3">
              <div className="text-xs font-medium text-default-600">
                {t("加入订阅节点组（可选）")}
              </div>
              <div className="flex flex-wrap gap-3 pt-1">
                {sources?.nodeGroups.map((g) => (
                  <Checkbox
                    key={g.id}
                    isSelected={groupIds.includes(g.id)}
                    size="sm"
                    onValueChange={(checked) =>
                      setGroupIds((prev) =>
                        checked
                          ? [...prev, g.id]
                          : prev.filter((x) => x !== g.id),
                      )
                    }
                  >
                    {g.name}
                  </Checkbox>
                ))}
              </div>
            </div>
          )}

          <div className="flex items-center justify-between rounded-lg border border-divider px-3 py-2">
            <span className="text-sm">{t("启用该组合并同步节点")}</span>
            <Switch isSelected={enabled} size="sm" onValueChange={setEnabled} />
          </div>
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("取消")}
          </Button>
          <Button color="primary" isLoading={saving} onPress={handleSubmit}>
            {t("保存并下发")}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}

interface BatchBindingModalProps {
  isOpen: boolean;
  sources: StaticProxySourcesData | null;
  proxies: StaticProxyItem[];
  onClose: () => void;
  onCreated: () => void;
}

export function BatchBindingModal({
  isOpen,
  sources,
  proxies,
  onClose,
  onCreated,
}: BatchBindingModalProps) {
  const { t } = useI18n();
  const [selectedSources, setSelectedSources] = useState<string[]>([]);
  const [selectedProxyIds, setSelectedProxyIds] = useState<number[]>([]);
  const [groupIds, setGroupIds] = useState<number[]>([]);
  const [namePrefix, setNamePrefix] = useState("");
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => {
    if (!isOpen) return;
    setSelectedSources([]);
    setSelectedProxyIds([]);
    setGroupIds([]);
    setNamePrefix("");
  }, [isOpen]);

  const compatibleNodes = useMemo(
    () => (sources?.nodes ?? []).filter((n) => n.compatible),
    [sources],
  );
  const compatibleTunnels = useMemo(
    () => (sources?.tunnels ?? []).filter((tn) => tn.compatible),
    [sources],
  );

  const toggleSourceKey = (key: string, checked: boolean) => {
    setSelectedSources((prev) =>
      checked ? [...prev, key] : prev.filter((x) => x !== key),
    );
  };

  const toggleProxy = (id: number, checked: boolean) => {
    setSelectedProxyIds((prev) =>
      checked ? [...prev, id] : prev.filter((x) => x !== id),
    );
  };

  const totalPairs = selectedSources.length * selectedProxyIds.length;

  const handleSubmit = async () => {
    if (totalPairs === 0) {
      toast.error(t("请至少选择一条前置线路和一个静态 IP"));

      return;
    }
    const payloadSources = selectedSources
      .map((key) => {
        if (key.startsWith("node:")) {
          return {
            sourceType: "node" as const,
            sourceId: Number(key.slice(5)),
          };
        }
        const [tid, rid] = key.slice(7).split(":").map(Number);

        return {
          sourceType: "tunnel" as const,
          sourceId: tid,
          sourceRelayId: rid,
        };
      })
      .filter((x) => x.sourceId > 0);

    setSubmitting(true);
    try {
      const res = await batchCreateStaticProxyBindings({
        sources: payloadSources,
        staticProxyIds: selectedProxyIds,
        namePrefix: namePrefix.trim(),
        groupIds,
        enabled: true,
      });

      if (res.code !== 0) {
        toast.error(res.msg || t("批量生成失败"));

        return;
      }
      toast.success(
        t("已生成 {created} 条组合，跳过 {skipped} 条", {
          created: res.data.createdCount,
          skipped: res.data.skipped?.length ?? 0,
        }),
      );
      if (res.data.warnings?.length) toast(res.data.warnings.join("；"));
      onCreated();
      onClose();
    } catch {
      toast.error(t("批量生成失败"));
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <Modal
      backdrop="blur"
      isOpen={isOpen}
      scrollBehavior="inside"
      size="2xl"
      onOpenChange={(open) => !open && onClose()}
    >
      <ModalContent>
        <ModalHeader>{t("批量排列组合生成")}</ModalHeader>
        <ModalBody className="space-y-4">
          <Input
            label={t("节点名称前缀（可选）")}
            placeholder="[静态池] "
            value={namePrefix}
            variant="bordered"
            onChange={(e) => setNamePrefix(e.target.value)}
          />

          <div className="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div className="space-y-2 rounded-lg border border-divider p-3">
              <div className="flex items-center justify-between text-xs font-medium">
                <span>{t("前置线路（服务器 / 中转隧道）")}</span>
                <Chip size="sm" variant="flat">
                  {selectedSources.length}
                </Chip>
              </div>
              <div className="max-h-56 space-y-1.5 overflow-y-auto text-xs">
                {compatibleTunnels.map((tn) => {
                  const key = `tunnel:${tn.sourceId}:${tn.sourceRelayId}`;

                  return (
                    <Checkbox
                      key={key}
                      className="flex w-full items-start py-0.5"
                      isSelected={selectedSources.includes(key)}
                      size="sm"
                      onValueChange={(c) => toggleSourceKey(key, c)}
                    >
                      <span className="truncate">
                        [中转] {tn.relayName || tn.tunnelName} →{" "}
                        {tn.targetNodeName}
                      </span>
                    </Checkbox>
                  );
                })}
                {compatibleNodes.map((n) => {
                  const key = `node:${n.sourceId}`;

                  return (
                    <Checkbox
                      key={key}
                      className="flex w-full items-start py-0.5"
                      isSelected={selectedSources.includes(key)}
                      size="sm"
                      onValueChange={(c) => toggleSourceKey(key, c)}
                    >
                      <span className="truncate">
                        [直连] {n.nodeName} · {n.inboundName} (
                        {n.protocol.toUpperCase()})
                      </span>
                    </Checkbox>
                  );
                })}
              </div>
            </div>

            <div className="space-y-2 rounded-lg border border-divider p-3">
              <div className="flex items-center justify-between text-xs font-medium">
                <span>{t("静态 IP 池")}</span>
                <Chip size="sm" variant="flat">
                  {selectedProxyIds.length}
                </Chip>
              </div>
              <div className="max-h-56 space-y-1.5 overflow-y-auto text-xs">
                {proxies.map((p) => (
                  <Checkbox
                    key={p.id}
                    className="flex w-full items-start py-0.5"
                    isSelected={selectedProxyIds.includes(p.id)}
                    size="sm"
                    onValueChange={(c) => toggleProxy(p.id, c)}
                  >
                    <span className="truncate">
                      {p.name} ({p.exitIp || `${p.host}:${p.port}`})
                    </span>
                  </Checkbox>
                ))}
              </div>
            </div>
          </div>

          {(sources?.nodeGroups ?? []).length > 0 && (
            <div className="space-y-1.5 rounded-lg border border-divider p-3">
              <div className="text-xs font-medium text-default-600">
                {t("自动加入订阅节点组（可选）")}
              </div>
              <div className="flex flex-wrap gap-3 pt-1">
                {sources?.nodeGroups.map((g) => (
                  <Checkbox
                    key={g.id}
                    isSelected={groupIds.includes(g.id)}
                    size="sm"
                    onValueChange={(c) =>
                      setGroupIds((prev) =>
                        c ? [...prev, g.id] : prev.filter((x) => x !== g.id),
                      )
                    }
                  >
                    {g.name}
                  </Checkbox>
                ))}
              </div>
            </div>
          )}

          <div className="text-xs text-default-500">
            {t(
              "预计生成组合数量：{n} 条（已存在的相同线路+IP 组合将自动跳过）",
              {
                n: totalPairs,
              },
            )}
          </div>
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("取消")}
          </Button>
          <Button
            color="primary"
            isDisabled={totalPairs === 0}
            isLoading={submitting}
            onPress={handleSubmit}
          >
            {t("生成并下发")} ({totalPairs})
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}
