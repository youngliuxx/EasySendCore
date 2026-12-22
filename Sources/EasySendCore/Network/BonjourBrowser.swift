import Foundation
import Network
import os

/// Bonjour 局域网设备探测器 (NWBrowser)
/// 基于 Apple Network.framework 实现，监听局域网内其他 EasySend 节点
public final class BonjourBrowser: Sendable {
    private let logger = Logger(subsystem: "EasySend", category: "BonjourBrowser")
    private let browserQueue = DispatchQueue(label: "com.easysend.browser.queue")
    private let onDevicesUpdated: @Sendable ([PeerDevice], [String: NWEndpoint]) -> Void
    private let onStateChanged: (@Sendable (NWBrowser.State) -> Void)?

    private final class BrowserState: @unchecked Sendable {
        var browser: NWBrowser?
    }
    private let state = BrowserState()

    public init(
        onDevicesUpdated: @escaping @Sendable ([PeerDevice], [String: NWEndpoint]) -> Void,
        onStateChanged: (@Sendable (NWBrowser.State) -> Void)? = nil
    ) {
        self.onDevicesUpdated = onDevicesUpdated
        self.onStateChanged = onStateChanged
    }

    /// 生产网络参数构造工厂 (开启 includePeerToPeer 穿透 AP 隔离)
    public static func makeNetworkParameters() -> NWParameters {
        let params = NWParameters()
        params.includePeerToPeer = true // 关键：开启 AWDL 点对点发现
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    /// 开始在局域网内扫描 EasySend 节点
    public func startBrowsing(currentDeviceId: String) {
        stopBrowsing()

        let params = Self.makeNetworkParameters()

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: BonjourAdvertiser.serviceType,
            domain: nil
        )
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, changes in
            guard let self else { return }
            var discoveredMap: [String: PeerDevice] = [:]
            var endpointsMap: [String: NWEndpoint] = [:]
            var winningInterfacesMap: [String: String] = [:]

            for result in results {
                if let (peer, endpoint) = Self.parsePeer(
                    endpoint: result.endpoint,
                    metadata: result.metadata,
                    currentDeviceId: currentDeviceId
                ) {
                    let ifaceDesc = result.interfaces.map { NetworkDiagnostics.describeInterface($0) }.joined(separator: ",")
                    if discoveredMap[peer.id] == nil {
                        discoveredMap[peer.id] = peer
                        endpointsMap[peer.id] = endpoint
                        winningInterfacesMap[peer.id] = ifaceDesc.isEmpty ? "none" : ifaceDesc
                    } else {
                        // 暴露同一设备在多网卡（如 en0 + awdl0）同时被发现时的竞争情况
                        DiagnosticLogger.shared.info(
                            category: .discovery,
                            event: "browser.multi_interface_peer",
                            fields: [
                                ("peer", DiagnosticLogger.shortId(peer.id)),
                                ("type", peer.deviceType.rawValue),
                                ("keptIfaces", winningInterfacesMap[peer.id] ?? "none"),
                                ("ignoredIfaces", ifaceDesc.isEmpty ? "none" : ifaceDesc),
                                ("ignoredEp", NetworkDiagnostics.describeEndpoint(endpoint))
                            ]
                        )
                    }
                }
            }

            // 仅记录增量变更，避免无变化时刷屏
            for change in changes {
                switch change {
                case .added(let result):
                    let parsed = Self.parsePeer(endpoint: result.endpoint, metadata: result.metadata, currentDeviceId: currentDeviceId)
                    let ifaceDesc = result.interfaces.map { NetworkDiagnostics.describeInterface($0) }.joined(separator: ",")
                    DiagnosticLogger.shared.info(
                        category: .discovery,
                        event: "browser.added",
                        fields: [
                            ("peer", parsed.map { DiagnosticLogger.shortId($0.0.id) } ?? "self_or_invalid"),
                            ("type", parsed?.0.deviceType.rawValue ?? "none"),
                            ("ifaces", ifaceDesc.isEmpty ? "none" : ifaceDesc),
                            ("ep", NetworkDiagnostics.describeEndpoint(result.endpoint))
                        ]
                    )
                case .removed(let result):
                    let parsed = Self.parsePeer(endpoint: result.endpoint, metadata: result.metadata, currentDeviceId: currentDeviceId)
                    let ifaceDesc = result.interfaces.map { NetworkDiagnostics.describeInterface($0) }.joined(separator: ",")
                    DiagnosticLogger.shared.info(
                        category: .discovery,
                        event: "browser.removed",
                        fields: [
                            ("peer", parsed.map { DiagnosticLogger.shortId($0.0.id) } ?? "self_or_invalid"),
                            ("ifaces", ifaceDesc.isEmpty ? "none" : ifaceDesc),
                            ("ep", NetworkDiagnostics.describeEndpoint(result.endpoint))
                        ]
                    )
                case .changed(let oldResult, let newResult, let flags):
                    let parsed = Self.parsePeer(endpoint: newResult.endpoint, metadata: newResult.metadata, currentDeviceId: currentDeviceId)
                    let oldIfaces = oldResult.interfaces.map { NetworkDiagnostics.describeInterface($0) }.joined(separator: ",")
                    let newIfaces = newResult.interfaces.map { NetworkDiagnostics.describeInterface($0) }.joined(separator: ",")
                    DiagnosticLogger.shared.info(
                        category: .discovery,
                        event: "browser.changed",
                        fields: [
                            ("peer", parsed.map { DiagnosticLogger.shortId($0.0.id) } ?? "self_or_invalid"),
                            ("flags", "\(flags.rawValue)"),
                            ("oldIfaces", oldIfaces.isEmpty ? "none" : oldIfaces),
                            ("newIfaces", newIfaces.isEmpty ? "none" : newIfaces),
                            ("ep", NetworkDiagnostics.describeEndpoint(newResult.endpoint))
                        ]
                    )
                case .identical:
                    break
                @unknown default:
                    break
                }
            }

            let sortedDevices = discoveredMap.values.sorted { $0.name < $1.name }
            self.logger.debug("发现局域网在线节点数量: \(sortedDevices.count)")
            self.onDevicesUpdated(sortedDevices, endpointsMap)
        }

