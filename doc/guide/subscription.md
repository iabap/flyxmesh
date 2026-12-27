# 订阅与客户端

**订阅** 页管理所有订阅链接。思路和 Sub-Store 一样：**来源 → 处理 → 输出**。页面上方分成 **订阅** 和 **节点组** 两个标签：

- **节点组**：从节点和订阅源里挑选，筛选、改名、排序后存成一份节点列表，见 [节点组与订阅源](./subscription-sources.md)
- **订阅**：选一个或几个节点组，再加分流规则、链式代理和模板，客户端拿到的格式按 UA 自动识别（也可以复制指定格式的链接）

同一个节点组可以给多个订阅用，改一次所有订阅都跟着变。

升级前的订阅链接会变成这里的“我的订阅”，链接不变；原来的订阅设置和共享用户也会自动迁移过来。升级到有节点组的版本时，每个订阅原来的来源、筛选、命名和脚本会搬进一个同名的节点组，订阅输出的节点不变。

## 管理订阅

所有订阅在同一个页面集中管理，靠名称与标签区分（例如“我的手机”“小明”）：

- **顶部概览与多维筛选**：顶部统计条实时展示活跃订阅、30 天内即将到期（7 天内红色高亮）、超额/过期/IP 暂停和累计流量；支持按状态（全部 / 正常 / 即将到期 / 异常 / 已停用）、节点组、自定义标签、置顶及关键词（支持搜订阅分组）组合筛选，以及按自定义顺序 / 到期时间 / 已用流量 / 节点数 / 名称排序
- **独立订阅分组与平铺视图**：订阅拥有独立的「订阅分组」（如「自用」「拼车」「家庭」，与节点组解耦），默认按订阅分组折叠展示，「已置顶」订阅归入顶部置顶区，未设置分组的归入「未分组」，支持全部展开 / 折叠或切换平铺视图；无筛选且使用自定义顺序时，可直接拖动每行左侧手柄调整顺序
- **批量管理与快捷操作**：点击「批量」进入多选模式，可一键批量启用、停用、续期（+30 天 / +90 天 / +1 年）、重置流量、设分组、增删标签及置顶 / 取消置顶；单条订阅支持一键置顶与一键克隆；列表同时展示实时在线 IP 徽章与 `IP 超限暂停` 状态
- 新建的订阅都有自己的凭据，可以设到期、流量上限、在线 IP 上限与 24h 拉取 IP 上限，见 [凭据、到期与流量](./subscription-users.md)

编辑订阅分成 **基本 / 节点 / 规则 / 预览** 四页，在任一页都能直接保存：

- **基本**：名称、到期、流量上限、每月重置、**IP 限制与防分享**（同时在线 IP 上限、超限动作、暂停时长、24 小时拉取 IP 上限）、备注、**订阅分组**（支持快速点选已有分组，纳入备份）、分类标签
- **节点**：选用哪些 [节点组](./subscription-sources.md)，支持实时搜索节点组并按列表顺序输出、上下调整
- **规则** 可选 [智能分流或经典规则](./subscription-rules.md)、按地区分组和链式代理。智能分流可独立配置，也可引用 **订阅 → 分流** 中的共享方案和规则库。支持按域名或 IP 预演、检查生成配置。已选择的客户端模板优先。
- **预览**：打开就自动生成，可查看最终节点和链式角色。拖动单个节点左侧的手柄并保存，客户端刷新订阅后会收到新顺序。排序只影响这条订阅，不改节点组；后来加入的节点排在末尾。点「恢复默认」可改回节点组顺序

链式代理与 IP 限制默认折叠，标题旁显示当前设置了什么，点开即可修改。点开订阅详情可切换 **导入 / 流量统计 / IP 与记录** 三个页签。

## 静态 IP 组合

在「静态 IP 池」搜索地址或名称，搜索和状态筛选覆盖整个池。列表每次展示 100 条，点「加载更多」继续查看。在「静态组合」创建绑定时，可以选择较早导入的条目。

将组合关联到订阅使用的节点组，再从订阅编辑页预览。若未出现预期组合，请检查订阅类型、启用状态、有效期、流量和在线 IP 限制。

## FlyxMesh 客户端 {#flyxmesh}

