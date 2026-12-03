import type { StaticProxyItem, StaticProxyProtocol } from "@/api/static_proxy";

import { useEffect, useState } from "react";
import toast from "react-hot-toast";

import { createStaticProxy, updateStaticProxy } from "@/api/static_proxy";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Input, Textarea } from "@/shadcn-bridge/heroui/input";
import {
  Modal,
  ModalBody,
  ModalContent,
  ModalFooter,
  ModalHeader,
} from "@/shadcn-bridge/heroui/modal";
import { Select, SelectItem } from "@/shadcn-bridge/heroui/select";
import { Switch } from "@/shadcn-bridge/heroui/switch";

interface ProxyFormModalProps {
  isOpen: boolean;
  editing: StaticProxyItem | null;
  onClose: () => void;
  onSaved: () => void;
}

function toDateInputValue(ts: number | null | undefined): string {
  if (!ts || ts <= 0) return "";
  const d = new Date(ts);
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, "0");
  const day = String(d.getDate()).padStart(2, "0");

  return `${y}-${m}-${day}`;
}

function fromDateInputValue(val: string): number | null {
  const trimmed = val.trim();

  if (!trimmed) return null;
  const parts = trimmed.split("-");

  if (parts.length !== 3) return null;
  const year = Number(parts[0]);
  const month = Number(parts[1]);
  const day = Number(parts[2]);

  if (!year || !month || !day) return null;

  return new Date(year, month - 1, day, 23, 59, 59, 999).getTime();
}

