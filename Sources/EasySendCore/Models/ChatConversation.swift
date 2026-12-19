import Foundation

/// 设备单聊会话卡片聚合实体 (用于 Tab 1 列表渲染)
public struct ChatConversation: Identifiable, Sendable, Equatable {
    public var id: String { device.id }
    public let device: AuthorizedDevice     // 关联的已授权设备
    public var isOnline: Bool               // 局域网实时在线感知
    public var latestMessage: ChatMessage?  // 最新一条消息摘要
    public var unreadCount: Int             // 未读计数

    public init(
        device: AuthorizedDevice,
        isOnline: Bool,
        latestMessage: ChatMessage? = nil,
        unreadCount: Int = 0
    ) {
        self.device = device
        self.isOnline = isOnline
        self.latestMessage = latestMessage
        self.unreadCount = unreadCount
    }
}