下载 [Windows 或 macOS 版](https://github.com/iabap/flyxmesh/releases/tag/client-v1.3.9)、[Android 版](https://github.com/iabap/flyxmesh/releases/tag/android-v1.0.10)或 [iOS 版](https://github.com/iabap/flyxmesh/releases/tag/ios-v1.3.10)。需要规则集或链式代理时请选择支持相应内核的完整版。`https-only` 包仅含内置 HTTPS 内核。iOS 的 IPA 需要[重新签名](https://github.com/iabap/flyxmesh/blob/ios-v1.3.10/ios-client/README.md#打包-ipa-与全能签安装)。

在面板打开订阅详情，复制通用订阅链接，在 FlyxMesh 的「订阅」页粘贴并导入。需要 Mihomo 分流时，使用完整版并选择 Mihomo。导入同一份 FLYX 订阅时，客户端会按内核获取不同格式。

- 在 iOS v1.3.8 及以上版本中，点订阅名称展开自动同步、节点过滤和节点变化详情。列表收起时仍可手动同步。
- 如果过滤节点时提示某个出口依赖中转，请保留该中转，或把依赖它的出口一起过滤。
- 如果移动端提示已保留上次成功的订阅，可在网络恢复后重新同步。服务器明确返回访问被拒绝时，请先确认订阅仍然有效。
- 恢复桌面备份时，离线订阅的过滤设置只会应用到标识相同的已有订阅。重新导入同一文件可能生成新的标识，恢复后请检查过滤设置。

## 导入到客户端

点订阅打开详情，按客户端选择：**点客户端直接唤起 App 导入**，右侧按钮复制该格式的链接。也可以复制上面的通用链接，客户端按 UA 自动拿到对应格式。

| 客户端 | 格式 | 一键导入 | 链式代理 | 分流规则 |
|--------|------|----------|----------|----------|
| mihomo（Clash Verge Rev、Mihomo Party、FlClash 等） | Clash / Mihomo 配置 | `clash://` | ✓ | ✓（需 mihomo 内核） |
| sing-box（SFA / SFI / SFM） | sing-box 配置 | `sing-box://` | ✓ | ✓（需 1.12 及以上） |
| Shadowrocket | Clash 节点列表 | `shadowrocket://` | ✓（每个中转各生成一个“落地（经 中转）”节点） | ✓（下发完整配置） |
| Loon | Loon 节点 | `loon://` | ✗ | ✓（下发完整配置，复制链接导入） |
| Quantumult X | QX 节点 | `quantumult-x://` | ✗ | ✓（下发完整配置，复制链接导入） |
| Surge | Surge 配置 | `surge://` | ✓ | ✓ |
| Stash | Clash 配置 | `stash://` | ✓ | ✓（规则集用 YAML 格式） |
| 通用 | Base64 分享链接（v2rayN、NekoBox 等） | 仅复制 | ✗ | ✗ |

- 客户端不支持的协议会自动略过（完整列表见下表），例如 Loon 没有 TUIC，Quantumult X 没有 Hysteria2 / TUIC，Surge 没有 VLESS；VLESS Encryption 只在 Clash / Mihomo 和通用订阅里，WireGuard 只在 Clash / Mihomo、sing-box 和通用订阅里
- Loon 和 Quantumult X 的节点格式没有前置代理参数，订阅里的落地节点是直连
- 指定格式的链接：在订阅链接后加 `?format=clash`（或 `singbox`、`shadowrocket`、`loon`、`qx`、`surge`、`stash`、`base64`）

### 各格式不包含的协议

| 订阅格式 | 不包含 |
|----------|--------|
| Clash / Mihomo | NaïveProxy |
| Stash | XHTTP、Snell（v4–v6）、NaïveProxy |
| sing-box | XHTTP、VLESS Encryption；Snell 只给 1.14 及以上的客户端 |
| Shadowrocket | XHTTP、Snell（v4–v6）、NaïveProxy、WireGuard、VLESS Encryption |
| Loon | TUIC、gRPC、XHTTP、Snell、NaïveProxy、WireGuard、VLESS Encryption |
| Quantumult X | Hysteria2、TUIC、gRPC、XHTTP、ShadowTLS、Snell、NaïveProxy、WireGuard、VLESS Encryption |
| 通用 base64 | Snell、HTTP 代理 |
| Surge | VLESS、Reality、gRPC、XHTTP、NaïveProxy、WireGuard |

Snell 在 Surge、Clash / Mihomo 与 sing-box 1.14+ 的订阅里，原因见 [Snell 用哪个内核 - 客户端和出站](./kernels.md#客户端和出站)。

## 其他

- 点订阅可以导入到客户端、复制各种格式的链接、编辑、重置链接或删除
- 所有订阅都包含在 [备份](./backup.md) 的“内核与入站”里