export function ProxyFormModal({
  isOpen,
  editing,
  onClose,
  onSaved,
}: ProxyFormModalProps) {
  const { t } = useI18n();
  const [name, setName] = useState("");
  const [protocol, setProtocol] = useState<StaticProxyProtocol>("socks5");
  const [host, setHost] = useState("");
  const [port, setPort] = useState("1080");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [clearPassword, setClearPassword] = useState(false);
  const [udpEnabled, setUdpEnabled] = useState(false);
  const [countryCode, setCountryCode] = useState("");
  const [region, setRegion] = useState("");
  const [tagsText, setTagsText] = useState("");
  const [expiresDate, setExpiresDate] = useState("");
  const [remark, setRemark] = useState("");
  const [enabled, setEnabled] = useState(true);
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (!isOpen) return;
    if (editing) {
      setName(editing.name);
      setProtocol(editing.protocol);
      setHost(editing.host);
      setPort(String(editing.port));
      setUsername(editing.username);
      setPassword("");
      setClearPassword(false);
      setUdpEnabled(editing.udpEnabled);
      setCountryCode(editing.countryCode);
      setRegion(editing.region);
      setTagsText((editing.tags || []).join(", "));
      setExpiresDate(toDateInputValue(editing.expiresAt));
      setRemark(editing.remark);
      setEnabled(editing.enabled);
    } else {
      setName("");
      setProtocol("socks5");
      setHost("");
      setPort("1080");
      setUsername("");
      setPassword("");
      setClearPassword(false);
      setUdpEnabled(false);
      setCountryCode("");
      setRegion("");
      setTagsText("");
      setExpiresDate("");
      setRemark("");
      setEnabled(true);
    }
  }, [isOpen, editing]);

  const handleSubmit = async () => {
    const portNum = Number(port);

    if (!name.trim()) {
      toast.error(t("请填写名称"));

      return;
    }
    if (!host.trim()) {
      toast.error(t("请填写代理地址"));

      return;
    }
    if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
      toast.error(t("端口必须在 1-65535 之间"));

      return;
    }

    const tags = tagsText
      .split(/[,，]/)
      .map((s) => s.trim())
      .filter(Boolean);

    setSaving(true);
    try {
      const payload = {
        id: editing?.id,
        name: name.trim(),
        protocol,
        host: host.trim(),
        port: portNum,
        username: username.trim(),
        password: password || undefined,
        clearPassword,
        udpEnabled: protocol === "socks5" ? udpEnabled : false,
        countryCode: countryCode.trim().toUpperCase(),
        region: region.trim(),
        tags,
        expiresAt:
          editing && expiresDate === toDateInputValue(editing.expiresAt)
            ? null
            : (fromDateInputValue(expiresDate) ?? 0),
        remark: remark.trim(),
        enabled,
      };
      const res = editing
        ? await updateStaticProxy(payload)
        : await createStaticProxy(payload);

      if (res.code !== 0) {
        toast.error(res.msg || t("保存失败"));

        return;
      }
      if (res.msg && res.msg !== "操作成功") {
        toast(res.msg);
      } else {
        toast.success(editing ? t("已更新") : t("已创建"));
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
          {editing ? t("编辑静态 IP") : t("新增静态 IP")}
        </ModalHeader>
        <ModalBody className="space-y-3">
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Input
              isRequired
              label={t("名称")}
              placeholder="美国住宅 #1"
              value={name}
              variant="bordered"
              onChange={(e) => setName(e.target.value)}
            />
            <Select
              label={t("协议")}
              selectedKeys={[protocol]}
              variant="bordered"
              onSelectionChange={(keys) => {
                const v = Array.from(keys)[0] as StaticProxyProtocol;

                if (v) {
                  setProtocol(v);
                  if (v === "http") setUdpEnabled(false);
                }
              }}
            >
              <SelectItem key="socks5">SOCKS5</SelectItem>
              <SelectItem key="http">HTTP</SelectItem>
            </Select>
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
            <div className="sm:col-span-2">
              <Input
                isRequired
                label={t("代理主机")}
                placeholder="198.51.100.12"
                value={host}
                variant="bordered"
                onChange={(e) => setHost(e.target.value)}
              />
            </div>
            <Input
              isRequired
              label={t("端口")}
              placeholder="1080"
              type="number"
              value={port}
              variant="bordered"
              onChange={(e) => setPort(e.target.value)}
            />
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Input
              label={t("用户名（可选）")}
              value={username}
              variant="bordered"
              onChange={(e) => setUsername(e.target.value)}
            />
            <Input
              label={t("密码（可选）")}
              placeholder={
                editing?.hasPassword
                  ? t("已设置密码，留空保持不变")
                  : t("输入代理密码")
              }
              type="password"
              value={password}
              variant="bordered"
              onChange={(e) => {
                setPassword(e.target.value);
                if (e.target.value) setClearPassword(false);
              }}
            />
          </div>

          {editing?.hasPassword && (
            <div className="flex items-center justify-between rounded-lg border border-divider px-3 py-2 text-xs">
              <span className="text-default-500">
                {t("清除已保存的代理密码")}
              </span>
              <Switch
                isSelected={clearPassword}
                size="sm"
                onValueChange={(v) => {
                  setClearPassword(v);
                  if (v) setPassword("");
                }}
              />
            </div>
          )}

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
            <Input
              label={t("国家代码")}
              maxLength={8}
              placeholder="US"
              value={countryCode}
              variant="bordered"
              onChange={(e) => setCountryCode(e.target.value)}
            />
            <Input
              label={t("地区描述")}
              placeholder="美国 · 洛杉矶"
              value={region}
              variant="bordered"
              onChange={(e) => setRegion(e.target.value)}
            />
            <Input
              label={t("到期日期（可选）")}
              type="date"
              value={expiresDate}
              variant="bordered"
              onChange={(e) => setExpiresDate(e.target.value)}
            />
          </div>

          <Input
            label={t("标签（逗号分隔）")}
            placeholder="住宅, ISP, AT&T"
            value={tagsText}
            variant="bordered"
            onChange={(e) => setTagsText(e.target.value)}
          />

          <Textarea
            label={t("备注")}
            minRows={2}
            value={remark}
            variant="bordered"
            onChange={(e) => setRemark(e.target.value)}
          />

          <div className="space-y-2 rounded-lg border border-divider p-3">
            <div className="flex items-center justify-between">
              <div>
                <div className="text-sm font-medium">{t("启用 UDP 转发")}</div>
                <div className="text-xs text-default-400">
                  {protocol === "http"
                    ? t("HTTP 代理不支持 UDP，内核将自动拦截 UDP/QUIC")
                    : t(
                        "默认关闭以屏蔽 QUIC (UDP 443) 黑洞，仅当确认上游支持 UDP ASSOCIATE 时开启",
                      )}
                </div>
              </div>
              <Switch
                isDisabled={protocol !== "socks5"}
                isSelected={protocol === "socks5" && udpEnabled}
                size="sm"
                onValueChange={setUdpEnabled}
              />
            </div>
            <div className="flex items-center justify-between pt-1">
              <div className="text-sm font-medium">{t("启用该静态 IP")}</div>
              <Switch
                isSelected={enabled}
                size="sm"
                onValueChange={setEnabled}
              />
            </div>
          </div>
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={onClose}>
            {t("取消")}
          </Button>
          <Button color="primary" isLoading={saving} onPress={handleSubmit}>
            {t("保存")}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}
