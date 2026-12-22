import Foundation
import Network

/// 物理传输通道/介质归类
public enum TransportMedium: String, Sendable, Equatable {
    /// Apple 无线点对点直连 (awdl0 / llw0：BLE 发现唤醒 + Wi-Fi P2P 直连，AirDrop 同款)
    case awdlP2P = "awdl_p2p"
    /// 基础设施 Wi-Fi (en0 / en1：经由路由器 / AP 转发)
    case wifiInfra = "wifi_infra"
    /// 蓝牙共享 / 其他受限或非标准接口
    case bluetoothOrOther = "bluetooth_or_other"
    /// 有线以太网 / USB 网络
    case wiredEthernet = "wired_ethernet"
    /// VPN / 隧道 / 虚拟网桥
    case vpnTunnel = "vpn_tunnel"
    /// 蜂窝移动网络
    case cellular = "cellular"
    /// 本地回环
    case loopback = "loopback"
    /// 未知介质
    case unknown = "unknown"

    public var displayName: String {
        switch self {
        case .awdlP2P: return "AWDL P2P (直连)"
        case .wifiInfra: return "Wi-Fi (路由器)"
        case .bluetoothOrOther: return "蓝牙/受限链路"
        case .wiredEthernet: return "有线以太网"
        case .vpnTunnel: return "VPN 隧道"
        case .cellular: return "蜂窝网络"
        case .loopback: return "本地回环"
        case .unknown: return "未知"
        }
    }
}

/// 网络链路快照（用于日志与诊断面板展示）
public struct ConnectionLinkSnapshot: Sendable, Equatable {
    public let medium: TransportMedium
    public let primaryInterfaceName: String
    public let primaryInterfaceType: String
    public let availableInterfaces: [String]
    public let localEndpoint: String
    public let remoteEndpoint: String
    public let gateways: [String]
    public let status: String
    public let isExpensive: Bool
    public let isConstrained: Bool
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool

    public static let empty = ConnectionLinkSnapshot(
        medium: .unknown,
        primaryInterfaceName: "none",
        primaryInterfaceType: "unknown",
        availableInterfaces: [],
        localEndpoint: "none",
        remoteEndpoint: "none",
        gateways: [],
        status: "unknown",
        isExpensive: false,
        isConstrained: false,
        supportsIPv4: false,
        supportsIPv6: false
    )

    public init(
        medium: TransportMedium,
        primaryInterfaceName: String,
        primaryInterfaceType: String,
        availableInterfaces: [String],
        localEndpoint: String,
        remoteEndpoint: String,
        gateways: [String],
        status: String,
        isExpensive: Bool,
        isConstrained: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool
    ) {
        self.medium = medium
        self.primaryInterfaceName = primaryInterfaceName
        self.primaryInterfaceType = primaryInterfaceType
        self.availableInterfaces = availableInterfaces
        self.localEndpoint = localEndpoint
        self.remoteEndpoint = remoteEndpoint
        self.gateways = gateways
        self.status = status
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }

    public init(path: NWPath?) {
        guard let path else {
            self = .empty
            return
        }

        let statusStr: String
        switch path.status {
        case .satisfied: statusStr = "satisfied"
        case .unsatisfied: statusStr = "unsatisfied"
        case .requiresConnection: statusStr = "requiresConnection"
        @unknown default: statusStr = "unknown"
        }

        let interfaces = path.availableInterfaces
        // 优先挑选与 usesInterfaceType 匹配且最具传输代表性的主接口
        let primary: NWInterface? = interfaces.first(where: { iface in
            path.usesInterfaceType(iface.type)
        }) ?? interfaces.first

        let ifaceName = primary?.name ?? "none"
        let ifaceTypeStr = primary.map { NetworkDiagnostics.interfaceTypeName($0.type) } ?? "unknown"
        let classifiedMedium: TransportMedium
        if let primary {
            classifiedMedium = NetworkDiagnostics.classify(
                interfaceName: primary.name,
                interfaceType: primary.type,
                isConstrained: path.isConstrained
            )
        } else {
            classifiedMedium = .unknown
        }

        self.init(
            medium: classifiedMedium,
            primaryInterfaceName: ifaceName,
            primaryInterfaceType: ifaceTypeStr,
            availableInterfaces: interfaces.map { NetworkDiagnostics.describeInterface($0) },
            localEndpoint: NetworkDiagnostics.describeEndpoint(path.localEndpoint),
            remoteEndpoint: NetworkDiagnostics.describeEndpoint(path.remoteEndpoint),
            gateways: path.gateways.map { NetworkDiagnostics.describeEndpoint($0) },
            status: statusStr,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6
        )
    }

