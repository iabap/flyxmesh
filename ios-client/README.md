# FlyxMesh iOS

FlyxMesh 的 SwiftUI 客户端，支持 iOS 17 及以上版本。可在「概览」或「更多」切换四种内核。

| 内核 | 订阅与节点 | 真机接入方式 |
| --- | --- | --- |
| 内置 HTTPS | FLYX HTTPS 节点及手动 HTTPS 代理 | 系统 HTTP/HTTPS 代理 |
| Mihomo v1.19.34 | Clash 订阅，支持 Snell、AnyTLS、VLESS 等 | 系统 HTTP/HTTPS 代理 |
| sing-box v1.14.7 | sing-box 订阅及兼容的多协议节点 | 全量 IP 流量经 TUN 接入 |
| Xray v26.11.9 | Base64 和分享链接订阅，支持 VLESS、VMess、Trojan 等 | 系统 HTTP/HTTPS 代理，另提供本地 SOCKS 端口 |

节点列表、策略组和多节点对比随内核切换。运行中的 Mihomo 和 sing-box 可通过隧道内控制器直接测速，其他节点可使用独立的诊断代理进行延迟、带宽和可用性测试。

主屏幕小组件可查看连接状态、当前节点、内核和模式，并快速连接或断开。中号小组件还会在系统刷新时读取最近的上下行速率和订阅剩余流量。锁定屏幕提供圆形状态和矩形节点摘要。安装后请先在 App 中完成首次 VPN 连接，再使用小组件开关。iOS 17 至 26 上，小组件会同时打开 App。

## 构建

在仓库根目录运行。需要装有 iOS SDK 的 Xcode 和 Python 3。

```sh
(cd ios-client/Packages/FlyxMeshKit && swift test)
python3 ios-client/scripts/generate-xcodeproj.py
open ios-client/FlyxMesh.xcodeproj
```

生成器从桌面品牌 SVG 重新生成应用图标，并根据 Swift 源文件更新项目。新增文件后重新运行生成器。

## 模拟器

在 Xcode 选择 `FlyxMesh` scheme 和 iOS 模拟器，按 **⌘R**。在「概览」点击「连接代理」，应用内的 HTTP 代理会监听 `127.0.0.1`。当默认端口被占用时会选用可用端口，实际地址可从「运行详情」复制。模拟器使用本地代理模式，应用内检测与流量统计可直接使用。模拟器的小组件开关通过 `flyxmesh://toggle` 打开 App 并切换本地代理。系统 VPN 和按需连接需要真机。

仅编译、不启动模拟器的验证命令如下。将目标 ID 换成当前机器上对应的模拟器 ID。

```sh
xcodebuild -project ios-client/FlyxMesh.xcodeproj -scheme FlyxMesh \
  -destination 'platform=iOS Simulator,id=689AA84E-AD71-472C-94D5-30824D9DD258' \
  -derivedDataPath ios-client/.derivedData CODE_SIGNING_ALLOWED=NO build
```

产物是 `ios-client/.derivedData/Build/Products/Debug-iphonesimulator/FlyxMesh.app`，其中嵌入了 `PlugIns/FlyxMeshTunnel.appex` 和 `PlugIns/FlyxMeshWidget.appex`。

## 真机签名

1. 用有相应权限的 Apple Developer Team 注册 `io.flyxmesh.ios`、`io.flyxmesh.ios.tunnel` 和 `io.flyxmesh.ios.widget`，创建 App Group `group.io.flyxmesh.ios`，并把三个 App ID 加入同一个组。
2. 在 Xcode 的 **Signing & Capabilities** 中为 `FlyxMesh`、`FlyxMeshTunnel` 和 `FlyxMeshWidget` 选择同一个 Team ID。为三个目标启用 **App Groups** 和 **Network Extensions → Packet Tunnel**，确保 provisioning profile 包含对应 entitlement。
3. 选择真机并运行 `FlyxMesh`。首次连接时批准系统的 VPN 配置提示。需要自动连接时，在「更多」启用「按需 VPN」。手动断开会同时关闭按需连接。

