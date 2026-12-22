import Foundation
import os

/// 诊断日志级别
public enum DiagnosticLogLevel: String, Sendable, CaseIterable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

/// 诊断日志业务分类
public enum DiagnosticLogCategory: String, Sendable, CaseIterable {
    case lifecycle = "LIFE"
    case discovery = "DISC"
    case network = "NET"
    case connection = "CONN"
    case pairing = "PAIR"
    case transfer = "XFER"
    case liveboard = "BOARD"
    case interaction = "UI"
    case storage = "STOR"
}

/// 诊断日志空间占用统计
public struct DiagnosticLogStats: Sendable, Equatable {
    public let currentBytes: Int64
    public let previousBytes: Int64
    public let totalBytes: Int64
    public let maxTotalBytes: Int64

    public init(
        currentBytes: Int64,
        previousBytes: Int64,
        totalBytes: Int64,
        maxTotalBytes: Int64
    ) {
        self.currentBytes = currentBytes
        self.previousBytes = previousBytes
        self.totalBytes = totalBytes
        self.maxTotalBytes = maxTotalBytes
    }

    public var formattedUsage: String {
        "\(DiagnosticLogger.formatBytes(totalBytes)) / \(DiagnosticLogger.formatBytes(maxTotalBytes))"
    }
}

