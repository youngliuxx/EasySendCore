import Foundation
import CryptoKit

/// 256KB 文件流式分块写入与落盘器 (ChunkWriter)
///
/// 架构契约 (ADR-05 & NFR 5.2 & 5.3):
/// 1. 严格封装在 Swift actor 域内，杜绝并发 I/O 竞争与数据竞争；
/// 2. 流式将收到的 256KB 分片直接 append 写入沙盒 `.tmp` 临时文件；
/// 3. 全部收到后计算总 SHA-256 校验和，校验一致后原子重命名/移动至最终媒体目录；
/// 4. 异常中断与主动取消物理清理 (Zero Residue)：发生取消或异常时，立即物理擦除 `.tmp` 分片，沙盒零碎片残留；
/// 5. 单文件超过 10GB 硬限制时抛出 `hardLimitExceeded` 错误并阻断。
public actor ChunkWriter {
    /// 单块流式切片基准大小: 256KB (262,144 字节)
    public static let defaultChunkSize: Int = 262_144

    /// 单文件硬限制上限: 10GB (10,737,418,240 字节)
    public static let hardLimitBytes: Int64 = 10_737_418_240

    /// 传输会话标识
    public let sessionId: UUID
    /// 消息关联标识
    public let messageId: UUID
    /// 发送端设备标识 (已清洗)
    public let senderDeviceId: String
    /// 发送端设备名称
    public let senderName: String
    /// 原始文件名
    public let fileName: String
    /// 声明的文件总字节数
    public let expectedFileSize: Int64
    /// 预期的 SHA-256 哈希值 (若有)
    public let expectedSHA256: String?
    /// 是否为图片
    public let isImage: Bool
    /// 总分块数
    public let totalChunks: UInt32
    /// 沙盒临时文件 URL: <tempDir>/<sessionId>.tmp
    public let tempFileURL: URL
    /// 最终落盘目标文件 URL
    public let destinationURL: URL

    /// 已成功写入的字节数
    public private(set) var writtenBytes: Int64 = 0
    /// 最新写入的分块索引
    public private(set) var lastChunkIndex: UInt32 = 0
    /// 是否已成功落盘结束
    public private(set) var isCompleted: Bool = false
    /// 是否已中止/取消
    public private(set) var isCancelled: Bool = false

    private var fileHandle: FileHandle?
    private var hasher = SHA256()

    /// 构造文件分块写入器
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - messageId: 消息 ID
    ///   - senderDeviceId: 发送设备 ID
    ///   - senderName: 发送设备名
    ///   - fileName: 文件名
    ///   - expectedFileSize: 预期总字节数
    ///   - expectedSHA256: 预期 SHA-256 哈希 (可选)
    ///   - isImage: 是否为图片
    ///   - totalChunks: 声明的分块总数
    ///   - tempDirectory: 临时分片缓存目录
    ///   - destinationDirectory: 最终落盘目标目录
    /// - Throws: 超过 10GB 抛 `hardLimitExceeded`，沙盒操作受限抛 `securitySandboxDenied`
    public init(
        sessionId: UUID,
        messageId: UUID,
        senderDeviceId: String,
        senderName: String,
        fileName: String,
        expectedFileSize: Int64,
        expectedSHA256: String? = nil,
        isImage: Bool = false,
        totalChunks: UInt32 = 0,
        tempDirectory: URL,
        destinationDirectory: URL
    ) throws {
        // 单文件 > 10GB 硬限制阻断
        if expectedFileSize > Self.hardLimitBytes {
            throw EasySendError.hardLimitExceeded(size: expectedFileSize)
        }

        self.sessionId = sessionId
        self.messageId = messageId
        self.senderDeviceId = senderDeviceId
        self.senderName = senderName
        self.fileName = fileName
        self.expectedFileSize = expectedFileSize
        self.expectedSHA256 = expectedSHA256
        self.isImage = isImage
        self.totalChunks = totalChunks

        let tempURL = tempDirectory.appendingPathComponent("\(sessionId.uuidString).tmp")
        self.tempFileURL = tempURL

        // 计算目标文件名 (保留安全后缀，消息 ID 主名防冲突)
        let rawExt = (fileName as NSString).pathExtension
        let safeExt = rawExt
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "..", with: "")
        let finalFileName = safeExt.isEmpty ? messageId.uuidString : "\(messageId.uuidString).\(safeExt)"
        self.destinationURL = destinationDirectory.appendingPathComponent(finalFileName)

        // 确保临时目录存在
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        // 清理同名历史残卷
        if FileManager.default.fileExists(atPath: tempURL.path) {
            try? FileManager.default.removeItem(at: tempURL)
        }

        // 创建空白 .tmp 文件并打开写入句柄
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw EasySendError.securitySandboxDenied
        }

        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw EasySendError.securitySandboxDenied
        }
        self.fileHandle = handle
    }

    /// 写入一个切片数据 (流式 append)
    /// - Parameters:
    ///   - index: 分块序号
    ///   - data: 切片数据载荷
    public func writeChunk(index: UInt32, data: Data) throws {
        if isCancelled {
            throw EasySendError.transferAbortedCleaned
        }
        if isCompleted {
            throw EasySendError.networkInterrupted("会话已完成，无法追加写入")
        }

        // 累计超限 DoS 防护
        if writtenBytes + Int64(data.count) > expectedFileSize {
            cleanupTempFile()
            throw EasySendError.fileSizeExceedsLimit(size: writtenBytes + Int64(data.count), limit: expectedFileSize)
        }

        guard let fileHandle else {
            cleanupTempFile()
            throw EasySendError.networkInterrupted("写入句柄无效或已被关闭")
        }

        do {
            try fileHandle.seekToEnd()
            try fileHandle.write(contentsOf: data)
        } catch {
            cleanupTempFile()
            throw EasySendError.networkInterrupted("写入切片失败: \(error.localizedDescription)")
        }

        hasher.update(data: data)
        writtenBytes += Int64(data.count)
        lastChunkIndex = index
    }

    /// 完成写入：校验总字节数与 SHA-256，原子重命名/移动到目标路径
    /// - Parameter expectedSHA256: 额外的 SHA-256 预期值 (若入参提供则优先核验)
    /// - Returns: 最终落盘的目标文件 URL
    @discardableResult
    public func finish(expectedSHA256: String? = nil) throws -> URL {
        if isCancelled {
            cleanupTempFile()
            throw EasySendError.transferAbortedCleaned
        }
        if isCompleted {
            return destinationURL
        }

        // 校验接收字节完整性
        guard writtenBytes == expectedFileSize else {
            cleanupTempFile()
            throw EasySendError.networkInterrupted("接收文件字节不完整: 已接收 \(writtenBytes)/\(expectedFileSize) 字节")
        }

        // 同步刷新并安全关闭句柄
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil

        // 计算总 SHA-256
        let computedDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let targetSHA = expectedSHA256 ?? self.expectedSHA256

        if let target = targetSHA, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if target.caseInsensitiveCompare(computedDigest) != .orderedSame {
                cleanupTempFile()
                throw EasySendError.checksumMismatch
            }
        }

        // 确保目标父目录存在
        let targetDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        // 覆盖旧目标
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        // 原子重命名/移动
        do {
            try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)
        } catch {
            cleanupTempFile()
            throw EasySendError.networkInterrupted("原子落盘移动失败: \(error.localizedDescription)")
        }

        isCompleted = true
        return destinationURL
    }

    /// 中止或取消传输：立即物理删除 .tmp 临时文件，做到沙盒零残留
    public func cancel(reason: String? = nil) {
        isCancelled = true
        try? fileHandle?.close()
        fileHandle = nil
        cleanupTempFile()
    }

    /// 物理删除当前 session 对应的 .tmp 临时分片文件
    private func cleanupTempFile() {
        if FileManager.default.fileExists(atPath: tempFileURL.path) {
            try? FileManager.default.removeItem(at: tempFileURL)
        }
    }
}
