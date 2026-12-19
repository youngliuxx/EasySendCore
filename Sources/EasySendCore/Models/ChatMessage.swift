import Foundation

// MARK: - 聊天消息领域实体
public struct ChatMessage: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let peerDeviceId: String
    public var senderDeviceId: String
    public var senderName: String
    public let direction: Direction
    public let payloadType: PayloadType
    public var textContent: String?
    public var fileName: String?
    public var fileSize: Int64
    public var transferStatus: TransferStatus
    public var transferProgress: Double
    public var localRelativePath: String?
    public var lastAccessedAt: Date
    public let timestamp: Date

    public enum Direction: String, Codable, Sendable {
        case outgoing  // 本机发出
        case incoming  // 对端接收
    }

    public enum PayloadType: String, Codable, Sendable {
        case text
        case image
        case file
    }

    public typealias MessageType = PayloadType

    public enum TransferStatus: String, Codable, Sendable {
        case pending      // 排队中
        case inProgress   // 流式传输中
        case transferring // 兼容别名
        case success      // 传输成功且 SHA-256 校验一致
        case failed       // 传输中断或异常
        case evicted      // 原件因 2.0GB 软上限已被 LRU 物理清理
    }

    /// 兼容老代码的计算属性
    public var conversationDeviceId: String { peerDeviceId }
    public var messageType: PayloadType { payloadType }

    /// 本地文件物理完整路径 (若已落盘或可解析)
    public var localFileURL: String? {
        guard let localRelativePath, !localRelativePath.isEmpty else { return nil }
        if localRelativePath.hasPrefix("/") {
            return localRelativePath
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let base = appSupport.appendingPathComponent("EasySend", isDirectory: true)
        return base.appendingPathComponent(localRelativePath).path
    }

    /// 符合架构标准的初始化器 (docs/03-arch.md 第 3.1 节)
    public init(
        id: UUID = UUID(),
        peerDeviceId: String,
        direction: Direction = .outgoing,
        payloadType: PayloadType,
        textContent: String? = nil,
        fileName: String? = nil,
        fileSize: Int64 = 0,
        transferStatus: TransferStatus = .pending,
        transferProgress: Double = 0.0,
        localRelativePath: String? = nil,
        senderDeviceId: String = "",
        senderName: String = "",
        lastAccessedAt: Date = Date(),
        timestamp: Date = Date()
    ) {
        self.id = id
        self.peerDeviceId = peerDeviceId
        self.senderDeviceId = senderDeviceId
        self.senderName = senderName
        self.direction = direction
        self.payloadType = payloadType
        self.textContent = textContent
        self.fileName = fileName
        self.fileSize = fileSize
        self.transferStatus = transferStatus
        self.transferProgress = transferProgress
        self.localRelativePath = localRelativePath
        self.lastAccessedAt = lastAccessedAt
        self.timestamp = timestamp
    }

    /// 兼容老代码传参的初始化器
    public init(
        id: UUID = UUID(),
        conversationDeviceId: String,
        senderDeviceId: String = "",
        senderName: String = "",
        timestamp: Date = Date(),
        messageType: PayloadType,
        textContent: String? = nil,
        localRelativePath: String? = nil,
        fileName: String? = nil,
        fileSize: Int64 = 0,
        transferStatus: TransferStatus = .success,
        transferProgress: Double = 1.0,
        lastAccessedAt: Date = Date(),
        direction: Direction = .outgoing
    ) {
        self.id = id
        self.peerDeviceId = conversationDeviceId
        self.senderDeviceId = senderDeviceId
        self.senderName = senderName
        self.direction = direction
        self.payloadType = messageType
        self.textContent = textContent
        self.localRelativePath = localRelativePath
        self.fileName = fileName
        self.fileSize = fileSize
        self.transferStatus = transferStatus
        self.transferProgress = transferProgress
        self.lastAccessedAt = lastAccessedAt
        self.timestamp = timestamp
    }

    // MARK: - Codable 兼容编解码

    enum CodingKeys: String, CodingKey {
        case id
        case peerDeviceId
        case conversationDeviceId
        case senderDeviceId
        case senderName
        case direction
        case payloadType
        case messageType
        case textContent
        case fileName
        case fileSize
        case transferStatus
        case transferProgress
        case localRelativePath
        case lastAccessedAt
        case timestamp
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        if let peerId = try container.decodeIfPresent(String.self, forKey: .peerDeviceId) {
            self.peerDeviceId = peerId
        } else if let convId = try container.decodeIfPresent(String.self, forKey: .conversationDeviceId) {
            self.peerDeviceId = convId
        } else {
            self.peerDeviceId = ""
        }
        self.senderDeviceId = try container.decodeIfPresent(String.self, forKey: .senderDeviceId) ?? ""
        self.senderName = try container.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        self.direction = try container.decodeIfPresent(Direction.self, forKey: .direction) ?? .outgoing
        if let payload = try container.decodeIfPresent(PayloadType.self, forKey: .payloadType) {
            self.payloadType = payload
        } else if let msgType = try container.decodeIfPresent(PayloadType.self, forKey: .messageType) {
            self.payloadType = msgType
        } else {
            self.payloadType = .text
        }
        self.textContent = try container.decodeIfPresent(String.self, forKey: .textContent)
        self.fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        self.fileSize = try container.decodeIfPresent(Int64.self, forKey: .fileSize) ?? 0
        self.transferStatus = try container.decodeIfPresent(TransferStatus.self, forKey: .transferStatus) ?? .pending
        self.transferProgress = try container.decodeIfPresent(Double.self, forKey: .transferProgress) ?? 0.0
        self.localRelativePath = try container.decodeIfPresent(String.self, forKey: .localRelativePath)
        self.lastAccessedAt = try container.decodeIfPresent(Date.self, forKey: .lastAccessedAt) ?? Date()
        self.timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(peerDeviceId, forKey: .peerDeviceId)
        try container.encode(senderDeviceId, forKey: .senderDeviceId)
        try container.encode(senderName, forKey: .senderName)
        try container.encode(direction, forKey: .direction)
        try container.encode(payloadType, forKey: .payloadType)
        try container.encodeIfPresent(textContent, forKey: .textContent)
        try container.encodeIfPresent(fileName, forKey: .fileName)
        try container.encode(fileSize, forKey: .fileSize)
        try container.encode(transferStatus, forKey: .transferStatus)
        try container.encode(transferProgress, forKey: .transferProgress)
        try container.encodeIfPresent(localRelativePath, forKey: .localRelativePath)
        try container.encode(lastAccessedAt, forKey: .lastAccessedAt)
        try container.encode(timestamp, forKey: .timestamp)
    }
}
