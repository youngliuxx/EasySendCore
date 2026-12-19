import Foundation

/// 局域网协同画板文档状态模型 (DocumentState)
/// 携带全量文本、因果逻辑时钟 (Lamport Clock) 与最后修改客户端标识
public struct DocumentState: Codable, Sendable, Equatable, Hashable {
    public let docId: String
    public var text: String
    public var logicalClock: Int64
    public var lastPeerId: String
    public var updatedAt: Date

    public init(
        docId: String = "global_liveboard",
        text: String = "",
        logicalClock: Int64 = 0,
        lastPeerId: String = "",
        updatedAt: Date = Date()
    ) {
        self.docId = docId
        self.text = text
        self.logicalClock = logicalClock
        self.lastPeerId = lastPeerId
        self.updatedAt = updatedAt
    }

    /// 基于 (logicalClock, updatedAt, lastPeerId) 的 LWW (Last-Write-Wins) 全序裁决
    /// 若 self 状态严格比 other 更优先/更新，返回 true
    public func isMoreRecent(than other: DocumentState) -> Bool {
        if self.logicalClock != other.logicalClock {
            return self.logicalClock > other.logicalClock
        }
        let timeSelf = self.updatedAt.timeIntervalSince1970
        let timeOther = other.updatedAt.timeIntervalSince1970
        if abs(timeSelf - timeOther) > 0.000001 {
            return timeSelf > timeOther
        }
        return self.lastPeerId > other.lastPeerId
    }
}

/// 兼容 docs/03-arch.md 第 3.1 节命名的类型别名
public typealias LiveBoardDocument = DocumentState

/// 实时画板全量状态同步负载 (用于互信设备上线、配对完成与重连握手收敛)
public struct LiveBoardStateSyncPayload: Codable, Sendable, Equatable {
    public let senderDeviceId: String
    public let state: DocumentState
    public let requestReply: Bool

    public init(senderDeviceId: String, state: DocumentState, requestReply: Bool) {
        self.senderDeviceId = senderDeviceId
        self.state = state
        self.requestReply = requestReply
    }
}

/// 兼容细粒度字符节点引用的数据结构
public struct CharNode: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let char: Character
    public let afterId: UUID?
    public let clock: Int
    public let clientId: String
    public var isDeleted: Bool

    public init(
        id: UUID = UUID(),
        char: Character,
        afterId: UUID? = nil,
        clock: Int = 0,
        clientId: String = "",
        isDeleted: Bool = false
    ) {
        self.id = id
        self.char = char
        self.afterId = afterId
        self.clock = clock
        self.clientId = clientId
        self.isDeleted = isDeleted
    }
}
