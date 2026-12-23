import Combine
import Foundation

// MARK: - Clipboard Providing Protocol & In-Memory Implementation

/// 跨平台剪贴板服务提供者协议 (解耦 UIKit/AppKit，确保内核无头化)
public protocol ClipboardProviding: Sendable {
    /// 写入文本至剪贴板
    func setString(_ text: String)
    /// 从剪贴板读取文本
    func getString() -> String?
}

/// 默认内置线程安全剪贴板实现 (支持 CLI 与单元测试)
public final class InMemoryClipboardProvider: ClipboardProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var content: String?

    public init(initialContent: String? = nil) {
        self.content = initialContent
    }

    public func setString(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        content = text
    }

    public func getString() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return content
    }
}

// MARK: - StorageHygieneManager

/// 沙盒存储卫生管理器 (StorageHygieneManager)
/// 严格映射 docs/01-prd.md F-P1-01、F-P1-02；docs/02-ui-spec.md 第 3.5 节；docs/03-arch.md ADR-06
/// 职责：
/// 1. 沙盒 Media/ 缓存体积精确统计 (精确至 0.1MB，软上限 2.0GB = 2,147,483,648 字节，回退水位线 1.8GB = 1,932,735,283 字节)；
/// 2. LRU 淘汰：超出 2.0GB 时按最久未访问 (atime) 优先物理淘汰大文件与大图片，直至降至 1.8GB 回退水位线；
/// 3. 一键清空媒体缓存：物理删除 Media/ 目录下所有原件，永久保留消息记录元数据，并将受影响消息状态标记为 .evicted；
/// 4. 剪贴板自动化开关与消息分发 (默认关闭，UserDefaults 持久化)。
@MainActor
public final class StorageHygieneManager: ObservableObject {

    // MARK: - 全局单例与规范常量

    public static let shared = StorageHygieneManager()

    /// 软上限: 2.0 GB = 2,147,483,648 字节 (2 * 1024 * 1024 * 1024)
    public static let softLimitBytes: Int64 = 2_147_483_648

    /// 回退目标水位线: 1.8 GB = 1,932,735,283 字节
    public static let targetWatermarkBytes: Int64 = 1_932_735_283

    /// 剪贴板自动化开关 UserDefaults 持久化键
    public static let clipboardDefaultsKey = "com.easysend.settings.autoWriteClipboard"

    /// 消息元数据持久化文件名
    public static let messagesMetadataFileName = "messages_hygiene_metadata.json"

    // MARK: - 成员属性

    public let baseDirectory: URL
    public let mediaDirectory: URL
    public let softLimit: Int64
    public let targetWatermark: Int64

    @Published public private(set) var currentCacheSizeBytes: Int64 = 0
    @Published public private(set) var messages: [ChatMessage] = []

    public var clipboardProvider: ClipboardProviding

    private let userDefaults: UserDefaults
    private let fileManager: FileManager

    // MARK: - 初始化器

    public init(
        baseDirectory: URL? = nil,
        softLimitBytes: Int64 = StorageHygieneManager.softLimitBytes,
        targetWatermarkBytes: Int64 = StorageHygieneManager.targetWatermarkBytes,
        userDefaults: UserDefaults = .standard,
        clipboardProvider: ClipboardProviding? = nil,
        fileManager: FileManager = .default
    ) {
        let resolvedBase: URL
        if let baseDirectory {
            resolvedBase = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            resolvedBase = appSupport.appendingPathComponent("EasySend", isDirectory: true)
        }

        self.baseDirectory = resolvedBase
        self.mediaDirectory = resolvedBase.appendingPathComponent("Media", isDirectory: true)
        self.softLimit = softLimitBytes
        self.targetWatermark = targetWatermarkBytes
        self.userDefaults = userDefaults
        self.clipboardProvider = clipboardProvider ?? InMemoryClipboardProvider()
        self.fileManager = fileManager

        // 确保目录结构存在
        try? fileManager.createDirectory(at: self.mediaDirectory, withIntermediateDirectories: true)

        // 载入存量元数据与统计当前体积
        loadMessages()
        recalculateCacheSize()
    }

