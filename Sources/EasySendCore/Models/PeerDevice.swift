import Foundation

/// 局域网内探测到的对端设备实体模型
public struct PeerDevice: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public let deviceType: DeviceType
    public var isOnline: Bool
    public var ipAddress: String?
    public var port: UInt16?
    public var lastSeen: Date

    public enum DeviceType: String, Codable, Sendable {
        case mac
        case iphone
        case ipad
        case unknown

        /// 遵循规范的语义化图片/图标占位命名符
        public var iconPlaceholderName: String {
            switch self {
            case .mac:
                return "icon_device_mac_24pt"
            case .iphone:
                return "icon_device_iphone_24pt"
            case .ipad:
                return "icon_device_ipad_24pt"
            case .unknown:
                return "icon_device_unknown_24pt"
            }
        }

        /// Apple HIG 原生 SF Symbol 映射
        public var systemSymbolName: String {
            switch self {
            case .mac:
                return "laptopcomputer"
            case .iphone:
                return "iphone"
            case .ipad:
                return "ipad"
            case .unknown:
                return "questionmark.circle"
            }
        }
    }

    public init(
        id: String,
        name: String,
        deviceType: DeviceType,
        isOnline: Bool = true,
        ipAddress: String? = nil,
        port: UInt16? = nil,
        lastSeen: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.deviceType = deviceType
        self.isOnline = isOnline
        self.ipAddress = ipAddress
        self.port = port
        self.lastSeen = lastSeen
    }
}
