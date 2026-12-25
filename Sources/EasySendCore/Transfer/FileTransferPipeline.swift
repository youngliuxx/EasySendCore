import Foundation
import Network
import os

// MARK: - 流式传输事件通知

/// 流式传输事件回调契约
public enum TransferProgressEvent: Sendable, Equatable {
    case started(sessionId: UUID, totalBytes: Int64)
    case progress(sessionId: UUID, transferredBytes: Int64, bytesPerSecond: Double)
    case completed(sessionId: UUID, relativePath: String)
    case failed(sessionId: UUID, error: String)
}

// MARK: - 局域网大文件流式传输协议 DTO 契约

/// 局域网大文件流式传输协议 DTO 契约 (EasyFrame v2.0)
public enum FileTransferDTO {
    /// 0x01 / 0x09: 文件开始与预检元数据帧载荷
    public struct FileStartPayload: Codable, Sendable, Equatable {
        public let sessionId: UUID
        public let messageId: UUID
        public let senderDeviceId: String
        public let senderName: String
        public let fileName: String
        public let fileSize: Int64
        public let sha256: String
        public let isImage: Bool
        public let totalChunks: UInt32

        public init(
            sessionId: UUID,
            messageId: UUID,
            senderDeviceId: String,
            senderName: String,
            fileName: String,
            fileSize: Int64,
            sha256: String = "",
            isImage: Bool,
            totalChunks: UInt32
        ) {
            self.sessionId = sessionId
            self.messageId = messageId
            self.senderDeviceId = senderDeviceId
            self.senderName = senderName
            self.fileName = fileName
            self.fileSize = fileSize
            self.sha256 = sha256
            self.isImage = isImage
            self.totalChunks = totalChunks
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.sessionId = try container.decode(UUID.self, forKey: .sessionId)
            self.messageId = try container.decode(UUID.self, forKey: .messageId)
            self.senderDeviceId = try container.decode(String.self, forKey: .senderDeviceId)
            self.senderName = try container.decode(String.self, forKey: .senderName)
            self.fileName = try container.decode(String.self, forKey: .fileName)
            self.fileSize = try container.decode(Int64.self, forKey: .fileSize)
            self.sha256 = try container.decodeIfPresent(String.self, forKey: .sha256) ?? ""
            self.isImage = try container.decode(Bool.self, forKey: .isImage)
            self.totalChunks = try container.decode(UInt32.self, forKey: .totalChunks)
        }
    }

    /// 预检载荷类型别名
    public typealias PreflightPayload = FileStartPayload

    /// 0x02 / 0x0A: 256KB 分块载荷头 (二进制前缀封装: SessionId(16B) + ChunkIndex(4B Big-Endian) + Data)
    public struct ChunkHeader: Sendable, Equatable {
        public static let headerLength = 20
        public let sessionId: UUID
        public let chunkIndex: UInt32

        public init(sessionId: UUID, chunkIndex: UInt32) {
            self.sessionId = sessionId
            self.chunkIndex = chunkIndex
        }

        /// 将头部打包为 20 字节二进制数据
        public func encode() -> Data {
            var data = Data(capacity: Self.headerLength)
            var uuidBytes = sessionId.uuid
            withUnsafeBytes(of: &uuidBytes) { data.append(contentsOf: $0) }
            var index = chunkIndex.bigEndian
            withUnsafeBytes(of: &index) { data.append(contentsOf: $0) }
            return data
        }

        /// 从二进制数据中解码 20 字节头部及剩余二进制载荷
        public static func decode(from data: Data) -> (header: ChunkHeader, payload: Data)? {
            guard data.count >= headerLength else { return nil }

            let start = data.startIndex
            var uuidBytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            _ = withUnsafeMutableBytes(of: &uuidBytes) { dest in
                data.copyBytes(to: dest, from: start..<(start + 16))
            }
            let sessionId = UUID(uuid: uuidBytes)

            var bigEndianIndex: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &bigEndianIndex) { dest in
                data.copyBytes(to: dest, from: (start + 16)..<(start + 20))
            }
            let chunkIndex = UInt32(bigEndian: bigEndianIndex)

            let payload = data.subdata(in: (start + 20)..<data.endIndex)
            return (ChunkHeader(sessionId: sessionId, chunkIndex: chunkIndex), payload)
        }
    }

    /// 0x0C / 0x0B: 传输成功落盘确认载荷
    public struct FileCompletePayload: Codable, Sendable, Equatable {
        public let sessionId: UUID
        public let messageId: UUID
        public let sha256: String?

        public init(sessionId: UUID, messageId: UUID, sha256: String? = nil) {
            self.sessionId = sessionId
            self.messageId = messageId
            self.sha256 = sha256
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.sessionId = try container.decode(UUID.self, forKey: .sessionId)
            self.messageId = try container.decode(UUID.self, forKey: .messageId)
            self.sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        }
    }

    public typealias CompletePayload = FileCompletePayload

    /// 0x0D / 0x0C: 传输取消/中断信令载荷
    public struct FileCancelPayload: Codable, Sendable, Equatable {
        public let sessionId: UUID
        public let reason: String

        public init(sessionId: UUID, reason: String) {
            self.sessionId = sessionId
            self.reason = reason
        }
    }

    public typealias CancelPayload = FileCancelPayload

    /// 0x0B: 预检应答载荷
    public struct PreflightResponsePayload: Codable, Sendable, Equatable {
        public let sessionId: UUID
        public let accepted: Bool
        public let reason: String?

        public init(sessionId: UUID, accepted: Bool, reason: String? = nil) {
            self.sessionId = sessionId
            self.accepted = accepted
            self.reason = reason
        }
    }
}