/// EasySend 全链路诊断日志引擎
/// - 严格双片轮转硬上限（默认 5.0 MB = 2.5 MB current + 2.5 MB previous）
/// - 独立串行 utility 队列异步写盘，调用端零阻塞，严禁干扰大文件测速
/// - 单条超长自动截断，防止单次异常打爆磁盘
/// - 独立存放于 <Application Support>/EasySend/Logs/，不受 2.0GB 媒体 LRU 淘汰影响
public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    /// 默认总容量硬上限: 5.0 MB (5,242,880 字节)
    public static let defaultMaxTotalBytes: Int64 = 5 * 1024 * 1024

    /// 单条日志 UTF-8 字节硬上限: 16 KB
    public static let maxSingleEntryBytes: Int = 16 * 1024

    public static let currentFileName = "easysend.current.log"
    public static let previousFileName = "easysend.previous.log"

    public let logsDirectoryURL: URL
    public let currentLogURL: URL
    public let previousLogURL: URL
    public let maxTotalBytes: Int64
    public let maxSegmentBytes: Int64
    public let mirrorToOSLog: Bool

    private let queue = DispatchQueue(label: "com.easysend.diagnostic.logger", qos: .utility)
    private let fileManager = FileManager.default
    private let timestampFormatter: ISO8601DateFormatter
    private let exportTimestampFormatter: DateFormatter

    // 以下可变状态严格仅在 serial queue 上访问
    private var currentHandle: FileHandle?
    private var currentFileSize: Int64 = 0

    // 各分类 os.Logger 缓存（不可变字典，线程安全）
    private let osLoggers: [DiagnosticLogCategory: Logger]

    public init(
        logsDirectoryURL: URL? = nil,
        maxTotalBytes: Int64 = DiagnosticLogger.defaultMaxTotalBytes,
        mirrorToOSLog: Bool = true
    ) {
        let clampedMax = max(2048, maxTotalBytes)
        self.maxTotalBytes = clampedMax
        self.maxSegmentBytes = max(1024, clampedMax / 2)
        self.mirrorToOSLog = mirrorToOSLog

        let resolvedDir: URL
        if let logsDirectoryURL {
            resolvedDir = logsDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            resolvedDir = appSupport
                .appendingPathComponent("EasySend", isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
        }
        self.logsDirectoryURL = resolvedDir
        self.currentLogURL = resolvedDir.appendingPathComponent(Self.currentFileName)
        self.previousLogURL = resolvedDir.appendingPathComponent(Self.previousFileName)

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        isoFormatter.timeZone = .current
        self.timestampFormatter = isoFormatter

        let exportFmt = DateFormatter()
        exportFmt.locale = Locale(identifier: "en_US_POSIX")
        exportFmt.dateFormat = "yyyyMMdd_HHmmss"
        self.exportTimestampFormatter = exportFmt

        var loggers: [DiagnosticLogCategory: Logger] = [:]
        for category in DiagnosticLogCategory.allCases {
            loggers[category] = Logger(subsystem: "com.easysend.app", category: category.rawValue)
        }
        self.osLoggers = loggers

        queue.async { [weak self] in
            self?.prepareStorageOnQueue()
        }
    }

    deinit {
        try? currentHandle?.close()
    }

    // MARK: - 同步非阻塞写入 API

    public func log(
        level: DiagnosticLogLevel,
        category: DiagnosticLogCategory,
        event: String,
        fields: [(String, String)] = []
    ) {
        let timestamp = Self.formatTimestamp(Date())
        let line = Self.formatLine(
            timestamp: timestamp,
            level: level,
            category: category,
            event: event,
            fields: fields
        )

        if mirrorToOSLog, let osLogger = osLoggers[category] {
            let msg = "[\(event)] \(Self.formatFields(fields))"
            switch level {
            case .debug:
                osLogger.debug("\(msg, privacy: .public)")
            case .info:
                osLogger.info("\(msg, privacy: .public)")
            case .warning:
                osLogger.warning("\(msg, privacy: .public)")
            case .error:
                osLogger.error("\(msg, privacy: .public)")
            }
        }

        let entryLimit = min(Self.maxSingleEntryBytes, Int(maxSegmentBytes))
        let payload = Self.encodeTruncatedUTF8(line, maxBytes: entryLimit)

        queue.async { [weak self] in
            self?.appendDataOnQueue(payload)
        }
    }

    public func debug(category: DiagnosticLogCategory, event: String, fields: [(String, String)] = []) {
        log(level: .debug, category: category, event: event, fields: fields)
    }

    public func info(category: DiagnosticLogCategory, event: String, fields: [(String, String)] = []) {
        log(level: .info, category: category, event: event, fields: fields)
    }

    public func warning(category: DiagnosticLogCategory, event: String, fields: [(String, String)] = []) {
        log(level: .warning, category: category, event: event, fields: fields)
    }

    public func error(category: DiagnosticLogCategory, event: String, fields: [(String, String)] = []) {
        log(level: .error, category: category, event: event, fields: fields)
    }

    // MARK: - 异步查询、导出与管理 API

    /// 等待当前队列中所有挂起的写入完成
    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                try? self?.currentHandle?.synchronize()
                continuation.resume()
            }
        }
    }

    /// 获取当前日志磁盘占用统计
    public func stats() async -> DiagnosticLogStats {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(
                        returning: DiagnosticLogStats(
                            currentBytes: 0,
                            previousBytes: 0,
                            totalBytes: 0,
                            maxTotalBytes: DiagnosticLogger.defaultMaxTotalBytes
                        )
                    )
                    return
                }
                let cur = self.fileSizeOnQueue(at: self.currentLogURL)
                let prev = self.fileSizeOnQueue(at: self.previousLogURL)
                continuation.resume(
                    returning: DiagnosticLogStats(
                        currentBytes: cur,
                        previousBytes: prev,
                        totalBytes: cur + prev,
                        maxTotalBytes: self.maxTotalBytes
                    )
                )
            }
        }
    }

    /// 按时间先后顺序读取最近日志行（支持分类与级别过滤）
    public func readRecentLines(
        maxLines: Int = 300,
        category: DiagnosticLogCategory? = nil,
        level: DiagnosticLogLevel? = nil
    ) async -> [String] {
        guard maxLines > 0 else { return [] }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let prevText = self.readTailUTF8OnQueue(from: self.previousLogURL, maxBytes: Int(self.maxSegmentBytes))
                let curText = self.readTailUTF8OnQueue(from: self.currentLogURL, maxBytes: Int(self.maxSegmentBytes))
                let combined = [prevText, curText].filter { !$0.isEmpty }.joined()
                var lines = combined.split(whereSeparator: \.isNewline).map(String.init)

                if let category {
                    let marker = "[\(category.rawValue)]"
                    lines = lines.filter { $0.contains(marker) }
                }
                if let level {
                    let marker = "[\(level.rawValue)]"
                    lines = lines.filter { $0.contains(marker) }
                }
                if lines.count > maxLines {
                    lines = Array(lines.suffix(maxLines))
                }
                continuation.resume(returning: lines)
            }
        }
    }

    /// 导出合并后的诊断日志（环境诊断头 + previous.log + current.log）至临时目录
    public func exportMergedLog(headerInfo: [String: String] = [:]) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(
                        domain: "DiagnosticLogger",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "日志引擎已释放"]
                    ))
                    return
                }
                do {
                    try? self.currentHandle?.synchronize()

                    let exportDir = self.fileManager.temporaryDirectory
                        .appendingPathComponent("EasySendLogExports", isDirectory: true)
                    try self.fileManager.createDirectory(at: exportDir, withIntermediateDirectories: true)

                    // 清理上次导出的遗留临时日志文件
                    if let existing = try? self.fileManager.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil) {
                        for item in existing where item.pathExtension == "log" {
                            try? self.fileManager.removeItem(at: item)
                        }
                    }

                    let fileName = "EasySend_Diagnostic_\(self.exportTimestampFormatter.string(from: Date())).log"
                    let exportURL = exportDir.appendingPathComponent(fileName)

                    guard self.fileManager.createFile(atPath: exportURL.path, contents: nil) else {
                        throw NSError(
                            domain: "DiagnosticLogger",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "无法创建导出日志文件"]
                        )
                    }

                    let outHandle = try FileHandle(forWritingTo: exportURL)
                    defer { try? outHandle.close() }

                    let curBytes = self.fileSizeOnQueue(at: self.currentLogURL)
                    let prevBytes = self.fileSizeOnQueue(at: self.previousLogURL)

                    var headerLines: [String] = []
                    headerLines.append("=== EasySend Diagnostic Log ===")
                    headerLines.append("exportedAt: \(Self.formatTimestamp(Date()))")
                    headerLines.append("easySendCoreVersion: \(EasySendCore.version)")
                    headerLines.append("logBytesCurrent: \(curBytes)")
                    headerLines.append("logBytesPrevious: \(prevBytes)")
                    headerLines.append("logBytesTotal: \(curBytes + prevBytes)")
                    headerLines.append("logMaxTotalBytes: \(self.maxTotalBytes)")
                    for key in headerInfo.keys.sorted() {
                        if let value = headerInfo[key] {
                            let cleanValue = value
                                .replacingOccurrences(of: "\r", with: " ")
                                .replacingOccurrences(of: "\n", with: " ")
                            headerLines.append("\(key): \(cleanValue)")
                        }
                    }
                    headerLines.append("===============================")
                    headerLines.append("")

                    if let headerData = headerLines.joined(separator: "\n").data(using: .utf8) {
                        try outHandle.write(contentsOf: headerData)
                    }

                    try self.streamCopyOnQueue(from: self.previousLogURL, to: outHandle)
                    try self.streamCopyOnQueue(from: self.currentLogURL, to: outHandle)
                    try? outHandle.synchronize()

                    continuation.resume(returning: exportURL)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 清空全部日志文件
    public func clearAll() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.closeCurrentHandleOnQueue()
                try? self.fileManager.removeItem(at: self.currentLogURL)
                try? self.fileManager.removeItem(at: self.previousLogURL)
                self.currentFileSize = 0
                continuation.resume()
            }
        }
    }

    // MARK: - 脱敏与格式化辅助函数

    /// 返回前 8 位短 ID（避免记录完整 UUID）
    public static func shortId(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "none" }
        return String(trimmed.prefix(8))
    }

    /// 格式化字节数为人类可读字符串
    public static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped < 1024 {
            return "\(clamped) B"
        } else if clamped < 1024 * 1024 {
            return String(format: "%.1f KB", Double(clamped) / 1024.0)
        } else {
            return String(format: "%.1f MB", Double(clamped) / (1024.0 * 1024.0))
        }
    }

    /// 清洗单值：防换行注入与空格断行
    public static func sanitizeValue(_ value: String) -> String {
        var cleaned = value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        if cleaned.isEmpty {
            return "\"\""
        }
        if cleaned.contains(" ") || cleaned.contains("=") || cleaned.contains("\"") {
            cleaned = cleaned.replacingOccurrences(of: "\"", with: "'")
            return "\"\(cleaned)\""
        }
        return cleaned
    }

    static func formatTimestamp(_ date: Date) -> String {
        // 使用 POSIX 线程安全日历组件拼接，避免多线程共享 DateFormatter 竞态
        let cal = Calendar(identifier: .gregorian)
        let tz = TimeZone.current
        let comps = cal.dateComponents(in: tz, from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let second = comps.second ?? 0
        let ms = (comps.nanosecond ?? 0) / 1_000_000
        let offsetSeconds = tz.secondsFromGMT(for: date)
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let absOffset = abs(offsetSeconds)
        let offH = absOffset / 3600
        let offM = (absOffset % 3600) / 60
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d%@%02d%02d",
            year, month, day, hour, minute, second, ms, sign, offH, offM
        )
    }

    static func formatFields(_ fields: [(String, String)]) -> String {
        guard !fields.isEmpty else { return "" }
        return fields.map { key, value in
            "\(key)=\(sanitizeValue(value))"
        }.joined(separator: " ")
    }

    static func formatLine(
        timestamp: String,
        level: DiagnosticLogLevel,
        category: DiagnosticLogCategory,
        event: String,
        fields: [(String, String)]
    ) -> String {
        let safeEvent = event
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let formattedFields = formatFields(fields)
        if formattedFields.isEmpty {
            return "\(timestamp) [\(level.rawValue)] [\(category.rawValue)] [\(safeEvent)]\n"
        } else {
            return "\(timestamp) [\(level.rawValue)] [\(category.rawValue)] [\(safeEvent)] \(formattedFields)\n"
        }
    }

    static func encodeTruncatedUTF8(_ string: String, maxBytes: Int) -> Data {
        let raw = Data(string.utf8)
        guard maxBytes > 0 else { return Data() }
        if raw.count <= maxBytes {
            return raw
        }
        let suffixData = Data("...[truncated]\n".utf8)
        guard maxBytes > suffixData.count else {
            return Data(raw.prefix(max(0, maxBytes - 1))) + Data("\n".utf8)
        }
        var cutIndex = maxBytes - suffixData.count
        // 回退到合法 UTF-8 字符起始边界
        while cutIndex > 0 && (raw[cutIndex] & 0xC0) == 0x80 {
            cutIndex -= 1
        }
        var result = Data(capacity: cutIndex + suffixData.count)
        result.append(contentsOf: raw.prefix(cutIndex))
        result.append(suffixData)
        return result
    }

    // MARK: - 串行队列内部 I/O 方法

    private func prepareStorageOnQueue() {
        try? fileManager.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)

        // 清理意外遗留的无关大文件，确保目录占用不突破 maxTotalBytes
        if let contents = try? fileManager.contentsOfDirectory(at: logsDirectoryURL, includingPropertiesForKeys: nil) {
            for item in contents {
                let name = item.lastPathComponent
                if name != Self.currentFileName && name != Self.previousFileName {
                    try? fileManager.removeItem(at: item)
                }
            }
        }

        let prevSize = fileSizeOnQueue(at: previousLogURL)
        if prevSize > maxSegmentBytes {
            try? fileManager.removeItem(at: previousLogURL)
        }

        let curSize = fileSizeOnQueue(at: currentLogURL)
        if curSize > maxSegmentBytes {
            // 启动自检发现 current 超限：直接截断保留尾部 maxSegmentBytes，保证严格 ≤ maxTotalBytes
            trimFileTailOnQueue(at: currentLogURL, maxBytes: Int(maxSegmentBytes))
        }

        currentFileSize = fileSizeOnQueue(at: currentLogURL)
        if fileManager.fileExists(atPath: currentLogURL.path) {
            currentHandle = try? FileHandle(forWritingTo: currentLogURL)
            _ = try? currentHandle?.seekToEnd()
        }
    }

    private func appendDataOnQueue(_ data: Data) {
        guard !data.isEmpty else { return }
        if !fileManager.fileExists(atPath: logsDirectoryURL.path) {
            try? fileManager.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)
        }

        // 若单条数据已接近上限，仍严格执行滚动以保证 total <= maxTotalBytes
        if currentFileSize + Int64(data.count) > maxSegmentBytes {
            rotateOnQueue()
        }

        if currentHandle == nil {
            if !fileManager.fileExists(atPath: currentLogURL.path) {
                guard fileManager.createFile(atPath: currentLogURL.path, contents: nil) else {
                    return
                }
                currentFileSize = 0
            }
            guard let handle = try? FileHandle(forWritingTo: currentLogURL) else {
                return
            }
            _ = try? handle.seekToEnd()
            currentHandle = handle
        }

        guard let handle = currentHandle else { return }
        do {
            try handle.write(contentsOf: data)
            currentFileSize += Int64(data.count)
        } catch {
            // 写失败时安全关闭句柄，下次写入重新打开
            closeCurrentHandleOnQueue()
        }
    }

    private func rotateOnQueue() {
        closeCurrentHandleOnQueue()

        if fileManager.fileExists(atPath: previousLogURL.path) {
            try? fileManager.removeItem(at: previousLogURL)
        }

        if fileManager.fileExists(atPath: currentLogURL.path) {
            if fileSizeOnQueue(at: currentLogURL) > 0 {
                do {
                    try fileManager.moveItem(at: currentLogURL, to: previousLogURL)
                } catch {
                    try? fileManager.removeItem(at: currentLogURL)
                }
            } else {
                try? fileManager.removeItem(at: currentLogURL)
            }
        }

        currentFileSize = 0
        if fileManager.createFile(atPath: currentLogURL.path, contents: nil) {
            currentHandle = try? FileHandle(forWritingTo: currentLogURL)
        }
    }

    private func closeCurrentHandleOnQueue() {
        try? currentHandle?.close()
        currentHandle = nil
    }

    private func fileSizeOnQueue(at url: URL) -> Int64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return 0
        }
        return size
    }

    private func trimFileTailOnQueue(at url: URL, maxBytes: Int) {
        let tail = readTailUTF8OnQueue(from: url, maxBytes: maxBytes)
        if let data = tail.data(using: .utf8) {
            try? data.write(to: url, options: .atomic)
        } else {
            try? Data().write(to: url, options: .atomic)
        }
    }

    private func readTailUTF8OnQueue(from url: URL, maxBytes: Int) -> String {
        guard fileManager.fileExists(atPath: url.path), maxBytes > 0 else { return "" }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }

        let size = fileSizeOnQueue(at: url)
        guard size > 0 else { return "" }

        let startOffset = size > Int64(maxBytes) ? UInt64(size - Int64(maxBytes)) : 0
        do {
            try handle.seek(toOffset: startOffset)
            let data = try handle.readToEnd() ?? Data()
            var sliced = data
            if startOffset > 0, let firstNewline = sliced.firstIndex(of: 0x0A) {
                sliced = sliced.suffix(from: sliced.index(after: firstNewline))
            }
            return String(decoding: sliced, as: UTF8.self)
        } catch {
            return ""
        }
    }

    private func streamCopyOnQueue(from sourceURL: URL, to destination: FileHandle) throws {
        guard fileManager.fileExists(atPath: sourceURL.path) else { return }
        let sourceHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? sourceHandle.close() }

        let bufferSize = 64 * 1024
        while true {
            guard let chunk = try sourceHandle.read(upToCount: bufferSize), !chunk.isEmpty else {
                break
            }
            try destination.write(contentsOf: chunk)
        }
    }
}
