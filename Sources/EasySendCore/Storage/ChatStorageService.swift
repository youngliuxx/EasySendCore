import Foundation

/// 单设备消息会话持久化与分页读取服务 (并发安全 Actor)
public actor ChatStorageService {
    public static let shared = ChatStorageService()

    /// 基础存储目录 (可自定义注入，用于单元测试与沙盒隔离)
    public let baseDirectory: URL

    /// 聊天会话存储根目录: <baseDirectory>/Chats
    public let chatsDirectory: URL

    /// 内存缓存: [deviceId: [ChatMessage]]
    private var messageCache: [String: [ChatMessage]] = [:]

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        return decoder
    }()

    public init(baseDirectory: URL? = nil) {
        if let base = baseDirectory {
            self.baseDirectory = base
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.baseDirectory = appSupport.appendingPathComponent("EasySend", isDirectory: true)
        }
        self.chatsDirectory = self.baseDirectory.appendingPathComponent("Chats", isDirectory: true)
    }

    /// 获取特定设备的聊天持久化文件路径: <chatsDirectory>/chat_<deviceId>.json
    public func conversationFileURL(for deviceId: String) -> URL {
        let safeDeviceId = deviceId.replacingOccurrences(of: "/", with: "_")
        return chatsDirectory.appendingPathComponent("chat_\(safeDeviceId).json")
    }

    /// 分页读取指定设备的历史消息
    /// - Parameters:
    ///   - deviceId: 目标设备 UDID
    ///   - limit: 单页数量，默认 50
    ///   - offset: 偏移量，默认 0
    ///   - ascending: 是否按时间戳升序排序 (true: 旧消息在首位，按时间发展排列; false: 新消息在首位)
    /// - Returns: 分页后的消息列表；若设备不存在或无记录返回空数组
    public func loadMessages(
        deviceId: String,
        limit: Int = 50,
        offset: Int = 0,
        ascending: Bool = true
    ) async throws -> [ChatMessage] {
        let allMessages = try getRawMessages(deviceId: deviceId)
        guard !allMessages.isEmpty, limit > 0 else { return [] }

        var orderedMessages = allMessages
        if !ascending {
            orderedMessages.reverse()
        }

        let safeOffset = max(0, offset)
        guard safeOffset < orderedMessages.count else { return [] }

        let end = min(safeOffset + limit, orderedMessages.count)
        return Array(orderedMessages[safeOffset..<end])
    }

    /// 读取指定设备的最新一条消息
    public func loadLatestMessage(deviceId: String) async throws -> ChatMessage? {
        let allMessages = try getRawMessages(deviceId: deviceId)
        return allMessages.last
    }

    /// 追加单条消息至对应设备会话
    public func appendMessage(_ message: ChatMessage) async throws {
        try await appendMessages([message])
    }

    /// 批量追加或更新消息至会话 (天然支持幂等 Upsert，防止重复插入)
    public func appendMessages(_ messages: [ChatMessage]) async throws {
        guard !messages.isEmpty else { return }

        let grouped = Dictionary(grouping: messages, by: { $0.conversationDeviceId })
        for (deviceId, newMessages) in grouped {
            var current = try getRawMessages(deviceId: deviceId)
            if current.isEmpty {
                current = newMessages
            } else {
                var indexMap = Dictionary(uniqueKeysWithValues: current.enumerated().map { ($0.element.id, $0.offset) })
                for newMsg in newMessages {
                    if let idx = indexMap[newMsg.id] {
                        current[idx] = newMsg
                    } else {
                        current.append(newMsg)
                        indexMap[newMsg.id] = current.count - 1
                    }
                }
            }
            // 维持按时间戳递增排序
            current.sort { $0.timestamp < $1.timestamp }

            try saveMessages(current, for: deviceId)
        }
    }

    /// 更新单条消息状态与进度
    public func updateMessageStatus(
        id: UUID,
        deviceId: String,
        status: ChatMessage.TransferStatus,
        progress: Double,
        localRelativePath: String? = nil
    ) async throws {
        var messages = try getRawMessages(deviceId: deviceId)
        guard let index = messages.firstIndex(where: { $0.id == id }) else {
            throw EasySendError.storageOperationFailed("Message \(id) not found in conversation for device \(deviceId)")
        }

        messages[index].transferStatus = status
        messages[index].transferProgress = progress
        if let localRelativePath = localRelativePath {
            messages[index].localRelativePath = localRelativePath
        }
        messages[index].lastAccessedAt = Date()

        try saveMessages(messages, for: deviceId)
    }

    /// 清空指定设备的会话记录与本地 JSON 文件
    public func clearConversation(deviceId: String) async throws {
        let fileURL = conversationFileURL(for: deviceId)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                throw EasySendError.storageOperationFailed("Failed to delete chat file for \(deviceId): \(error.localizedDescription)")
            }
        }
        // 磁盘文件成功删除后再清理内存缓存 (防脏状态)
        messageCache.removeValue(forKey: deviceId)
    }

    /// 删除指定会话中的单条消息记录
    public func deleteMessage(id: UUID, deviceId: String) async throws {
        var messages = try getRawMessages(deviceId: deviceId)
        let originalCount = messages.count
        messages.removeAll(where: { $0.id == id })
        if messages.count != originalCount {
            try saveMessages(messages, for: deviceId)
        }
    }

    /// 获取指定设备的消息总数
    public func countMessages(deviceId: String) async throws -> Int {
        let messages = try getRawMessages(deviceId: deviceId)
        return messages.count
    }

    /// 聚合加载所有已授权设备的会话摘要列表 (结合在线状态与最新消息)
    public func loadAllConversations(
        authorizedDevices: [AuthorizedDevice],
        onlineDeviceIds: Set<String>
    ) async throws -> [ChatConversation] {
        var conversations: [ChatConversation] = []

        for device in authorizedDevices {
            let isOnline = onlineDeviceIds.contains(device.id)
            let messages = try getRawMessages(deviceId: device.id)
            let latest = messages.last
            let conversation = ChatConversation(
                device: device,
                isOnline: isOnline,
                latestMessage: latest,
                unreadCount: 0
            )
            conversations.append(conversation)
        }

        // 排序规则:
        // 1. 最新消息时间戳较新的排在前面
        // 2. 无消息的设备排在后面并保持 relative 传入顺序
        conversations.sort { c1, c2 in
            switch (c1.latestMessage?.timestamp, c2.latestMessage?.timestamp) {
            case let (t1?, t2?):
                return t1 > t2
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return false
            }
        }

        return conversations
    }

    // MARK: - Private Helpers

    private func getRawMessages(deviceId: String) throws -> [ChatMessage] {
        if let cached = messageCache[deviceId] {
            return cached
        }

        let fileURL = conversationFileURL(for: deviceId)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            messageCache[deviceId] = []
            return []
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let messages = try decoder.decode([ChatMessage].self, from: data)
            // 确保按时间递增顺序排列
            let sorted = messages.sorted { $0.timestamp < $1.timestamp }
            messageCache[deviceId] = sorted
            return sorted
        } catch {
            throw EasySendError.storageOperationFailed("Failed to decode messages for \(deviceId): \(error.localizedDescription)")
        }
    }

    private func saveMessages(_ messages: [ChatMessage], for deviceId: String) throws {
        try ensureDirectoryExists()
        let fileURL = conversationFileURL(for: deviceId)
        do {
            let data = try encoder.encode(messages)
            try data.write(to: fileURL, options: .atomic)
            // 成功落盘后再更新内存缓存，防止磁盘写入失败污染内存 (防脏读与静默丢数据)
            messageCache[deviceId] = messages
        } catch {
            throw EasySendError.storageOperationFailed("Failed to save messages for \(deviceId): \(error.localizedDescription)")
        }
    }

    private func ensureDirectoryExists() throws {
        if !FileManager.default.fileExists(atPath: chatsDirectory.path) {
            try FileManager.default.createDirectory(at: chatsDirectory, withIntermediateDirectories: true)
        }
    }
}
