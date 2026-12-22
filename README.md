# EasySendCore

[English](#english) · [简体中文](#简体中文)

## English

**EasySendCore** is a headless Swift Package that powers local-first LAN file transfer and real-time collaboration across Apple platforms (**macOS**, **iOS**, and **iPadOS**).

Built with **zero third-party dependencies** on Apple native frameworks (`Network`, `CryptoKit`, `Security`, `Combine`, `Foundation`) and full Swift 5.10 `StrictConcurrency` support.

### Preview

<table>
  <tr>
    <td align="center">
      <img src="docs/images/preview-iphone-devices.jpg" width="260" alt="EasySend on iPhone — Local-First Transfer" /><br />
      <sub><b>iPhone</b> · Instant LAN Transfer</sub>
    </td>
    <td align="center">
      <img src="docs/images/preview-iphone-pairing.jpg" width="260" alt="EasySend on iPhone — Six-Digit Trusted Pairing" /><br />
      <sub><b>iPhone</b> · 6-Digit Trusted Pairing</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="docs/images/preview-ipad.jpg" width="420" alt="EasySend on iPad — All Your Devices in One Clean View" /><br />
      <sub><b>iPad</b> · Unified Multi-Device View</sub>
    </td>
    <td align="center">
      <img src="docs/images/preview-macos.jpg" width="420" alt="EasySend on macOS — Drag from Finder, Lands on iPhone" /><br />
      <sub><b>macOS</b> · Drag from Finder to iPhone/iPad</sub>
    </td>
  </tr>
</table>

### Download EasySend Apps

Official apps built on EasySendCore for zero-config LAN discovery, fast file/photo transfers, and real-time sync between Mac, iPhone, and iPad:

- **iOS / iPadOS**: [Download EasySend on the App Store](https://apps.apple.com/us/app/easysend-lan-file-transfer/id6848445462) (iOS 17.0+ / iPadOS 17.0+)
- **macOS**: [Download EasySend.dmg (v1.1.0)](https://github.com/youngliuxx/EasySendCore/releases/download/1.1.0/EasySend.dmg) (macOS 12.0+, Developer ID signed; all builds in [GitHub Releases](https://github.com/youngliuxx/EasySendCore/releases))

### Highlights

- **Zero-Config Discovery & Pairing**: Bonjour (`_easysend._tcp`) + AWDL peer discovery with 6-digit trusted pairing and authorization persistence.
- **Streaming Large-File Pipeline**: 256 KB chunked streaming transfer over the binary `ESND` framing protocol with SHA-256 verification and atomic `.tmp` writes.
- **Real-Time CRDT Sync**: Decentralized `CRDTEngine` for conflict-free collaborative text/Live Board synchronization.
- **Open-Core Architecture**: Headless, UI-free package (`ProCapabilityProviding` protocol + `CommunityProProvider`) licensed under **GPL-3.0**.

### Requirements & Quick Start

- macOS 12.0+ / iOS 17.0+ / iPadOS 17.0+ / Swift 5.10+

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/youngliuxx/EasySendCore.git", from: "1.0.0")
]
```

```bash
swift build
swift test
```

---

## 简体中文

**EasySendCore** 是跨 Apple 平台（macOS / iOS / iPadOS）局域网直发与实时协同应用的**无 UI 纯逻辑核心引擎（Headless Swift Package）**。

零第三方依赖，基于 Apple 原生框架（`Network`、`CryptoKit`、`Security`、`Combine`、`Foundation`）构建，完整启用 Swift 5.10 `StrictConcurrency`。

> 应用界面预览见上方 [Preview](#preview)。

### 客户端下载

基于 EasySendCore 构建的官方应用 **EasySend** 现已提供双端下载，支持同一局域网下 macOS、iPhone 与 iPad 之间免配置自动发现、高速直传大文件/图片及实时协同：

- **iOS / iPadOS**：[前往 App Store 下载 EasySend](https://apps.apple.com/us/app/easysend-lan-file-transfer/id6848445462)（iOS 17.0+ / iPadOS 17.0+）
- **macOS**：[直接下载 EasySend.dmg（v1.1.0）](https://github.com/youngliuxx/EasySendCore/releases/download/1.1.0/EasySend.dmg)（macOS 12.0+，Developer ID 签名；历史版本见 [GitHub Releases](https://github.com/youngliuxx/EasySendCore/releases)）

### 核心模块

| 模块目录 | 职责说明 |
| :--- | :--- |
| `Models/` | 跨端纯值类型领域实体（`PeerDevice`、`AuthorizedDevice`、`ChatMessage`、`ChatConversation`、`EasySendNotifications`） |
| `Protocol/` | `ESND` 二进制协议帧编解码（`EasyFrame`、`EasyFrameCodec`，处理粘包与半包） |
| `Network/` | 基于 `NWListener` / `NWBrowser` (`_easysend._tcp` + AWDL) 的局域网自发现、配对握手与通信中枢（`DeviceDiscoveryService`） |
| `Transfer/` | 256KB 流式大文件传输管道（`FileTransferPipeline`、`ChunkReader`、`ChunkWriter`，支持 SHA-256 校验与 `.tmp` 原子落盘） |
| `SyncEngine/` | 去中心化 CRDT 实时文案协同引擎（`CRDTEngine`、`DocumentState`、`OperationDelta`） |
| `Storage/` | 授权设备管理、会话 JSON 持久化、2.0GB LRU 清理与设备 ID 存储 |
| `Commercial/` | Open-Core 能力抽象（`ProCapabilityProviding` 协议、错误域与 `CommunityProProvider` 社区版实现，不包含任何闭源支付实现） |
| `Services/` | 触觉反馈、双语本地化管理与配对限流器 |

### 平台要求

- macOS 12.0+
- iOS 17.0+ / iPadOS 17.0+
- Swift 5.10+

### Swift Package Manager 集成

#### 在 `Package.swift` 中引入

```swift
dependencies: [
    .package(url: "https://github.com/youngliuxx/EasySendCore.git", from: "1.0.0")
]
```

并在目标 `dependencies` 中添加：

```swift
.product(name: "EasySendCore", package: "EasySendCore")
```

#### 在 XcodeGen `project.yml` 中引入

```yaml
packages:
  EasySendCore:
    url: https://github.com/youngliuxx/EasySendCore.git
    from: 1.0.0
```

### 运行测试

```bash
swift build
swift test
```

### 版本发布

使用内置发布脚本执行全量单元测试、同步 `EasySendCore.version`、创建语义化 Tag 并推送至远端：

```bash
bash scripts/release.sh 1.0.1
```

### 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 开源，详见 [LICENSE](LICENSE)。
