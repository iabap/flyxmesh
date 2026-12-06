# FlyxMesh iOS

FlyxMesh 的 SwiftUI 客户端，支持 iOS 17 及以上版本。内置 HTTPS 内核可使用 FLYX 订阅和手动代理。集成 Libbox 后可通过 sing-box 使用 Clash、sing-box 和多协议分享节点。

## 构建

在仓库根目录运行。需要装有 iOS SDK 的 Xcode 和 Python 3。

```sh
(cd ios-client/Packages/FlyxMeshKit && swift test)
python3 ios-client/scripts/generate-xcodeproj.py
open ios-client/FlyxMesh.xcodeproj
```

生成器从桌面品牌 SVG 重新生成应用图标，并根据 Swift 源文件更新项目。新增文件后重新运行生成器。

## 模拟器

在 Xcode 选择 `FlyxMesh` scheme 和 iOS 模拟器，按 **⌘R**。在「概览」点击「连接代理」，应用内的 HTTP 代理会监听 `127.0.0.1`。当默认端口被占用时会选用可用端口，实际地址可从「运行详情」复制。模拟器使用本地代理模式，应用内检测与流量统计可直接使用。系统 VPN 和按需连接需要真机。

仅编译、不启动模拟器的验证命令如下。将目标 ID 换成当前机器上对应的模拟器 ID。

```sh
xcodebuild -project ios-client/FlyxMesh.xcodeproj -scheme FlyxMesh \
  -destination 'platform=iOS Simulator,id=086DBBF8-CDDA-4B95-8AD3-D02496DA393F' \
  -derivedDataPath ios-client/.derivedData CODE_SIGNING_ALLOWED=NO build
```

产物是 `ios-client/.derivedData/Build/Products/Debug-iphonesimulator/FlyxMesh.app`，其中 `PlugIns/FlyxMeshTunnel.appex` 是已嵌入的隧道扩展。

## 真机签名

1. 用有相应权限的 Apple Developer Team 注册 `io.flyxmesh.ios` 和 `io.flyxmesh.ios.tunnel`，创建 App Group `group.io.flyxmesh.ios`，并把两个 App ID 加入同一个组。
2. 在 Xcode 的 **Signing & Capabilities** 中为 `FlyxMesh` 与 `FlyxMeshTunnel` 选择同一个 Team ID。为两个目标启用 **App Groups** 和 **Network Extensions → Packet Tunnel**，确保 provisioning profile 包含对应 entitlement。
3. 选择真机并运行 `FlyxMesh`。首次连接时批准系统的 VPN 配置提示。需要自动连接时，在「更多」启用「按需 VPN」。手动断开会同时关闭按需连接。

若这些标识已被占用，可在项目生成器中更换两个 Bundle ID，并在两个 entitlements 中填写同一个新 App Group。应用会在运行时识别扩展 Bundle ID 和签名配置中的 App Group。内置 HTTPS 通过系统 HTTP/HTTPS 代理处理支持代理设置的流量。sing-box 提供 TUN 路由。

## 打包 IPA 与全能签安装

在仓库根目录运行以下命令。完整版会复用本地 Libbox，缺失时用 Go 1.25 或更新版本构建 sing-box v1.14.7。可用 `--skip-libbox-build` 要求使用现有框架，用 `--output-dir` 指定输出路径（默认 `ios-client/dist`）。

```sh
bash ios-client/scripts/build-ipa.sh --version v1.0.0 --build-number 1
bash ios-client/scripts/build-ipa.sh --version v1.0.0 --https-only
```

GitHub Releases 中 `ios-v*` 版本提供完整版 `FlyxMesh-ios-vX.Y.Z.ipa`、内置 HTTPS 版 `FlyxMesh-ios-vX.Y.Z-https-only.ipa` 和 `SHA256SUMS.txt`。两个 IPA 都是 iOS 17 及以上 arm64 真机的未签名包。下载后可在文件所在目录运行 `shasum -a 256 -c SHA256SUMS.txt`。

- **全能签 / ESign / GBox / Sideloadly**：导入 IPA，保留 `FlyxMeshTunnel.appex`，按签名工具的设置为主应用和扩展签名并安装。两个目标都需要 `packet-tunnel-provider` entitlement 和同一个获授权的 App Group。签名工具改写标识后，FlyxMesh 会读取已嵌入的隧道 Bundle ID，并优先尝试描述文件里的 App Group，再尝试 `group.<主应用 Bundle ID>` 和默认组。首次连接时批准系统 VPN 提示。证书和描述文件需支持上述权限。
- **TrollStore**：在受支持的 iOS 17.0 设备上，解压 IPA，用下列命令写入两个目标的权限。将 `Payload` 目录重新压缩成 IPA，再从「文件」分享给 TrollStore 安装。[TrollStore 安装及权限说明](https://github.com/opa334/TrollStore#features)

  ```sh
  ldid -Sios-client/App/FlyxMesh.entitlements Payload/FlyxMesh.app/FlyxMesh
  ldid -Sios-client/TunnelExtension/FlyxMeshTunnel.entitlements Payload/FlyxMesh.app/PlugIns/FlyxMeshTunnel.appex/FlyxMeshTunnel
  zip -r -y -9 FlyxMesh-TrollStore.ipa Payload
  ```

## 从桌面迁移

在桌面 FlyxMesh 导出 `flyxmesh-backup` v1 JSON，用 AirDrop 或「文件」传到 iPhone，然后在「订阅 → 备份与维护」导入。包含凭据的备份可迁移手动节点和在线订阅地址，导入后会拉取订阅节点。备份中的凭据为明文。离线订阅请在「离线导入」重新选择原始文件。桌面的 mihomo/xray 内核偏好在 iOS 中映射为 sing-box。

也可使用 `flyxmesh://import?url=...` 打开「订阅」并预填已做 URL 编码的订阅地址。

## 可选 Libbox

使用 macOS、完整 Xcode、Git、Python 3 和支持 sing-box v1.14.7 的 Go 工具链运行以下命令。

```sh
ios-client/scripts/build-libbox.sh
```

脚本构建 iOS 和 iOS Simulator 切片，输出到 `ios-client/Packages/FlyxMeshKit/Libbox.xcframework`。重新构建时 Swift 包会自动识别该文件。若已打开项目，重新打开 Xcode 项目以刷新包图。真机可在「概览」或「更多」切换 sing-box。使用多协议节点进行完整的延迟、带宽和对比检测也需要 Libbox。应用仍可导入与管理各类订阅，并对内置内核支持的节点执行检测。
