import Foundation

extension Notification.Name {
    /// 聊天消息产生变更（接收新消息、发送新消息、更新状态等）
    public static let chatMessagesUpdated = Notification.Name("com.easysend.chatMessagesUpdated")
}