若这些标识已被占用，可在项目生成器中更换三个 Bundle ID，并在三个 entitlements 中填写同一个新 App Group。主应用和小组件会在运行时从主应用的 `PlugIns` 识别隧道 Bundle ID，并读取签名配置中的 App Group。

## 打包 IPA 与全能签安装

在仓库根目录运行以下命令。完整版会复用本地 `FlyxCore.xcframework`，缺失时调用 `scripts/build-flyxcore.sh` 构建。可用 `--skip-core-build` 要求使用现有 FlyxCore（旧参数 `--skip-libbox-build` 也可用），用 `--output-dir` 指定输出路径（默认 `ios-client/dist`）。

```sh
bash ios-client/scripts/build-ipa.sh --version v1.1.0 --build-number 1
bash ios-client/scripts/build-ipa.sh --version v1.1.0 --https-only
```

GitHub Releases 中 `ios-v*` 版本提供完整版 `FlyxMesh-ios-vX.Y.Z.ipa`、内置 HTTPS 版 `FlyxMesh-ios-vX.Y.Z-https-only.ipa` 和 `SHA256SUMS.txt`。两个 IPA 都是 iOS 17 及以上 arm64 真机的未签名包。下载后可在文件所在目录运行 `shasum -a 256 -c SHA256SUMS.txt`。

- **全能签 / ESign / GBox / Sideloadly**：导入 IPA，保留 `FlyxMeshTunnel.appex` 和 `FlyxMeshWidget.appex`，按签名工具的设置为主应用及两个扩展签名并安装。三个目标都需要 `packet-tunnel-provider` entitlement 和同一个获授权的 App Group。签名工具改写标识后，FlyxMesh 会读取已嵌入的隧道 Bundle ID，并优先尝试描述文件里的 App Group，再尝试 `group.<主应用 Bundle ID>` 和默认组。首次连接时批准系统 VPN 提示。证书和描述文件需支持上述权限。
- **TrollStore**：在受支持的 iOS 17.0 设备上，解压 IPA，用下列命令写入三个目标的权限。将 `Payload` 目录重新压缩成 IPA，再从「文件」分享给 TrollStore 安装。[TrollStore 安装及权限说明](https://github.com/opa334/TrollStore#features)

  ```sh
  ldid -Sios-client/App/FlyxMesh.entitlements Payload/FlyxMesh.app/FlyxMesh
  ldid -Sios-client/TunnelExtension/FlyxMeshTunnel.entitlements Payload/FlyxMesh.app/PlugIns/FlyxMeshTunnel.appex/FlyxMeshTunnel
  ldid -Sios-client/WidgetExtension/FlyxMeshWidget.entitlements Payload/FlyxMesh.app/PlugIns/FlyxMeshWidget.appex/FlyxMeshWidget
  zip -r -y -9 FlyxMesh-TrollStore.ipa Payload
  ```

## 从桌面迁移

在桌面 FlyxMesh 导出 `flyxmesh-backup` v1 JSON，用 AirDrop 或「文件」传到 iPhone，然后在「订阅 → 备份与维护」导入。包含凭据的备份可迁移手动节点和在线订阅地址，导入后会拉取订阅节点。备份中的凭据为明文。离线订阅请在「离线导入」重新选择原始文件。备份会保留兼容的桌面内核偏好。

也可使用 `flyxmesh://import?url=...` 打开「订阅」并预填已做 URL 编码的订阅地址。

## 构建 FlyxCore

使用 macOS、完整 Xcode、Git、Python 3 以及 Go 1.27 或更新版本。

```sh
bash ios-client/scripts/build-flyxcore.sh
```

脚本构建 iOS 真机和 iOS Simulator 切片，输出到 `ios-client/Packages/FlyxMeshKit/FlyxCore.xcframework`。Swift 包会优先使用该框架。已打开 Xcode 项目时，重新打开项目以刷新包图。完整版包含 Mihomo、sing-box 和 Xray 的隧道及独立诊断运行时。