    public func toLogFields() -> [(String, String)] {
        var fields: [(String, String)] = [
            ("medium", medium.rawValue),
            ("iface", "\(primaryInterfaceName)(\(primaryInterfaceType))"),
            ("status", status),
            ("local", localEndpoint),
            ("remote", remoteEndpoint),
            ("ipv4", "\(supportsIPv4)"),
            ("ipv6", "\(supportsIPv6)"),
            ("expensive", "\(isExpensive)"),
            ("constrained", "\(isConstrained)")
        ]
        if !availableInterfaces.isEmpty {
            fields.append(("availIfaces", availableInterfaces.joined(separator: ",")))
        }
        if !gateways.isEmpty {
            fields.append(("gateways", gateways.joined(separator: ",")))
        }
        return fields
    }

    public var shortSummary: String {
        "\(medium.rawValue) iface=\(primaryInterfaceName) remote=\(remoteEndpoint)"
    }
}

/// NWConnection 建连报告摘要（DNS/mDNS 解析、代理、候选端点与 TCP 握手 RTT）
public struct EstablishmentSummary: Sendable, Equatable {
    public let durationMs: Double
    public let previousAttempts: Int
    public let usedProxy: Bool
    public let proxyConfigured: Bool
    public let resolutionCount: Int
    public let resolutionSource: String
    public let resolutionMs: Double
    public let endpointCount: Int
    public let preferredEndpoint: String
    public let successfulEndpoint: String
    public let tcpHandshakeMs: Double
    public let tcpHandshakeRttMs: Double

    public init(report: NWConnection.EstablishmentReport) {
        self.durationMs = report.duration * 1000.0
        self.previousAttempts = report.previousAttemptCount
        self.usedProxy = report.usedProxy
        self.proxyConfigured = report.proxyConfigured
        self.resolutionCount = report.resolutions.count

        if let res = report.resolutions.last {
            self.resolutionSource = String(describing: res.source)
            self.resolutionMs = res.duration * 1000.0
            self.endpointCount = res.endpointCount
            self.preferredEndpoint = NetworkDiagnostics.describeEndpoint(res.preferredEndpoint)
            self.successfulEndpoint = NetworkDiagnostics.describeEndpoint(res.successfulEndpoint)
        } else {
            self.resolutionSource = "none"
            self.resolutionMs = 0
            self.endpointCount = 0
            self.preferredEndpoint = "none"
            self.successfulEndpoint = "none"
        }

        if let tcpHandshake = report.handshakes.first(where: { $0.definition.name.lowercased().contains("tcp") })
            ?? report.handshakes.first {
            self.tcpHandshakeMs = tcpHandshake.handshakeDuration * 1000.0
            self.tcpHandshakeRttMs = tcpHandshake.handshakeRTT * 1000.0
        } else {
            self.tcpHandshakeMs = 0
            self.tcpHandshakeRttMs = 0
        }
    }

    public func toLogFields() -> [(String, String)] {
        [
            ("durMs", String(format: "%.1f", durationMs)),
            ("attempts", "\(previousAttempts)"),
            ("proxy", "\(usedProxy)"),
            ("proxyCfg", "\(proxyConfigured)"),
            ("resCount", "\(resolutionCount)"),
            ("resSrc", resolutionSource),
            ("resMs", String(format: "%.1f", resolutionMs)),
            ("epCount", "\(endpointCount)"),
            ("preferred", preferredEndpoint),
            ("selected", successfulEndpoint),
            ("tcpHsMs", String(format: "%.1f", tcpHandshakeMs)),
            ("tcpRttMs", String(format: "%.1f", tcpHandshakeRttMs))
        ]
    }
}

/// NWConnection 内核 TCP 传输质量采样指标
public struct TransferTCPMetrics: Sendable, Equatable {
    public let durationMs: Double
    public let interfaceName: String
    public let interfaceType: String
    public let medium: TransportMedium
    public let radioType: String
    public let minRttMs: Double
    public let smoothedRttMs: Double
    public let rttVarMs: Double
    public let sentAppBytes: UInt64
    public let recvAppBytes: UInt64
    public let sentTransportBytes: UInt64
    public let recvTransportBytes: UInt64
    public let retransmittedBytes: UInt64
    public let retransmitRatePct: Double
    public let outOfOrderBytes: UInt64
    public let duplicateBytes: UInt64
    public let sentPackets: UInt64
    public let recvPackets: UInt64

