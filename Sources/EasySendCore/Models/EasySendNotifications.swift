import Foundation

extension Notification.Name {
    /// 聊天消息产生变更（接收新消息、发送新消息、更新状态等）
    public static let chatMessagesUpdated = Notification.Name("com.easysend.chatMessagesUpdated")
    /// 收到来自已授权对端设备的新入站消息（文本消息或文件/图片到达）
    public static let incomingChatMessageReceived = Notification.Name("com.easysend.incomingChatMessageReceived")
}

/// 通知 `userInfo` 载荷标准键
public enum EasySendNotificationKey {
    public static let deviceId = "deviceId"
    public static let messageId = "messageId"
    public static let payloadType = "payloadType"
}
