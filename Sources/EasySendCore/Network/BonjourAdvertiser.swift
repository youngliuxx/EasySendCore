import Foundation
import Network
import os

/// Bonjour 局域网服务广播器 (NWListener)
/// 基于 Apple Network.framework 实现，强制开启 AWDL 点对点直连支持
public final class BonjourAdvertiser: Sendable {
    private let logger = Logger(subsystem: "EasySend", category: "BonjourAdvertiser")
    public static let serviceType = "_easysend._tcp"

    private let listenerQueue = DispatchQueue(label: "com.easysend.advertiser.queue")
    private let onNewConnection: (@Sendable (NWConnection) -> Void)?
    private let onStateChanged: (@Sendable (NWListener.State) -> Void)?

    private final class StateBox: @unchecked Sendable {
        var listener: NWListener?
    }
    private let state = StateBox()

    public init(
        onNewConnection: (@Sendable (NWConnection) -> Void)? = nil,
        onStateChanged: (@Sendable (NWListener.State) -> Void)? = nil
    ) {
        self.onNewConnection = onNewConnection
        self.onStateChanged = onStateChanged
    }

    /// 生产网络参数构造工厂 (开启 includePeerToPeer 防 AP 隔离)
    public static func makeNetworkParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true // 关键：开启 AWDL 点对点硬件直连通道
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    /// 开始广播自身节点
    public func startAdvertising(deviceId: String, deviceName: String, deviceType: String) throws {
        stopAdvertising()

        let params = Self.makeNetworkParameters()
        let listener = try NWListener(using: params)

        // 安全防范：RFC 6763 规定 DNS-SD 实例名单 label 长度上限为 63 字节
        // 实例名采用 safeName，完整信息通过 TXTRecord 携带
        let safeDeviceName = String(deviceName.prefix(20))
        let shortId = String(deviceId.prefix(8))
        let instanceName = "\(safeDeviceName)@\(shortId)"

        listener.service = NWListener.Service(
            name: instanceName,
            type: Self.serviceType,
            domain: nil,
            txtRecord: NWTXTRecord([
                "id": deviceId,
                "name": deviceName,
                "type": deviceType
            ])
        )

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.onStateChanged?(state)
            switch state {
            case .ready:
                if let port = listener.port {
                    self.logger.info("Bonjour 广播就绪，端口: \(port.rawValue)")
                    DiagnosticLogger.shared.info(
                        category: .discovery,
                        event: "adv.ready",
                        fields: [("port", "\(port.rawValue)")]
                    )
                }
            case .waiting(let error):
                self.logger.warning("Bonjour 广播等待网络路径恢复: \(error.localizedDescription)")
                DiagnosticLogger.shared.warning(
                    category: .discovery,
                    event: "adv.waiting",
                    fields: [("err", error.localizedDescription)]
                )
            case .failed(let error):
                self.logger.error("Bonjour 广播失败: \(error.localizedDescription)")
                DiagnosticLogger.shared.error(
                    category: .discovery,
                    event: "adv.failed",
                    fields: [("err", error.localizedDescription)]
                )
            case .cancelled:
                self.logger.info("Bonjour 广播已注销")
                DiagnosticLogger.shared.info(category: .discovery, event: "adv.cancelled")
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] incomingConnection in
            guard let self else { return }
            let snap = ConnectionLinkSnapshot(path: incomingConnection.currentPath)
            DiagnosticLogger.shared.info(
                category: .discovery,
                event: "adv.incoming_conn",
                fields: [
                    ("endpoint", NetworkDiagnostics.describeEndpoint(incomingConnection.endpoint)),
                    ("medium", snap.medium.rawValue),
                    ("iface", "\(snap.primaryInterfaceName)(\(snap.primaryInterfaceType))")
                ]
            )
            self.logger.info("收到局域网对端接入连接")
            self.onNewConnection?(incomingConnection)
        }

        state.listener = listener
        DiagnosticLogger.shared.info(
            category: .discovery,
            event: "adv.start",
            fields: [
                ("instance", instanceName),
                ("service", Self.serviceType),
                ("p2p", "true"),
                ("prohibited", "cellular")
            ]
        )
        listener.start(queue: listenerQueue)
    }

    /// 停止广播
    public func stopAdvertising() {
        if state.listener != nil {
            DiagnosticLogger.shared.info(category: .discovery, event: "adv.stop")
        }
        state.listener?.cancel()
        state.listener = nil
    }

    deinit {
        stopAdvertising()
    }
}