// MARK: - 传输管道 Actor 契约

/// 256KB 流式传输管理 Actor 契约
public protocol FileTransferPipelineProtocol: Actor {
    /// 将一个本地文件排队发送至目标设备 (自定义帧发送闭包)
    func enqueueSend(
        fileURL: URL,
        messageId: UUID,
        to targetDeviceId: String,
        frameSender: @escaping @Sendable (EasyFrame) async throws -> Void
    ) async throws -> UUID

    /// 将一个本地文件排队发送至目标设备 (指定会话 ID 与自定义帧发送闭包)
    func enqueueSend(
        fileURL: URL,
        messageId: UUID,
        sessionId: UUID,
        to targetDeviceId: String,
        frameSender: @escaping @Sendable (EasyFrame) async throws -> Void
    ) async throws -> UUID

    /// 取消或中止指定传输任务 (立即物理清理 .tmp 临时文件)
    func cancelTransfer(sessionId: UUID) async

    /// 处理接收到的传输开始协商帧
    func handleIncomingStart(payload: FileTransferDTO.FileStartPayload) async throws

    /// 处理接收到的远端分块数据
    func handleIncomingChunk(header: FileTransferDTO.ChunkHeader, chunkData: Data) async throws

    /// 处理接收到的传输完成落盘帧
    @discardableResult
    func handleIncomingComplete(payload: FileTransferDTO.FileCompletePayload) async throws -> String

    /// 处理接收到的取消传输帧
    func handleIncomingCancel(payload: FileTransferDTO.FileCancelPayload) async
}

// MARK: - 流式分块传输与断网垃圾清理管道