    // MARK: - 1. 剪贴板自动化 (Group 2 契约)

    /// 接收普通聊天消息自动写入系统剪贴板开关 (默认关闭，UserDefaults 持久化)
    public var isAutoClipboardEnabled: Bool {
        get {
            userDefaults.bool(forKey: Self.clipboardDefaultsKey)
        }
        set {
            objectWillChange.send()
            userDefaults.set(newValue, forKey: Self.clipboardDefaultsKey)
            DiagnosticLogger.shared.info(
                category: .storage,
                event: "storage.clipboard_toggle",
                fields: [("enabled", "\(newValue)")]
            )
        }
    }

    /// 处理入站消息剪贴板同步
    /// - Parameter message: 接收到的消息
    /// - Returns: 是否触发并执行了剪贴板写入
    @discardableResult
    public func handleIncomingMessage(_ message: ChatMessage) -> Bool {
        guard isAutoClipboardEnabled else { return false }
        guard message.direction == .incoming else { return false }
        guard message.payloadType == .text, let text = message.textContent, !text.isEmpty else {
            return false
        }
        clipboardProvider.setString(text)
        return true
    }

    // MARK: - 2. 存储体积统计与格式化展示 (Group 3 契约)

    /// 精确统计 Media/ 缓存目录下所有常规文件总体积 (字节)
    @discardableResult
    public func recalculateCacheSize() -> Int64 {
        guard fileManager.fileExists(atPath: mediaDirectory.path) else {
            if currentCacheSizeBytes != 0 {
                currentCacheSizeBytes = 0
            }
            return 0
        }

        var total: Int64 = 0
        if let enumerator = fileManager.enumerator(
            at: mediaDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   values.isRegularFile == true,
                   let size = values.fileSize {
                    total += Int64(size)
                } else if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
                          let size = attrs[.size] as? Int64 {
                    var isDir: ObjCBool = false
                    if fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                        total += size
                    }
                }
            }
        }

        if currentCacheSizeBytes != total {
            currentCacheSizeBytes = total
        }
        return total
    }

    /// 媒体缓存当前占用体积 (精确到 0.1MB，例如 "420.5 MB")
    public var formattedCacheSize: String {
        let mb = Double(currentCacheSizeBytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }

    /// 带有软上限说明的展示文案 (例如 "420.5 MB / 软上限 2.0 GB")
    public var formattedCacheUsageWithLimit: String {
        return "\(formattedCacheSize) / 软上限 2.0 GB"
    }

    // MARK: - 3. 一键清空媒体缓存 (物理删除文件原件，永久保留元数据，标记为 .evicted)

    /// 执行一键清空媒体缓存
    /// - Returns: 释放的物理字节数
    @discardableResult
    public func clearMediaCache() -> Int64 {
        let previousSize = currentCacheSizeBytes

        // 1. 物理删除 Media/ 目录下所有文件原件与子目录
        if fileManager.fileExists(atPath: mediaDirectory.path) {
            if let items = try? fileManager.contentsOfDirectory(at: mediaDirectory, includingPropertiesForKeys: nil) {
                for item in items {
                    try? fileManager.removeItem(at: item)
                }
            }
        }

        // 2. 永久保留消息记录元数据，仅将包含文件/图片的记录状态更新为 .evicted
        for i in 0..<messages.count {
            if messages[i].payloadType == .image || messages[i].payloadType == .file || messages[i].localRelativePath != nil {
                messages[i].transferStatus = .evicted
            }
        }
        persistMessages()

        // 3. 重新统计体积，沙盒缓存体积归零
        recalculateCacheSize()
        DiagnosticLogger.shared.info(
            category: .storage,
            event: "storage.clear_media_cache",
            fields: [("freedBytes", "\(previousSize)")]
        )
        return previousSize
    }

    // MARK: - 4. 2.0GB LRU 自动淘汰 (超出 2.0GB 优先淘汰最久未访问原件至 1.8GB)

    /// 候选淘汰文件元数据
    private struct EvictionCandidate {
        let url: URL
        let size: Int64
        let lastAccessDate: Date
        let relativePath: String
    }

    /// 触发 LRU 淘汰检查与清理 (若当前缓存超过 softLimit，则淘汰至 targetWatermark)
    /// - Returns: 本次淘汰释放的总字节数
    @discardableResult
    public func performLRUEvictionIfNeeded() -> Int64 {
        recalculateCacheSize()
        guard currentCacheSizeBytes > softLimit else {
            return 0
        }

        let target = targetWatermark
        guard currentCacheSizeBytes > target else {
            return 0
        }

        var candidates: [EvictionCandidate] = []

        if let enumerator = fileManager.enumerator(
            at: mediaDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else {
                    continue
                }

                let size = Int64(values.fileSize ?? 0)

                let relPath: String
                if let range = fileURL.path.range(of: "Media/") {
                    relPath = String(fileURL.path[range.lowerBound...])
                } else {
                    relPath = fileURL.lastPathComponent
                }

                // 优先查找关联消息的 lastAccessedAt (精确匹配相对路径，仅历史无目录前缀路径才按文件名兜底)
                let fileName = fileURL.lastPathComponent
                let matchedMessage = messages.first(where: { msg in
                    Self.matches(messagePath: msg.localRelativePath, candidateRelPath: relPath, fileName: fileName)
                })

                let accessDate = matchedMessage?.lastAccessedAt
                    ?? values.contentAccessDate
                    ?? values.contentModificationDate
                    ?? values.creationDate
                    ?? Date.distantPast

                candidates.append(EvictionCandidate(
                    url: fileURL,
                    size: size,
                    lastAccessDate: accessDate,
                    relativePath: relPath
                ))
            }
        }

        // 按最久未访问（atime）升序排序 (最久未访问排在最前)
        candidates.sort { $0.lastAccessDate < $1.lastAccessDate }

        var totalFreed: Int64 = 0
        var currentSize = currentCacheSizeBytes

        for candidate in candidates {
            guard currentSize > target else { break }

            do {
                try fileManager.removeItem(at: candidate.url)
                totalFreed += candidate.size
                currentSize -= candidate.size

                // 将关联消息状态标记为 .evicted (防止不同设备同名文件互相误伤)
                let candidateFileName = candidate.url.lastPathComponent
                for i in 0..<messages.count {
                    if Self.matches(
                        messagePath: messages[i].localRelativePath,
                        candidateRelPath: candidate.relativePath,
                        fileName: candidateFileName
                    ) {
                        messages[i].transferStatus = .evicted
                    }
                }
            } catch {
                // 忽略单个文件 I/O 异常，继续处理下一个候选
            }
        }

        // 清理由于删除文件留下的空子目录
        cleanUpEmptySubdirectories(at: mediaDirectory)

        let beforeSize = currentCacheSizeBytes
        persistMessages()
        recalculateCacheSize()
        if totalFreed > 0 {
            DiagnosticLogger.shared.info(
                category: .storage,
                event: "storage.lru_evict",
                fields: [
                    ("beforeBytes", "\(beforeSize)"),
                    ("freedBytes", "\(totalFreed)"),
                    ("afterBytes", "\(currentCacheSizeBytes)")
                ]
            )
        }
        return totalFreed
    }

    // MARK: - 5. 消息元数据注册与持久化

    /// 注册或更新单条消息
    public func registerMessage(_ message: ChatMessage) {
        if let idx = messages.firstIndex(where: { $0.id == message.id }) {
            messages[idx] = message
        } else {
            messages.append(message)
        }
        persistMessages()
    }

    /// 批量注册消息
    public func registerMessages(_ newMessages: [ChatMessage]) {
        for msg in newMessages {
            if let idx = messages.firstIndex(where: { $0.id == msg.id }) {
                messages[idx] = msg
            } else {
                messages.append(msg)
            }
        }
        persistMessages()
    }

    /// 查找指定 ID 的消息
    public func message(for id: UUID) -> ChatMessage? {
        messages.first(where: { $0.id == id })
    }

    private var metadataFileURL: URL {
        baseDirectory.appendingPathComponent(Self.messagesMetadataFileName)
    }

    private func persistMessages() {
        do {
            let data = try JSONEncoder().encode(messages)
            try data.write(to: metadataFileURL, options: .atomic)
        } catch {
            if let data = try? JSONEncoder().encode(messages) {
                userDefaults.set(data, forKey: "com.easysend.storage.messages_backup")
            }
        }
    }

    private func loadMessages() {
        if fileManager.fileExists(atPath: metadataFileURL.path),
           let data = try? Data(contentsOf: metadataFileURL),
           let decoded = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            self.messages = decoded
            return
        }
        if let data = userDefaults.data(forKey: "com.easysend.storage.messages_backup"),
           let decoded = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            self.messages = decoded
        }
    }

    private static func matches(messagePath: String?, candidateRelPath: String, fileName: String) -> Bool {
        guard let path = messagePath, !path.isEmpty else { return false }
        if path == candidateRelPath {
            return true
        }
        return !path.contains("/") && path == fileName
    }

    private func cleanUpEmptySubdirectories(at directory: URL) {
        guard let subdirs = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for subdir in subdirs {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue {
                cleanUpEmptySubdirectories(at: subdir)
                if let contents = try? fileManager.contentsOfDirectory(atPath: subdir.path), contents.isEmpty {
                    try? fileManager.removeItem(at: subdir)
                }
            }
        }
    }

    // MARK: - 6. 测试与诊断辅助 (支持快速注入稀疏文件)

    /// 模拟向沙盒注入媒体文件与关联消息 (基于 ftruncate 稀疏文件技术，微秒级支持 2.1GB 且零物理磁盘占用)
    @discardableResult
    public func injectSimulatedMediaFile(
        name: String,
        sizeBytes: Int64,
        lastAccessDate: Date = Date(),
        subfolder: String? = nil,
        direction: ChatMessage.Direction = .incoming,
        payloadType: ChatMessage.PayloadType = .file,
        peerDeviceId: String = "sim-device"
    ) throws -> (URL, ChatMessage) {
        let folderURL: URL
        let relativeFolder: String
        if let subfolder = subfolder, !subfolder.isEmpty {
            folderURL = mediaDirectory.appendingPathComponent(subfolder, isDirectory: true)
            relativeFolder = "Media/\(subfolder)"
        } else {
            folderURL = mediaDirectory
            relativeFolder = "Media"
        }
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let fileURL = folderURL.appendingPathComponent(name)

        // 使用 ftruncate 创建稀疏文件
        let fd = open(fileURL.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else {
            throw NSError(
                domain: "StorageHygieneManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法创建文件: \(fileURL.path)"]
            )
        }
        ftruncate(fd, off_t(sizeBytes))
        close(fd)

        // 设置修改时间
        try? fileManager.setAttributes([.modificationDate: lastAccessDate], ofItemAtPath: fileURL.path)

        let relPath = "\(relativeFolder)/\(name)"
        let msg = ChatMessage(
            id: UUID(),
            peerDeviceId: peerDeviceId,
            direction: direction,
            payloadType: payloadType,
            textContent: nil,
            fileName: name,
            fileSize: sizeBytes,
            transferStatus: .success,
            localRelativePath: relPath,
            lastAccessedAt: lastAccessDate,
            timestamp: lastAccessDate
        )

        registerMessage(msg)
        recalculateCacheSize()
        return (fileURL, msg)
    }
}
