import Foundation

/// 增量原子操作模型（插入/删除/替换）
public enum TextOperation: Codable, Sendable, Equatable {
    /// 在指定位置插入文本
    case insert(location: Int, text: String)
    /// 从指定位置删除指定长度的文本
    case delete(location: Int, length: Int)
    /// 将指定位置和长度的文本替换为新文本
    case replace(location: Int, length: Int, text: String)

    private enum CodingKeys: String, CodingKey {
        case type, location, length, text
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let location = try container.decode(Int.self, forKey: .location)
        switch type {
        case "insert":
            let text = try container.decode(String.self, forKey: .text)
            self = .insert(location: location, text: text)
        case "delete":
            let length = try container.decode(Int.self, forKey: .length)
            self = .delete(location: location, length: length)
        case "replace":
            let length = try container.decode(Int.self, forKey: .length)
            let text = try container.decode(String.self, forKey: .text)
            self = .replace(location: location, length: length, text: text)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown TextOperation type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .insert(let location, let text):
            try container.encode("insert", forKey: .type)
            try container.encode(location, forKey: .location)
            try container.encode(text, forKey: .text)
        case .delete(let location, let length):
            try container.encode("delete", forKey: .type)
            try container.encode(location, forKey: .location)
            try container.encode(length, forKey: .length)
        case .replace(let location, let length, let text):
            try container.encode("replace", forKey: .type)
            try container.encode(location, forKey: .location)
            try container.encode(length, forKey: .length)
            try container.encode(text, forKey: .text)
        }
    }
}

/// 协同文档增量补丁模型 (OperationDelta)
/// 严格契合 docs/03-arch.md 第 3.1 节规范，并扩展结构化增量操作列表与因果依赖基准时钟
public struct OperationDelta: Codable, Sendable, Equatable {
    public let docId: String
    public let logicalClock: Int64
    public let peerDeviceId: String
    public let fullText: String
    public let timestamp: Date
    public let operations: [TextOperation]
    public let baseTextLength: Int
    public let baseLogicalClock: Int64

    /// 兼容旧版命名
    public var clientId: String { peerDeviceId }

    public init(
        docId: String = "global_liveboard",
        logicalClock: Int64,
        peerDeviceId: String,
        fullText: String,
        timestamp: Date = Date(),
        operations: [TextOperation] = [],
        baseTextLength: Int = 0,
        baseLogicalClock: Int64 = 0
    ) {
        self.docId = docId
        self.logicalClock = logicalClock
        self.peerDeviceId = peerDeviceId
        self.fullText = fullText
        self.timestamp = timestamp
        self.operations = operations
        self.baseTextLength = baseTextLength
        self.baseLogicalClock = baseLogicalClock
    }
}

// MARK: - 兼容旧版 API (CRDTOperation & CRDTDeltaBatch)

/// 协同文档旧版原子操作结构
public enum CRDTOperation: Codable, Sendable {
    case insert(id: UUID, char: Character, afterId: UUID?, clock: Int, clientId: String)
    case delete(targetId: UUID, clock: Int, clientId: String)

    private enum CodingKeys: String, CodingKey {
        case type, id, charString, afterId, clock, clientId, targetId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        if type == "insert" {
            let id = try container.decode(UUID.self, forKey: .id)
            let charStr = try container.decode(String.self, forKey: .charString)
            let char = charStr.first ?? " "
            let afterId = try container.decodeIfPresent(UUID.self, forKey: .afterId)
            let clock = try container.decode(Int.self, forKey: .clock)
            let clientId = try container.decode(String.self, forKey: .clientId)
            self = .insert(id: id, char: char, afterId: afterId, clock: clock, clientId: clientId)
        } else {
            let targetId = try container.decode(UUID.self, forKey: .targetId)
            let clock = try container.decode(Int.self, forKey: .clock)
            let clientId = try container.decode(String.self, forKey: .clientId)
            self = .delete(targetId: targetId, clock: clock, clientId: clientId)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .insert(let id, let char, let afterId, let clock, let clientId):
            try container.encode("insert", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(String(char), forKey: .charString)
            try container.encodeIfPresent(afterId, forKey: .afterId)
            try container.encode(clock, forKey: .clock)
            try container.encode(clientId, forKey: .clientId)
        case .delete(let targetId, let clock, let clientId):
            try container.encode("delete", forKey: .type)
            try container.encode(targetId, forKey: .targetId)
            try container.encode(clock, forKey: .clock)
            try container.encode(clientId, forKey: .clientId)
        }
    }
}

/// 协同增量补丁批次 (兼容包装)
public struct CRDTDeltaBatch: Codable, Sendable {
    public let batchId: UUID
    public let clientId: String
    public let operations: [CRDTOperation]
    public let delta: OperationDelta?

    public init(
        batchId: UUID = UUID(),
        clientId: String,
        operations: [CRDTOperation] = [],
        delta: OperationDelta? = nil
    ) {
        self.batchId = batchId
        self.clientId = clientId
        self.operations = operations
        self.delta = delta
    }
}
