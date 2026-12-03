import type {
  StaticProxyImportPreview,
  StaticProxyProtocol,
} from "@/api/static_proxy";

import { useEffect, useState } from "react";
import toast from "react-hot-toast";

import {
  importStaticProxies,
  previewStaticProxyImport,
} from "@/api/static_proxy";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Chip } from "@/shadcn-bridge/heroui/chip";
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

interface ImportModalProps {
  isOpen: boolean;
  onClose: () => void;
  onImported: () => void;
}

export function StaticProxyImportModal({
  isOpen,
  onClose,
  onImported,
}: ImportModalProps) {
  const { t } = useI18n();
  const [text, setText] = useState("");
  const [defaultProtocol, setDefaultProtocol] =
    useState<StaticProxyProtocol>("socks5");
  const [remarkSeparator, setRemarkSeparator] = useState("|");
  const [countryCode, setCountryCode] = useState("");
  const [region, setRegion] = useState("");
  const [tagsText, setTagsText] = useState("");
  const [expiresDate, setExpiresDate] = useState("");
  const [udpEnabled, setUdpEnabled] = useState(false);
  const [preview, setPreview] = useState<StaticProxyImportPreview | null>(null);
  const [previewing, setPreviewing] = useState(false);
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => {
    if (!isOpen) return;
    if (!text.trim()) {
      setPreview(null);

      return;
    }
    const timer = window.setTimeout(async () => {
      setPreviewing(true);
      try {
        const res = await previewStaticProxyImport({
          text,
          defaultProtocol,
          remarkSeparator,
        });

        if (res.code === 0) {
          setPreview(res.data);
        }
      } finally {
        setPreviewing(false);
      }
    }, 250);

    return () => window.clearTimeout(timer);
  }, [isOpen, text, defaultProtocol, remarkSeparator]);

  const handleResetAndClose = () => {
    setText("");
    setPreview(null);
    onClose();
  };

  const handleSubmit = async () => {
    if (!preview || preview.validCount === 0) {
      toast.error(t("没有可导入的有效记录"));

      return;
    }
    let expiresAt: number | null = null;

    if (expiresDate.trim()) {
      const parts = expiresDate.trim().split("-");

      if (parts.length === 3) {
        expiresAt = new Date(
          Number(parts[0]),
          Number(parts[1]) - 1,
          Number(parts[2]),
          23,
          59,
          59,
          999,
        ).getTime();
      }
    }
    setSubmitting(true);
    try {
      const res = await importStaticProxies({
        text,
        defaultProtocol,
        remarkSeparator,
        countryCode: countryCode.trim().toUpperCase(),
        region: region.trim(),
        tags: tagsText
          .split(/[,，]/)
          .map((s) => s.trim())
          .filter(Boolean),
        udpEnabled,
        expiresAt,
        enabled: true,
      });

      if (res.code !== 0) {
        toast.error(res.msg || t("导入失败"));

        return;
      }
      toast.success(
        t("成功导入 {count} 条静态 IP", { count: res.data.createdCount }),
      );
      onImported();
      handleResetAndClose();
    } catch {
      toast.error(t("导入失败"));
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
      onOpenChange={(open) => !open && handleResetAndClose()}
    >
      <ModalContent>
        <ModalHeader>{t("批量导入静态 IP")}</ModalHeader>
        <ModalBody className="space-y-3">
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Select
              label={t("无协议前缀时默认协议")}
              selectedKeys={[defaultProtocol]}
              variant="bordered"
              onSelectionChange={(keys) => {
                const v = Array.from(keys)[0] as StaticProxyProtocol;

                if (v) setDefaultProtocol(v);
              }}
            >
              <SelectItem key="socks5">SOCKS5</SelectItem>
              <SelectItem key="http">HTTP</SelectItem>
            </Select>
            <Input
              label={t("备注分隔符（可选）")}
              placeholder="例如 | 或 # 或 ,"
              value={remarkSeparator}
              variant="bordered"
              onChange={(e) => setRemarkSeparator(e.target.value)}
            />
          </div>

          <Textarea
            description={t(
              "每行一条，支持 ip:port、ip:port:user:pass、socks5://user:pass@ip:port、http://user:pass@ip:port，可附带分隔符备注",
            )}
            label={t("粘贴代理列表")}
            minRows={5}
            placeholder={
              "198.51.100.12:1080:user1:pass1|美国住宅1\nsocks5://user2:pass2@203.0.113.8:1080#日本ISP\nhttp://192.0.2.5:8080"
            }
            value={text}
            variant="bordered"
            onChange={(e) => setText(e.target.value)}
          />

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
            <Input
              label={t("统一国家代码（可选）")}
              placeholder="US"
              value={countryCode}
              variant="bordered"
              onChange={(e) => setCountryCode(e.target.value)}
            />
            <Input
              label={t("统一地区（可选）")}
              placeholder="美国"
              value={region}
              variant="bordered"
              onChange={(e) => setRegion(e.target.value)}
            />
            <Input
              label={t("统一到期日期（可选）")}
              type="date"
              value={expiresDate}
              variant="bordered"
              onChange={(e) => setExpiresDate(e.target.value)}
            />
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <Input
              label={t("统一标签（逗号分隔，可选）")}
              placeholder="ISP, 住宅"
              value={tagsText}
              variant="bordered"
              onChange={(e) => setTagsText(e.target.value)}
            />
            <div className="flex items-center justify-between rounded-lg border border-divider px-3 py-2">
              <span className="text-xs text-default-600">
                {t("统一开启 UDP（仅 SOCKS5 生效）")}
              </span>
              <Switch
                isSelected={udpEnabled}
                size="sm"
                onValueChange={setUdpEnabled}
              />
            </div>
          </div>

          {preview && (
            <div className="space-y-2 rounded-lg border border-divider p-3">
              <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                <div className="flex items-center gap-2">
                  <Chip color="default" size="sm" variant="flat">
                    {t("共 {n} 行", { n: preview.totalCount })}
                  </Chip>
                  <Chip color="success" size="sm" variant="flat">
                    {t("有效 {n}", { n: preview.validCount })}
                  </Chip>
                  {preview.invalidCount > 0 && (
                    <Chip color="danger" size="sm" variant="flat">
                      {t("错误 {n}", { n: preview.invalidCount })}
                    </Chip>
                  )}
                </div>
                {previewing && (
                  <span className="text-default-400">{t("解析中...")}</span>
                )}
              </div>

              <div className="max-h-48 space-y-1.5 overflow-y-auto pr-1 text-xs">
                {preview.items.map((item) => (
                  <div
                    key={item.line}
                    className={`flex items-center justify-between gap-2 rounded px-2 py-1.5 ${
                      item.valid
                        ? "bg-default-50 dark:bg-default-100/20"
                        : "bg-danger-50/70 text-danger dark:bg-danger-50/10"
                    }`}
                  >
                    <div className="min-w-0 flex-1">
                      <div className="truncate font-mono">
                        #{item.line}{" "}
                        {item.valid
                          ? `${item.protocol.toUpperCase()} ${item.host}:${item.port}${item.username ? ` (${item.username})` : ""}`
                          : item.rawMasked}
                      </div>
                      {item.valid ? (
                        <div className="truncate text-default-400">
                          {item.name}
                          {item.hasPassword ? " · 已含密码" : ""}
                        </div>
                      ) : (
                        <div className="truncate text-danger">{item.error}</div>
                      )}
                    </div>
                    <Chip
                      color={item.valid ? "success" : "danger"}
                      size="sm"
                      variant="flat"
                    >
                      {item.valid ? t("有效") : t("无效")}
                    </Chip>
                  </div>
                ))}
              </div>
            </div>
          )}
        </ModalBody>
        <ModalFooter>
          <Button variant="light" onPress={handleResetAndClose}>
            {t("取消")}
          </Button>
          <Button
            color="primary"
            isDisabled={!preview || preview.validCount === 0}
            isLoading={submitting}
            onPress={handleSubmit}
          >
            {t("确认导入")}
            {preview?.validCount ? ` (${preview.validCount})` : ""}
          </Button>
        </ModalFooter>
      </ModalContent>
    </Modal>
  );
}
