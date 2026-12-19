import Foundation

// MARK: - 已授权互信设备实体 (持久化于沙盒 UserDefaults)
public struct AuthorizedDevice: Identifiable, Hashable, Codable, Sendable {
    /// 设备安全硬件级唯一标识符 (首次启动存入系统 Keychain 的 UUIDv4)
    public let id: String
    /// 设备原始 Bonjour 广播名 (如 "Alice's MacBook Pro")
    public var rawBonjourName: String
    /// 用户本地自定义设定的备注名 (优先级高于 rawBonjourName，仅本机生效)
    public var customAlias: String?
    /// 设备原生硬件类型
    public let deviceType: DeviceType
    /// 最新探知到的局域网 IPv4 地址 (离线时为 nil)
    public var lastKnownIP: String?
    /// 当前局域网实时在线状态
    public var isOnline: Bool
    /// 首次配对互信建立的时间戳
    public let authorizedAt: Date

    public typealias DeviceType = PeerDevice.DeviceType

    /// 对外展示生效的名称 (若设置了有效自定义备注名则优先呈现，否则回退为原始广播名)
    public var displayName: String {
        if let alias = customAlias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alias
        }
        return rawBonjourName
    }

    /// 兼容老代码的名称访问
    public var name: String {
        displayName
    }

    /// 遵循规范的语义化图片/图标占位命名符
    public var iconPlaceholderName: String {
        deviceType.iconPlaceholderName
    }

    /// Apple HIG 原生 SF Symbol 映射
    public var systemSymbolName: String {
        deviceType.systemSymbolName
    }

    public init(
        id: String,
        rawBonjourName: String,
        customAlias: String? = nil,
        deviceType: DeviceType,
        lastKnownIP: String? = nil,
        isOnline: Bool = false,
        authorizedAt: Date = Date()
    ) {
        self.id = id
        self.rawBonjourName = rawBonjourName
        self.customAlias = customAlias
        self.deviceType = deviceType
        self.lastKnownIP = lastKnownIP
        self.isOnline = isOnline
        self.authorizedAt = authorizedAt
    }

    /// 兼容以 name 参数初始化的重载
    public init(
        id: String,
        name: String,
        deviceType: DeviceType,
        customAlias: String? = nil,
        lastKnownIP: String? = nil,
        isOnline: Bool = false,
        authorizedAt: Date = Date()
    ) {
        self.id = id
        self.rawBonjourName = name
        self.customAlias = customAlias
        self.deviceType = deviceType
        self.lastKnownIP = lastKnownIP
        self.isOnline = isOnline
        self.authorizedAt = authorizedAt
    }

    // MARK: - Codable 兼容编解码

    enum CodingKeys: String, CodingKey {
        case id
        case rawBonjourName
        case name // 兼容旧版序列化字段
        case customAlias
        case deviceType
        case lastKnownIP
        case isOnline
        case authorizedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        if let raw = try container.decodeIfPresent(String.self, forKey: .rawBonjourName) {
            self.rawBonjourName = raw
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .name) {
            self.rawBonjourName = legacy
        } else {
            self.rawBonjourName = ""
        }
        self.customAlias = try container.decodeIfPresent(String.self, forKey: .customAlias)
        self.deviceType = try container.decode(DeviceType.self, forKey: .deviceType)
        self.lastKnownIP = try container.decodeIfPresent(String.self, forKey: .lastKnownIP)
        self.isOnline = try container.decodeIfPresent(Bool.self, forKey: .isOnline) ?? false
        self.authorizedAt = try container.decodeIfPresent(Date.self, forKey: .authorizedAt) ?? Date()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(rawBonjourName, forKey: .rawBonjourName)
        try container.encode(customAlias, forKey: .customAlias)
        try container.encode(deviceType, forKey: .deviceType)
        try container.encode(lastKnownIP, forKey: .lastKnownIP)
        try container.encode(isOnline, forKey: .isOnline)
        try container.encode(authorizedAt, forKey: .authorizedAt)
    }
}