/// 256KB 流式分块传输与断网垃圾清理管道
public actor FileTransferPipeline: FileTransferPipelineProtocol {
    private let logger = Logger(subsystem: "com.easysend.app", category: "Transfer")

    /// 单块流式传输分块大小严格锁定 256KB (262,144 字节)
    public static let chunkSize: Int = 262_144

    /// 单文件硬限制上限: 10GB (10,737,418,240 字节)
    public static let hardLimitBytes: Int64 = 10_737_418_240

    /// 底层沙盒基路径
    public let baseDirectory: URL
    /// 临时分片缓存目录: <baseDirectory>/Temp
    public let tempDirectory: URL
    /// 最终落盘媒体目录: <baseDirectory>/Media
    public let mediaDirectory: URL

    /// 本机设备标识
    public let currentDeviceId: String
    /// 本机设备名称
    public let currentDeviceName: String
    /// 进度事件 UI 广播节流间隔（80ms，约 12.5 FPS），防止高速传输时主线程高频重绘
    public static let progressBroadcastInterval: TimeInterval = 0.08

    /// 最小磁盘剩余空间保护门禁 (默认 1GB)
    public let minFreeDiskSpace: Int64

    /// 底层帧发送闭包定义
    public typealias FrameSender = @Sendable (EasyFrame) async throws -> Void

    // MARK: - 内部会话与并发状态管理

    private var activeWriters: [UUID: ChunkWriter] = [:]
    private var receiveMetrics: [UUID: ReceiveSessionMetrics] = [:]
    private var cancelledSessions: Set<UUID> = []

    private struct ReceiveSessionMetrics {
        let startedAt: CFAbsoluteTime
        let fileName: String
        let expectedSize: Int64
        var lastSampleAt: CFAbsoluteTime
        var lastProgressBroadcastAt: CFAbsoluteTime = 0
        var intervalBytes: Int64 = 0
        var intervalWriteMsSum: Double = 0.0
        var intervalWriteMsMax: Double = 0.0
        var intervalChunks: Int = 0
        var totalWriteMsSum: Double = 0.0
        var totalWriteMsMax: Double = 0.0
        var totalChunks: Int = 0
    }

    // 严格串行排队锁 (多文件发送必须强制进入串行排队，杜绝网络与磁盘争抢)
    private var isSending: Bool = false
    private var pendingSendContinuations: [CheckedContinuation<Void, Never>] = []

    // 进度事件观察订阅
    private var streamContinuations: [UUID: AsyncStream<TransferProgressEvent>.Continuation] = [:]
    private var observers: [UUID: @Sendable (TransferProgressEvent) -> Void] = [:]

    // 接收端消息通知回调
    public var onFileStartReceived: (@Sendable (_ messageId: UUID, _ sessionId: UUID, _ senderDeviceId: String, _ senderName: String, _ fileName: String, _ fileSize: Int64, _ isImage: Bool) -> Void)?
    public var onFileReceived: (@Sendable (_ messageId: UUID, _ senderDeviceId: String, _ senderName: String, _ fileName: String, _ fileSize: Int64, _ isImage: Bool, _ relativePath: String) -> Void)?

    public func setOnFileStartReceived(_ handler: (@Sendable (_ messageId: UUID, _ sessionId: UUID, _ senderDeviceId: String, _ senderName: String, _ fileName: String, _ fileSize: Int64, _ isImage: Bool) -> Void)?) {
        self.onFileStartReceived = handler
    }

    public func setOnFileReceived(_ handler: (@Sendable (_ messageId: UUID, _ senderDeviceId: String, _ senderName: String, _ fileName: String, _ fileSize: Int64, _ isImage: Bool, _ relativePath: String) -> Void)?) {
        self.onFileReceived = handler
    }

    // MARK: - 初始化

    public init(
        baseDirectory: URL? = nil,
        currentDeviceId: String = "",
        currentDeviceName: String = "",
        minFreeDiskSpace: Int64 = 1_073_741_824
    ) {
        let resolvedBase: URL
        if let baseDirectory {
            resolvedBase = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            resolvedBase = appSupport.appendingPathComponent("EasySend", isDirectory: true)
        }

        self.baseDirectory = resolvedBase
        self.tempDirectory = resolvedBase.appendingPathComponent("Temp", isDirectory: true)
        self.mediaDirectory = resolvedBase.appendingPathComponent("Media", isDirectory: true)
        self.currentDeviceId = currentDeviceId.isEmpty ? KeychainManager.getOrCreateDeviceId() : currentDeviceId
        self.currentDeviceName = currentDeviceName.isEmpty ? "EasySend Device" : currentDeviceName
        self.minFreeDiskSpace = minFreeDiskSpace

        // 确保目录结构存在
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: self.mediaDirectory, withIntermediateDirectories: true)

        // 启动时自动清理 Temp 下遗留的历史孤儿碎片
        Self.cleanUpTempDirectory(at: self.tempDirectory)
    }

    // MARK: - 进度流订阅

    /// 创建传输进度事件的 AsyncStream 订阅流
    public func makeProgressStream() -> AsyncStream<TransferProgressEvent> {
        let streamId = UUID()
        return AsyncStream<TransferProgressEvent> { continuation in
            self.streamContinuations[streamId] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeStream(id: streamId)
                }
            }
        }
    }

    /// 别名：遵循契约提供 subscribe
    public func subscribe() -> AsyncStream<TransferProgressEvent> {
        makeProgressStream()
    }

    /// 注册进度闭包观察者
    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (TransferProgressEvent) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    /// 移除进度观察者
    public func removeObserver(id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func removeStream(id: UUID) {
        streamContinuations.removeValue(forKey: id)
    }

    private func broadcast(_ event: TransferProgressEvent) {
        for continuation in streamContinuations.values {
            continuation.yield(event)
        }
        for observer in observers.values {
            observer(event)
        }
    }

    // MARK: - 发送端管道 (256KB 流式切块 & 串行排队)

    public func enqueueSend(
        fileURL: URL,
        messageId: UUID,
        to targetDeviceId: String,
        frameSender: @escaping FrameSender
    ) async throws -> UUID {
        try await enqueueSend(
            fileURL: fileURL,
            messageId: messageId,
            sessionId: UUID(),
            to: targetDeviceId,
            frameSender: frameSender
        )
    }

    public func enqueueSend(
        fileURL: URL,
        messageId: UUID,
        sessionId: UUID,
        to targetDeviceId: String,
        frameSender: @escaping FrameSender
    ) async throws -> UUID {
        // 串行排队获取锁
        let queueWaitStart = CFAbsoluteTimeGetCurrent()
        await acquireSendLock()
        let queueWaitMs = (CFAbsoluteTimeGetCurrent() - queueWaitStart) * 1000.0
        defer {
            releaseSendLock()
        }

        let sidShort = DiagnosticLogger.shortId(sessionId.uuidString)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let error = EasySendError.securitySandboxDenied
            DiagnosticLogger.shared.error(
                category: .transfer,
                event: "transfer.send_missing_file",
                fields: [("sid", sidShort), ("file", fileURL.lastPathComponent)]
            )
            broadcast(.failed(sessionId: sessionId, error: "待发送文件不存在: \(fileURL.path)"))
            throw error
        }

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let fileSize = (fileAttrs[.size] as? NSNumber)?.int64Value else {
            let error = EasySendError.securitySandboxDenied
            broadcast(.failed(sessionId: sessionId, error: "无法获取文件体积: \(fileURL.path)"))
            throw error
        }

        // 单文件超过 10GB 硬限制拦截 (NFR 5.3)
        if fileSize > Self.hardLimitBytes {
            let error = EasySendError.hardLimitExceeded(size: fileSize)
            DiagnosticLogger.shared.warning(
                category: .transfer,
                event: "transfer.send_hard_limit",
                fields: [("sid", sidShort), ("sizeBytes", "\(fileSize)")]
            )
            broadcast(.failed(sessionId: sessionId, error: error.localizedDescription))
            throw error
        }

        // 使用 ChunkReader 进行流式按块读取与 SHA-256 计算 (防 OOM)
        let reader = try ChunkReader(fileURL: fileURL, chunkSize: Self.chunkSize)
        let hashStart = CFAbsoluteTimeGetCurrent()
        let sha256 = try reader.computeSHA256()
        let preHashMs = (CFAbsoluteTimeGetCurrent() - hashStart) * 1000.0

        let fileName = reader.fileName
        let isImage = reader.isImage
        let totalChunks = reader.totalChunks
        let pipelineStart = CFAbsoluteTimeGetCurrent()

        DiagnosticLogger.shared.info(
            category: .transfer,
            event: "transfer.send_prehash",
            fields: [
                ("sid", sidShort),
                ("file", fileName),
                ("sizeBytes", "\(fileSize)"),
                ("chunks", "\(totalChunks)"),
                ("queueWaitMs", String(format: "%.1f", queueWaitMs)),
                ("preHashMs", String(format: "%.1f", preHashMs))
            ]
        )

        var didBroadcastFailed = false
        var streamStart = CFAbsoluteTimeGetCurrent()
        var totalSendMsSum = 0.0
        var totalSendMsMax = 0.0
        var totalChunksSent = 0
        var transferredBytes: Int64 = 0

        do {
            logger.info("准备发送文件 session=\(sessionId) name=\(fileName) size=\(fileSize) chunks=\(totalChunks)")
            broadcast(.started(sessionId: sessionId, totalBytes: fileSize))

            // 1. 发送 0x01 fileTransferPreflight 元数据帧
            let startPayload = FileTransferDTO.FileStartPayload(
                sessionId: sessionId,
                messageId: messageId,
                senderDeviceId: currentDeviceId,
                senderName: currentDeviceName,
                fileName: fileName,
                fileSize: fileSize,
                sha256: sha256,
                isImage: isImage,
                totalChunks: totalChunks
            )
            let startData = try JSONEncoder().encode(startPayload)
            try await frameSender(EasyFrame(type: .fileTransferPreflight, payload: startData))

            streamStart = CFAbsoluteTimeGetCurrent()
            let startTime = Date()
            var lastSampleTime = streamStart
            var lastProgressBroadcastAt: CFAbsoluteTime = 0
            var intervalBytes: Int64 = 0
            var intervalSendMsSum = 0.0
            var intervalSendMsMax = 0.0
            var intervalChunks = 0

            // 2. 流式发送 256KB 切片
            for try await chunk in reader.chunks() {
                // 传输中断与取消拦截
                if cancelledSessions.contains(sessionId) || Task.isCancelled {
                    let cancelPayload = FileTransferDTO.FileCancelPayload(sessionId: sessionId, reason: "发送已被用户取消")
                    if let cancelData = try? JSONEncoder().encode(cancelPayload) {
                        try? await frameSender(EasyFrame(type: .fileCancel, payload: cancelData))
                    }
                    didBroadcastFailed = true
                    DiagnosticLogger.shared.warning(
                        category: .transfer,
                        event: "transfer.send_summary",
                        fields: [
                            ("sid", sidShort),
                            ("status", "cancelled"),
                            ("file", fileName),
                            ("sentBytes", "\(transferredBytes)"),
                            ("sizeBytes", "\(fileSize)"),
                            ("preHashMs", String(format: "%.1f", preHashMs))
                        ]
                    )
                    broadcast(.failed(sessionId: sessionId, error: "传输已取消"))
                    throw EasySendError.transferAbortedCleaned
                }

                let header = FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: chunk.index)
                let encodedHeader = header.encode()
                var framePayload = Data(capacity: encodedHeader.count + chunk.data.count)
                framePayload.append(encodedHeader)
                framePayload.append(chunk.data)

                let chunkSendStart = CFAbsoluteTimeGetCurrent()
                try await frameSender(EasyFrame(type: .fileChunk, payload: framePayload))
                let chunkSendMs = (CFAbsoluteTimeGetCurrent() - chunkSendStart) * 1000.0

                let chunkLen = Int64(chunk.data.count)
                transferredBytes += chunkLen
                intervalBytes += chunkLen
                intervalSendMsSum += chunkSendMs
                intervalChunks += 1
                totalSendMsSum += chunkSendMs
                totalChunksSent += 1
                if chunkSendMs > intervalSendMsMax { intervalSendMsMax = chunkSendMs }
                if chunkSendMs > totalSendMsMax { totalSendMsMax = chunkSendMs }

                let now = CFAbsoluteTimeGetCurrent()
                let elapsed = Date().timeIntervalSince(startTime)
                let speed = elapsed > 0.0001 ? Double(transferredBytes) / elapsed : 0.0
                if now - lastSampleTime >= 2.0 {
                    let intervalSec = max(0.001, now - lastSampleTime)
                    let instantMBps = (Double(intervalBytes) / intervalSec) / (1024.0 * 1024.0)
                    let avgMBps = speed / (1024.0 * 1024.0)
                    let pct = fileSize > 0 ? (Double(transferredBytes) / Double(fileSize)) * 100.0 : 0.0
                    DiagnosticLogger.shared.info(
                        category: .transfer,
                        event: "transfer.send_sample",
                        fields: [
                            ("sid", sidShort),
                            ("sentMB", String(format: "%.1f", Double(transferredBytes) / (1024.0 * 1024.0))),
                            ("totalMB", String(format: "%.1f", Double(fileSize) / (1024.0 * 1024.0))),
                            ("pct", String(format: "%.1f%%", pct)),
                            ("instantMBps", String(format: "%.2f", instantMBps)),
                            ("avgMBps", String(format: "%.2f", avgMBps)),
                            ("sendMsAvg", String(format: "%.2f", intervalSendMsSum / Double(max(1, intervalChunks)))),
                            ("sendMsMax", String(format: "%.2f", intervalSendMsMax)),
                            ("chunkIdx", "\(chunk.index)"),
                            ("totalChunks", "\(totalChunks)")
                        ]
                    )
                    lastSampleTime = now
                    intervalBytes = 0
                    intervalSendMsSum = 0.0
                    intervalSendMsMax = 0.0
                    intervalChunks = 0
                }

                if now - lastProgressBroadcastAt >= Self.progressBroadcastInterval || transferredBytes >= fileSize {
                    lastProgressBroadcastAt = now
                    broadcast(.progress(sessionId: sessionId, transferredBytes: transferredBytes, bytesPerSecond: speed))
                }
            }

            // 终态前取消检测
            if cancelledSessions.contains(sessionId) || Task.isCancelled {
                let cancelPayload = FileTransferDTO.FileCancelPayload(sessionId: sessionId, reason: "发送已被用户取消")
                if let cancelData = try? JSONEncoder().encode(cancelPayload) {
                    try? await frameSender(EasyFrame(type: .fileCancel, payload: cancelData))
                }
                didBroadcastFailed = true
                broadcast(.failed(sessionId: sessionId, error: "传输已取消"))
                throw EasySendError.transferAbortedCleaned
            }

            // 校验完整性：严禁残卷发送 complete 帧
            guard transferredBytes == fileSize else {
                let cancelPayload = FileTransferDTO.FileCancelPayload(
                    sessionId: sessionId,
                    reason: "读取文件提前结束或发生错误: 已发送 \(transferredBytes)/\(fileSize) 字节"
                )
                if let cancelData = try? JSONEncoder().encode(cancelPayload) {
                    try? await frameSender(EasyFrame(type: .fileCancel, payload: cancelData))
                }
                let errorMsg = "文件读取中断: 已传输 \(transferredBytes)/\(fileSize) 字节"
                didBroadcastFailed = true
                broadcast(.failed(sessionId: sessionId, error: errorMsg))
                throw EasySendError.networkInterrupted(errorMsg)
            }

            // 3. 发送 0x0C fileTransferComplete 完成确认帧
            let completePayload = FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId, sha256: sha256)
            let completeData = try JSONEncoder().encode(completePayload)
            try await frameSender(EasyFrame(type: .fileTransferComplete, payload: completeData))

            let streamMs = max(0.1, (CFAbsoluteTimeGetCurrent() - streamStart) * 1000.0)
            let totalMs = max(0.1, (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000.0)
            let avgMBps = (Double(fileSize) / (streamMs / 1000.0)) / (1024.0 * 1024.0)
            DiagnosticLogger.shared.info(
                category: .transfer,
                event: "transfer.send_summary",
                fields: [
                    ("sid", sidShort),
                    ("status", "success"),
                    ("file", fileName),
                    ("sizeBytes", "\(fileSize)"),
                    ("totalMs", String(format: "%.1f", totalMs)),
                    ("queueWaitMs", String(format: "%.1f", queueWaitMs)),
                    ("preHashMs", String(format: "%.1f", preHashMs)),
                    ("streamMs", String(format: "%.1f", streamMs)),
                    ("avgMBps", String(format: "%.2f", avgMBps)),
                    ("sendMsAvg", String(format: "%.2f", totalSendMsSum / Double(max(1, totalChunksSent)))),
                    ("sendMsMax", String(format: "%.2f", totalSendMsMax))
                ]
            )

            logger.info("发送端完成推流 session=\(sessionId)")
            broadcast(.completed(sessionId: sessionId, relativePath: fileName))
            return sessionId
        } catch {
            if !didBroadcastFailed {
                didBroadcastFailed = true
                let streamMs = max(0.1, (CFAbsoluteTimeGetCurrent() - streamStart) * 1000.0)
                DiagnosticLogger.shared.error(
                    category: .transfer,
                    event: "transfer.send_summary",
                    fields: [
                        ("sid", sidShort),
                        ("status", "failed"),
                        ("file", fileName),
                        ("sentBytes", "\(transferredBytes)"),
                        ("sizeBytes", "\(fileSize)"),
                        ("streamMs", String(format: "%.1f", streamMs)),
                        ("preHashMs", String(format: "%.1f", preHashMs)),
                        ("err", error.localizedDescription)
                    ]
                )
                logger.error("发送端推流异常失败 session=\(sessionId): \(error.localizedDescription)")
                broadcast(.failed(sessionId: sessionId, error: error.localizedDescription))
            }
            throw error
        }
    }

    // MARK: - 接收端管道 (ChunkWriter 边收边写 .tmp & 异常抹除 & 原子落盘)

    public func handleIncomingStart(payload: FileTransferDTO.FileStartPayload) async throws {
        // 1. 单文件超过 10GB 硬限制阻断 (NFR 5.3)
        if payload.fileSize > Self.hardLimitBytes {
            let error = EasySendError.hardLimitExceeded(size: payload.fileSize)
            broadcast(.failed(sessionId: payload.sessionId, error: error.localizedDescription))
            throw error
        }

        // 2. 检查物理磁盘剩余空间 (防御 < 1GB)
        try checkDiskSpace(requiredBytes: payload.fileSize)

        // 3. 设备 ID 目录穿越防御清洗与沙盒安全校验
        let safeDeviceId = sanitizeDeviceId(payload.senderDeviceId)
        let targetDir = mediaDirectory.appendingPathComponent(safeDeviceId, isDirectory: true).standardizedFileURL
        let mediaBase = mediaDirectory.standardizedFileURL
        guard targetDir.path.hasPrefix(mediaBase.path) else {
            let errorMsg = "检测到非法目录穿越设备标识: \(payload.senderDeviceId)"
            logger.error("\(errorMsg)")
            broadcast(.failed(sessionId: payload.sessionId, error: errorMsg))
            throw EasySendError.securitySandboxDenied
        }

        // 清理同 sessionId 的历史遗留写入器
        if let existing = activeWriters.removeValue(forKey: payload.sessionId) {
            await existing.cancel(reason: "接收到重复会话建立请求")
        }

        // 创建专属 ChunkWriter
        let writer = try ChunkWriter(
            sessionId: payload.sessionId,
            messageId: payload.messageId,
            senderDeviceId: safeDeviceId,
            senderName: payload.senderName,
            fileName: payload.fileName,
            expectedFileSize: payload.fileSize,
            expectedSHA256: payload.sha256,
            isImage: payload.isImage,
            totalChunks: payload.totalChunks,
            tempDirectory: tempDirectory,
            destinationDirectory: targetDir
        )
        activeWriters[payload.sessionId] = writer
        let now = CFAbsoluteTimeGetCurrent()
        receiveMetrics[payload.sessionId] = ReceiveSessionMetrics(
            startedAt: now,
            fileName: payload.fileName,
            expectedSize: payload.fileSize,
            lastSampleAt: now
        )

        logger.info("接收端传输会话建立 session=\(payload.sessionId) size=\(payload.fileSize)")
        broadcast(.started(sessionId: payload.sessionId, totalBytes: payload.fileSize))
        onFileStartReceived?(
            payload.messageId,
            payload.sessionId,
            payload.senderDeviceId,
            payload.senderName,
            payload.fileName,
            payload.fileSize,
            payload.isImage
        )
    }

    public func handleIncomingChunk(header: FileTransferDTO.ChunkHeader, chunkData: Data) async throws {
        guard let writer = activeWriters[header.sessionId] else {
            logger.warning("收到未知或已取消会话的分块: \(header.sessionId)")
            throw EasySendError.networkInterrupted("未知传输会话: \(header.sessionId)")
        }

        let writeStart = CFAbsoluteTimeGetCurrent()
        do {
            try await writer.writeChunk(index: header.chunkIndex, data: chunkData)
        } catch {
            await cancelTransfer(sessionId: header.sessionId, reason: "分块写入失败: \(error.localizedDescription)")
            throw error
        }
        let writeMs = (CFAbsoluteTimeGetCurrent() - writeStart) * 1000.0

        let transferred = await writer.writtenBytes
        let now = CFAbsoluteTimeGetCurrent()
        var shouldBroadcastProgress = true
        var bytesPerSecond = 0.0
        if var metrics = receiveMetrics[header.sessionId] {
            metrics.intervalBytes += Int64(chunkData.count)
            metrics.intervalWriteMsSum += writeMs
            metrics.intervalChunks += 1
            metrics.totalWriteMsSum += writeMs
            metrics.totalChunks += 1
            if writeMs > metrics.intervalWriteMsMax { metrics.intervalWriteMsMax = writeMs }
            if writeMs > metrics.totalWriteMsMax { metrics.totalWriteMsMax = writeMs }

            let totalSec = max(0.001, now - metrics.startedAt)
            bytesPerSecond = Double(transferred) / totalSec

            if now - metrics.lastSampleAt >= 2.0 {
                let intervalSec = max(0.001, now - metrics.lastSampleAt)
                let instantMBps = (Double(metrics.intervalBytes) / intervalSec) / (1024.0 * 1024.0)
                let avgMBps = (Double(transferred) / totalSec) / (1024.0 * 1024.0)
                let pct = metrics.expectedSize > 0 ? (Double(transferred) / Double(metrics.expectedSize)) * 100.0 : 0.0
                DiagnosticLogger.shared.info(
                    category: .transfer,
                    event: "transfer.recv_sample",
                    fields: [
                        ("sid", DiagnosticLogger.shortId(header.sessionId.uuidString)),
                        ("recvMB", String(format: "%.1f", Double(transferred) / (1024.0 * 1024.0))),
                        ("totalMB", String(format: "%.1f", Double(metrics.expectedSize) / (1024.0 * 1024.0))),
                        ("pct", String(format: "%.1f%%", pct)),
                        ("instantMBps", String(format: "%.2f", instantMBps)),
                        ("avgMBps", String(format: "%.2f", avgMBps)),
                        ("writeMsAvg", String(format: "%.2f", metrics.intervalWriteMsSum / Double(max(1, metrics.intervalChunks)))),
                        ("writeMsMax", String(format: "%.2f", metrics.intervalWriteMsMax))
                    ]
                )
                metrics.lastSampleAt = now
                metrics.intervalBytes = 0
                metrics.intervalWriteMsSum = 0.0
                metrics.intervalWriteMsMax = 0.0
                metrics.intervalChunks = 0
            }

            if now - metrics.lastProgressBroadcastAt >= Self.progressBroadcastInterval || transferred >= metrics.expectedSize {
                metrics.lastProgressBroadcastAt = now
                shouldBroadcastProgress = true
            } else {
                shouldBroadcastProgress = false
            }
            receiveMetrics[header.sessionId] = metrics
        }

        if shouldBroadcastProgress {
            broadcast(.progress(sessionId: header.sessionId, transferredBytes: transferred, bytesPerSecond: bytesPerSecond))
        }
    }

    @discardableResult
    public func handleIncomingComplete(payload: FileTransferDTO.FileCompletePayload) async throws -> String {
        guard let writer = activeWriters.removeValue(forKey: payload.sessionId) else {
            logger.warning("收到未知会话的完成帧: \(payload.sessionId)")
            throw EasySendError.networkInterrupted("未知传输会话: \(payload.sessionId)")
        }

        let finishStart = CFAbsoluteTimeGetCurrent()
        let destinationURL: URL
        do {
            destinationURL = try await writer.finish(expectedSHA256: payload.sha256)
        } catch {
            receiveMetrics.removeValue(forKey: payload.sessionId)
            DiagnosticLogger.shared.error(
                category: .transfer,
                event: "transfer.recv_finish_fail",
                fields: [
                    ("sid", DiagnosticLogger.shortId(payload.sessionId.uuidString)),
                    ("err", error.localizedDescription)
                ]
            )
            broadcast(.failed(sessionId: payload.sessionId, error: "文件落盘失败: \(error.localizedDescription)"))
            throw error
        }
        let finishMs = (CFAbsoluteTimeGetCurrent() - finishStart) * 1000.0
        if let metrics = receiveMetrics.removeValue(forKey: payload.sessionId) {
            let totalMs = max(0.1, (CFAbsoluteTimeGetCurrent() - metrics.startedAt) * 1000.0)
            let avgMBps = (Double(metrics.expectedSize) / (totalMs / 1000.0)) / (1024.0 * 1024.0)
            DiagnosticLogger.shared.info(
                category: .transfer,
                event: "transfer.recv_summary",
                fields: [
                    ("sid", DiagnosticLogger.shortId(payload.sessionId.uuidString)),
                    ("status", "success"),
                    ("file", metrics.fileName),
                    ("sizeBytes", "\(metrics.expectedSize)"),
                    ("totalMs", String(format: "%.1f", totalMs)),
                    ("finishMs", String(format: "%.1f", finishMs)),
                    ("avgMBps", String(format: "%.2f", avgMBps)),
                    ("writeMsAvg", String(format: "%.2f", metrics.totalWriteMsSum / Double(max(1, metrics.totalChunks)))),
                    ("writeMsMax", String(format: "%.2f", metrics.totalWriteMsMax))
                ]
            )
        }

        let safeDeviceId = writer.senderDeviceId
        let fileName = destinationURL.lastPathComponent
        let relativePath = "Media/\(safeDeviceId)/\(fileName)"

        logger.info("接收端落盘完成 session=\(payload.sessionId) path=\(relativePath)")
        broadcast(.completed(sessionId: payload.sessionId, relativePath: relativePath))

        let senderName = writer.senderName
        let rawFileName = writer.fileName
        let fileSize = writer.expectedFileSize
        let isImage = writer.isImage

        onFileReceived?(
            payload.messageId,
            safeDeviceId,
            senderName,
            rawFileName,
            fileSize,
            isImage,
            relativePath
        )
        return relativePath
    }

    public func handleIncomingCancel(payload: FileTransferDTO.FileCancelPayload) async {
        await cancelTransfer(sessionId: payload.sessionId, reason: payload.reason)
    }

    public func cancelTransfer(sessionId: UUID) async {
        await cancelTransfer(sessionId: sessionId, reason: "用户主动取消传输")
    }

    /// 取消来自指定发送方设备的所有正在进行的接收会话 (例如底层连接突发断开时)
    public func cancelIncomingTransfers(from senderDeviceId: String) async {
        let cleanId = sanitizeDeviceId(senderDeviceId)
        var toCancel: [UUID] = []
        for (sessionId, writer) in activeWriters {
            if writer.senderDeviceId == cleanId {
                toCancel.append(sessionId)
            }
        }
        for sessionId in toCancel {
            await cancelTransfer(sessionId: sessionId, reason: "设备断开连接: \(senderDeviceId)")
        }
    }

    private func cancelTransfer(sessionId: UUID, reason: String) async {
        cancelledSessions.insert(sessionId)
        receiveMetrics.removeValue(forKey: sessionId)

        // 1. 若为接收中会话，通知 ChunkWriter 安全关闭句柄并物理删除 .tmp
        if let writer = activeWriters.removeValue(forKey: sessionId) {
            await writer.cancel(reason: reason)
        }

        // 2. 兜底清除沙盒 Temp 目录下对应的 <sessionId>.tmp 文件 (杜绝任何孤儿碎片)
        let tempFileURL = tempDirectory.appendingPathComponent("\(sessionId.uuidString).tmp")
        if FileManager.default.fileExists(atPath: tempFileURL.path) {
            try? FileManager.default.removeItem(at: tempFileURL)
        }

        DiagnosticLogger.shared.warning(
            category: .transfer,
            event: "transfer.cancelled",
            fields: [
                ("sid", DiagnosticLogger.shortId(sessionId.uuidString)),
                ("reason", reason)
            ]
        )
        logger.info("会话已取消并清理垃圾碎片 session=\(sessionId) reason=\(reason)")
        broadcast(.failed(sessionId: sessionId, error: reason))
    }

    /// 通用底层帧分发入口 (兼容 EasyFrame v2.0)
    public func handleIncomingFrame(_ frame: EasyFrame) async throws {
        let decoder = JSONDecoder()
        switch frame.type {
        case .fileTransferPreflight:
            let payload = try decoder.decode(FileTransferDTO.FileStartPayload.self, from: frame.payload)
            try await handleIncomingStart(payload: payload)
        case .fileChunk:
            guard let (header, chunkData) = FileTransferDTO.ChunkHeader.decode(from: frame.payload) else {
                throw EasySendError.networkInterrupted("分块数据帧解析失败: 帧头损坏")
            }
            try await handleIncomingChunk(header: header, chunkData: chunkData)
        case .fileTransferComplete:
            let payload = try decoder.decode(FileTransferDTO.FileCompletePayload.self, from: frame.payload)
            try await handleIncomingComplete(payload: payload)
        case .fileCancel:
            let payload = try decoder.decode(FileTransferDTO.FileCancelPayload.self, from: frame.payload)
            await handleIncomingCancel(payload: payload)
        default:
            logger.debug("忽略非文件传输帧: \(frame.type.rawValue)")
        }
    }

    // MARK: - 内部辅助方法

    private func acquireSendLock() async {
        if !isSending {
            isSending = true
            return
        }
        await withCheckedContinuation { continuation in
            pendingSendContinuations.append(continuation)
        }
    }

    private func releaseSendLock() {
        if !pendingSendContinuations.isEmpty {
            let next = pendingSendContinuations.removeFirst()
            next.resume()
        } else {
            isSending = false
        }
    }

    private func checkDiskSpace(requiredBytes: Int64) throws {
        guard minFreeDiskSpace > 0 else { return }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: tempDirectory.path),
           let freeSize = (attrs[.systemFreeSize] as? NSNumber)?.int64Value {
            if freeSize < minFreeDiskSpace || freeSize < requiredBytes {
                throw EasySendError.insufficientStorage(required: requiredBytes, available: freeSize)
            }
        }
    }

    private func sanitizeDeviceId(_ deviceId: String) -> String {
        var cleaned = deviceId
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." {
            cleaned = "unknown_device"
        }
        return cleaned
    }

    private static func cleanUpTempDirectory(at tempDir: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files where file.pathExtension == "tmp" {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
