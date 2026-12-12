import type {
  RoutingCatalog,
  RoutingProfile,
  RuleLibraryDraft,
  SubRuleGroup,
  SubRouting,
} from "@/api";

import { useState } from "react";
import toast from "react-hot-toast";
import { Plus, RefreshCw, ChevronRight } from "lucide-react";

import {
  saveRoutingProfile,
  saveRuleLibrary,
  refreshRuleLibrary,
  deleteRoutingItem,
} from "@/api";
import { useI18n } from "@/i18n";
import { Button } from "@/shadcn-bridge/heroui/button";
import { Input } from "@/shadcn-bridge/heroui/input";
import {
  Modal,
  ModalContent,
  ModalHeader,
  ModalBody,
  ModalFooter,
} from "@/shadcn-bridge/heroui/modal";
import { ListRow } from "@/components/page-kit";
import {
  RoutingEditor,
  defaultRouting,
  routingModes,
} from "@/pages/subscription/routing";
import {
  publicRulePresets,
  routingSelectStyle,
} from "@/pages/subscription/routing-options";

type Editor =
  | {
      kind: "profile";
      item: { id?: number; name: string; routing: SubRouting };
      used: number;
    }
  | { kind: "library"; item: RuleLibraryDraft; used: number };

export function RoutingCenter({
  catalog,
  regions,
  services,
  onReload,
}: {
  catalog: RoutingCatalog;
  regions: string[];
  services: SubRuleGroup[];
  onReload: () => Promise<void>;
}) {
  const { t } = useI18n();
  const [editor, setEditor] = useState<Editor>();
  const [deleting, setDeleting] = useState(false);
  const [saving, setSaving] = useState(false);
  const [refreshing, setRefreshing] = useState<number>();
  const [error, setError] = useState("");
  const open = (next: Editor) => {
    setDeleting(false);
    setError("");
    setEditor(next);
  };
  const profile = (p?: RoutingProfile) =>
    open({
      kind: "profile",
      used: p?.used ?? 0,
      item: {
        id: p?.id,
        name: p?.name ?? "",
        routing: p?.routing ?? defaultRouting(),
      },
    });
  const library = (item?: RuleLibraryDraft, used = 0) =>
    open({
      kind: "library",
      used,
      item: item ?? { url: "", name: "", format: "clash", intervalHours: 24 },
    });
  const refresh = async (id: number) => {
    setRefreshing(id);
    try {
      const res = await refreshRuleLibrary(id);

      if (res.code === 0) toast.success(t("规则库已更新"));
      else toast.error(res.msg || t("刷新失败"));
    } catch {
      toast.error(t("刷新失败"));
    } finally {
      await onReload();
      setRefreshing(undefined);
    }
  };
  const submit = async () => {
    if (!editor || saving) return;
    setSaving(true);
    setError("");
    try {
      const res =
        deleting && editor.item.id
          ? await deleteRoutingItem(editor.kind, editor.item.id)
          : editor.kind === "profile"
            ? await saveRoutingProfile(editor.item)
            : await saveRuleLibrary(editor.item);

      if (res.code !== 0) {
        setError(res.msg || t("操作失败"));

        return;
      }
      toast.success(t(deleting ? "已删除" : "已保存"));
      setEditor(undefined);
      await onReload();
    } catch {
      setError(t("操作失败"));
    } finally {
      setSaving(false);
    }
  };
  const title =
    editor?.kind === "profile"
      ? editor.item.id
        ? "编辑分流方案"
        : "新建分流方案"
      : editor?.item.id
        ? "编辑规则库"
        : "添加规则库";

  return (
    <div className="space-y-8">
      <section className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="min-w-44 flex-1">
            <h2 className="text-base font-semibold">{t("共享方案")}</h2>
            <p className="mt-1 text-xs leading-relaxed text-default-500">
              {t("在订阅的「规则」中引用。修改后，下次刷新订阅时生效。")}
            </p>
          </div>
          <Button
            color="primary"
            size="sm"
            startContent={<Plus size={15} />}
            onPress={() => profile()}
          >
            {t("新建方案")}
          </Button>
        </div>
        <div className="divide-y divide-divider rounded-xl border border-divider bg-content1">
          {catalog.profiles.length === 0 && (
            <p className="px-4 py-6 text-sm text-default-500">
              {t(
                "还没有共享方案。可以先创建一套国内直连规则，供手机和电脑共同使用。",
              )}
            </p>
          )}
          {catalog.profiles.map((p) => (
            <ListRow
              key={p.id}
              meta={
                <span className="break-words">
                  {t(routingModes[p.routing.mode])} ·{" "}
                  {t("{count} 条订阅引用", { count: p.used })} ·{" "}
                  {new Date(p.updatedTime).toLocaleString()}
                </span>
              }
              right={<ChevronRight className="text-default-400" size={16} />}
              title={p.name}
              onPress={() => profile(p)}
            />
          ))}
        </div>
      </section>
      <section className="space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="min-w-44 flex-1">
            <h2 className="text-base font-semibold">{t("规则库")}</h2>
            <p className="mt-1 text-xs leading-relaxed text-default-500">
              {t(
                "面板定时下载并转换，随订阅下发规则内容。源地址不会发给客户端。",
              )}
            </p>
          </div>
          <Button
            size="sm"
            startContent={<Plus size={15} />}
            variant="flat"
            onPress={() => library()}
          >
            {t("添加规则库")}
          </Button>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <span className="mr-1 text-xs text-default-500">{t("常用来源")}</span>
          {publicRulePresets.map((p) => (
            <Button
              key={p.name}
              size="sm"
              variant="bordered"
              onPress={() => library({ ...p, name: t(p.name) })}
            >
              {t(p.name)}
            </Button>
          ))}
        </div>
        {catalog.libraries.length > 0 && (
          <div className="divide-y divide-divider rounded-xl border border-divider bg-content1">
            {catalog.libraries.map((l) => (
              <ListRow
                key={l.id}
                footer={
                  <div className="space-y-0.5 text-xs text-default-500">
                    <p>
                      {t("上次成功")} ·{" "}
                      {new Date(l.updatedTime).toLocaleString()}
                    </p>
                    {l.lastError && (
                      <p className="break-words text-warning">
                        {t("使用上次成功版本")} · {l.lastError}
                      </p>
                    )}
                  </div>
                }
                meta={
                  <span className="break-words">
                    {t("{count} 条规则", { count: l.count })} · {l.host} ·{" "}
                    {l.intervalHours
                      ? t("每 {hours} 小时", { hours: l.intervalHours })
                      : t("仅手动刷新")}
                  </span>
                }
                right={
                  <Button
                    isIconOnly
                    aria-label={t("刷新规则库")}
                    isDisabled={!!refreshing}
                    isLoading={refreshing === l.id}
                    size="sm"
                    variant="light"
                    onPress={() => void refresh(l.id)}
                  >
                    <RefreshCw size={15} />
                  </Button>
                }
                title={l.name}
                onPress={() =>
                  library(
                    {
                      id: l.id,
                      name: l.name,
                      url: "",
                      format: l.format,
                      intervalHours: l.intervalHours,
                    },
                    l.used,
                  )
                }
              />
            ))}
          </div>
        )}
      </section>
      <Modal
        classNames={{
          base: "!w-[calc(100%-32px)] !mx-auto sm:!w-full overflow-hidden",
        }}
        isDismissable={!saving}
        isOpen={!!editor}
        placement="center"
        scrollBehavior="inside"
        size={editor?.kind === "profile" ? "2xl" : "lg"}
        onOpenChange={(v) => {
          if (!v && !saving) setEditor(undefined);
        }}
      >
        <ModalContent className="max-h-[calc(100dvh-2rem)]">
          {editor && (
            <>
              <ModalHeader>{t(title)}</ModalHeader>
              <ModalBody className="min-w-0 space-y-3 pb-4">
                <Input
                  label={t("名称")}
                  maxLength={100}
                  value={editor.item.name}
                  onChange={(e) => {
                    const name = e.target.value;

                    setEditor((old) =>
                      !old
                        ? old
                        : old.kind === "profile"
                          ? { ...old, item: { ...old.item, name } }
                          : { ...old, item: { ...old.item, name } },
                    );
                  }}
                />
                {editor.used > 0 && (
                  <p className="text-xs text-default-500">
                    {t(
                      "正在被 {count} 处引用。修改会同步生效，解除引用后才能删除。",
                      { count: editor.used },
                    )}
                  </p>
                )}
                {editor.kind === "profile" ? (
                  <RoutingEditor
                    libraries={catalog.libraries}
                    regions={regions}
                    routing={editor.item.routing}
                    services={services}
                    onChange={(routing) =>
                      setEditor({
                        ...editor,
                        item: { ...editor.item, routing },
                      })
                    }
                    onReload={onReload}
                  />
                ) : (
                  <>
                    <Input
                      autoComplete="off"
                      label={t("规则地址")}
                      placeholder={
                        editor.item.id ? t("留空保留原地址") : "https://…"
                      }
                      spellCheck={false}
                      value={editor.item.url}
                      onChange={(e) =>
                        setEditor({
                          ...editor,
                          item: { ...editor.item, url: e.target.value.trim() },
                        })
                      }
                    />
                    <label className="grid gap-1 text-sm">
                      {t("文件格式")}
                      <select
                        className={routingSelectStyle}
                        value={editor.item.format}
                        onChange={(e) =>
                          setEditor({
                            ...editor,
                            item: {
                              ...editor.item,
                              format: e.target
                                .value as RuleLibraryDraft["format"],
                            },
                          })
                        }
                      >
                        <option value="clash">Clash YAML · payload</option>
                        <option value="text">
                          {t("文本 · 域名、IP 或经典规则")}
                        </option>
                        <option value="singbox">sing-box JSON · rules</option>
                        <option value="srs">sing-box · .srs</option>
                        <option value="mrs-domain">
                          Mihomo · .mrs · domain
                        </option>
                        <option value="mrs-ipcidr">
                          Mihomo · .mrs · ipcidr
                        </option>
                      </select>
                    </label>
                    {(editor.item.format === "srs" ||
                      editor.item.format.startsWith("mrs-")) && (
                      <p className="text-xs text-default-500">
                        {t(
                          "转换二进制规则需要面板安装对应内核。仅导入可信来源，无法转换的条件会阻止更新。",
                        )}
                      </p>
                    )}
                    <Input
                      label={t("更新间隔（小时）")}
                      max={720}
                      min={0}
                      type="number"
                      value={String(editor.item.intervalHours)}
                      onChange={(e) =>
                        setEditor({
                          ...editor,
                          item: {
                            ...editor.item,
                            intervalHours: Number(e.target.value),
                          },
                        })
                      }
                    />
                    <p className="text-xs leading-relaxed text-default-500">
                      {t(
                        "填 0 仅手动刷新。单库最多 12,000 条，转换后不超过 256 KiB。只接受完整域名、域名后缀和 IP 网段，不执行脚本或规则中的出口。",
                      )}
                    </p>
                  </>
                )}
              </ModalBody>
              {error && (
                <p
                  className="break-words px-6 py-2 text-sm text-danger"
                  role="alert"
                >
                  {error}
                </p>
              )}
              <ModalFooter className="flex-wrap items-center">
                {editor.item.id && !editor.used && !deleting && (
                  <Button
                    className="mr-auto"
                    color="danger"
                    isDisabled={saving}
                    size="sm"
                    variant="light"
                    onPress={() => setDeleting(true)}
                  >
                    {t("删除")}
                  </Button>
                )}
                {deleting && (
                  <span className="mr-auto text-sm text-danger">
                    {t("确认删除此项？")}
                  </span>
                )}
                <Button
                  isDisabled={saving}
                  variant="light"
                  onPress={() =>
                    deleting ? setDeleting(false) : setEditor(undefined)
                  }
                >
                  {t("取消")}
                </Button>
                <Button
                  color={deleting ? "danger" : "primary"}
                  isDisabled={
                    !deleting &&
                    (!editor.item.name.trim() ||
                      (editor.kind === "library" &&
                        !editor.item.id &&
                        !editor.item.url))
                  }
                  isLoading={saving}
                  onPress={() => void submit()}
                >
                  {t(
                    deleting
                      ? "确认删除"
                      : editor.kind === "library"
                        ? "下载并保存"
                        : "保存",
                  )}
                </Button>
              </ModalFooter>
            </>
          )}
        </ModalContent>
      </Modal>
    </div>
  );
}