    public init?(report: NWConnection.DataTransferReport) {
        guard let primary = report.pathReports.first else {
            return nil
        }

        let iface = primary.interface
        let ifaceName = iface.name
        let ifaceType = NetworkDiagnostics.interfaceTypeName(iface.type)
        let classifiedMedium = NetworkDiagnostics.classify(interfaceName: iface.name, interfaceType: iface.type)

        let radio: String
        if #available(macOS 12.0, iOS 15.0, *) {
            radio = String(describing: primary.radioType)
        } else {
            radio = "unavailable"
        }

        let sentTrans = primary.sentTransportByteCount
        let retrans = primary.retransmittedTransportByteCount
        let rate = sentTrans > 0 ? (Double(retrans) / Double(sentTrans)) * 100.0 : 0.0

        self.durationMs = report.duration * 1000.0
        self.interfaceName = ifaceName
        self.interfaceType = ifaceType
        self.medium = classifiedMedium
        self.radioType = radio
        self.minRttMs = primary.transportMinimumRTT * 1000.0
        self.smoothedRttMs = primary.transportSmoothedRTT * 1000.0
        self.rttVarMs = primary.transportRTTVariance * 1000.0
        self.sentAppBytes = primary.sentApplicationByteCount
        self.recvAppBytes = primary.receivedApplicationByteCount
        self.sentTransportBytes = sentTrans
        self.recvTransportBytes = primary.receivedTransportByteCount
        self.retransmittedBytes = retrans
        self.retransmitRatePct = rate
        self.outOfOrderBytes = primary.receivedTransportOutOfOrderByteCount
        self.duplicateBytes = primary.receivedTransportDuplicateByteCount
        self.sentPackets = primary.sentIPPacketCount
        self.recvPackets = primary.receivedIPPacketCount
    }

    public func toLogFields() -> [(String, String)] {
        [
            ("durMs", String(format: "%.1f", durationMs)),
            ("medium", medium.rawValue),
            ("iface", "\(interfaceName)(\(interfaceType))"),
            ("radio", radioType),
            ("minRttMs", String(format: "%.1f", minRttMs)),
            ("smoothRttMs", String(format: "%.1f", smoothedRttMs)),
            ("rttVarMs", String(format: "%.1f", rttVarMs)),
            ("sentApp", "\(sentAppBytes)"),
            ("sentTx", "\(sentTransportBytes)"),
            ("retrans", "\(retransmittedBytes)"),
            ("retransRate", String(format: "%.2f%%", retransmitRatePct)),
            ("ooo", "\(outOfOrderBytes)"),
            ("dup", "\(duplicateBytes)"),
            ("txPkts", "\(sentPackets)"),
            ("rxPkts", "\(recvPackets)")
        ]
    }
}

/// 网络诊断辅助工具集（纯无状态、零权限依赖）
public enum NetworkDiagnostics {
    /// 根据接口名与系统接口类型精确分类物理/逻辑传输介质
    public static func classify(
        interfaceName: String,
        interfaceType: NWInterface.InterfaceType,
        isConstrained: Bool = false
    ) -> TransportMedium {
        let lower = interfaceName.lowercased()
        if lower.hasPrefix("awdl") || lower.hasPrefix("llw") {
            return .awdlP2P
        }
        if lower.hasPrefix("utun") || lower.hasPrefix("ipsec") || lower.hasPrefix("ppp") || lower.hasPrefix("bridge") {
            return .vpnTunnel
        }
        if lower.hasPrefix("bt") || lower.hasPrefix("pan") {
            return .bluetoothOrOther
        }

        switch interfaceType {
        case .wifi:
            return .wifiInfra
        case .wiredEthernet:
            return .wiredEthernet
        case .cellular:
            return .cellular
        case .loopback:
            return .loopback
        case .other:
            return .bluetoothOrOther
        @unknown default:
            return isConstrained ? .bluetoothOrOther : .unknown
        }
    }

    public static func interfaceTypeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .wiredEthernet: return "wiredEthernet"
        case .cellular: return "cellular"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    public static func describeInterface(_ interface: NWInterface) -> String {
        "\(interface.name)(\(interfaceTypeName(interface.type)))"
    }

    public static func describeEndpoint(_ endpoint: NWEndpoint?) -> String {
        guard let endpoint else { return "none" }
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(host):\(port.rawValue)"
        case .service(let name, let type, let domain, _):
            return "srv:\(name).\(type).\(domain)"
        case .unix(let path):
            return "unix:\((path as NSString).lastPathComponent)"
        case .url(let url):
            return url.host ?? "url"
        case .opaque:
            return "opaque"
        @unknown default:
            return String(describing: endpoint)
        }
    }
}