        browser.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            self.onStateChanged?(newState)
            switch newState {
            case .ready:
                self.logger.info("Bonjour 浏览器就绪，正在探测局域网设备...")
                DiagnosticLogger.shared.info(category: .discovery, event: "browser.ready")
            case .waiting(let error):
                self.logger.warning("Bonjour 扫描等待网络路径恢复: \(error.localizedDescription)")
                DiagnosticLogger.shared.warning(
                    category: .discovery,
                    event: "browser.waiting",
                    fields: [("err", error.localizedDescription)]
                )
            case .failed(let error):
                self.logger.error("Bonjour 扫描异常: \(error.localizedDescription)")
                DiagnosticLogger.shared.error(
                    category: .discovery,
                    event: "browser.failed",
                    fields: [("err", error.localizedDescription)]
                )
            default:
                break
            }
        }

        state.browser = browser
        DiagnosticLogger.shared.info(
            category: .discovery,
            event: "browser.start",
            fields: [("p2p", "true"), ("prohibited", "cellular"), ("self", DiagnosticLogger.shortId(currentDeviceId))]
        )
        browser.start(queue: browserQueue)
    }

    /// 停止扫描
    public func stopBrowsing() {
        if state.browser != nil {
            DiagnosticLogger.shared.info(category: .discovery, event: "browser.stop")
        }
        state.browser?.cancel()
        state.browser = nil
    }

    /// 从单个浏览结果中提取对端设备信息与端点（支持 TXT 与 Endpoint 兜底双重解析）
    public static func parsePeer(
        endpoint: NWEndpoint,
        metadata: NWBrowser.Result.Metadata,
        currentDeviceId: String
    ) -> (PeerDevice, NWEndpoint)? {
        var deviceId = ""
        var deviceName = ""
        var rawType: String?

        // 1. 优先尝试从 TXTRecord 元数据解析
        if case .bonjour(let txtRecord) = metadata {
            let dict = txtRecord.dictionary
            deviceId = dict["id"] ?? txtRecord["id"] ?? ""
            deviceName = dict["name"] ?? txtRecord["name"] ?? ""
            rawType = dict["type"] ?? txtRecord["type"]
        }

        // 2. 兜底解析：若 TXTRecord 缺失或尚未就绪，从 endpoint service 实例名解构 "deviceName@deviceId"
        if deviceId.isEmpty || deviceName.isEmpty {
            if case .service(let instanceName, _, _, _) = endpoint {
                let unescapedName = instanceName
                    .replacingOccurrences(of: "\\032", with: " ")
                    .replacingOccurrences(of: "\\", with: "")

                let parts = unescapedName.components(separatedBy: "@")
                if parts.count >= 2 {
                    if deviceName.isEmpty {
                        deviceName = parts[0]
                    }
                    if deviceId.isEmpty {
                        deviceId = parts.dropFirst().joined(separator: "@")
                    }
                } else if !unescapedName.isEmpty {
                    if deviceName.isEmpty { deviceName = unescapedName }
                    if deviceId.isEmpty { deviceId = unescapedName }
                }
            }
        }

        // 排除本机自身或无效 ID
        guard !deviceId.isEmpty, deviceId != currentDeviceId else {
            return nil
        }

        if deviceName.isEmpty {
            deviceName = "未知设备"
        }

        let devType = inferDeviceType(name: deviceName, rawType: rawType)
        let peer = PeerDevice(id: deviceId, name: deviceName, deviceType: devType, isOnline: true)
        return (peer, endpoint)
    }

    /// 启发式推断设备类型
    private static func inferDeviceType(name: String, rawType: String?) -> PeerDevice.DeviceType {
        if let rawType, let type = PeerDevice.DeviceType(rawValue: rawType) {
            return type
        }
        let lower = name.lowercased()
        if lower.contains("mac") || lower.contains("macbook") || lower.contains("imac") {
            return .mac
        } else if lower.contains("ipad") {
            return .ipad
        } else if lower.contains("iphone") {
            return .iphone
        }
        return .unknown
    }

    deinit {
        stopBrowsing()
    }
}
