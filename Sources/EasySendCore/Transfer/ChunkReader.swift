import Foundation
import CryptoKit

/// 256KB 文件流式分块读取器 (ChunkReader)
///
/// 架构契约 (ADR-05 & NFR 5.2):
/// 1. 基于 FileHandle 流式以固定 256KB (262,144 字节) 步进读取文件切片；
/// 2. SHA-256 增量流式计算，绝不对大文件执行全量 `Data(contentsOf:)` 读取，从物理上杜绝 OOM 崩溃；
/// 3. 单文件体积硬上限拦截 (10GB = 10,737,418,240 字节)，超限即刻阻断。
public final class ChunkReader: Sendable {
    /// 单块流式切片基准大小: 256KB (262,144 字节)
    public static let defaultChunkSize: Int = 262_144

    /// 单文件硬限制上限: 10GB (10,737,418,240 字节)
    public static let hardLimitBytes: Int64 = 10_737_418_240

    /// 待读取的文件 URL
    public let fileURL: URL
    /// 文件总字节数
    public let fileSize: Int64
    /// 分块大小
    public let chunkSize: Int
    /// 计算得出的总分块数
    public let totalChunks: UInt32
    /// 文件名
    public let fileName: String
    /// 是否为图片类型
    public let isImage: Bool

    /// 流式分块描述实体
    public struct Chunk: Sendable, Equatable {
        public let index: UInt32
        public let data: Data
        public let offset: Int64
        public let isLast: Bool

        public init(index: UInt32, data: Data, offset: Int64, isLast: Bool) {
            self.index = index
            self.data = data
            self.offset = offset
            self.isLast = isLast
        }
    }

    /// 构造文件切片读取器
    /// - Parameters:
    ///   - fileURL: 目标文件本地 URL
    ///   - chunkSize: 每次读取的切片字节数，默认为 256KB
    /// - Throws: 文件不存在抛 `securitySandboxDenied`，超过 10GB 抛 `hardLimitExceeded`
    public init(fileURL: URL, chunkSize: Int = defaultChunkSize) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw EasySendError.securitySandboxDenied
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw EasySendError.securitySandboxDenied
        }

        // 单文件超过 10GB 硬限制拦截
        if size > Self.hardLimitBytes {
            throw EasySendError.hardLimitExceeded(size: size)
        }

        self.fileURL = fileURL
        self.fileSize = size
        self.chunkSize = chunkSize
        self.totalChunks = size == 0 ? 0 : UInt32((size + Int64(chunkSize) - 1) / Int64(chunkSize))
        self.fileName = fileURL.lastPathComponent

        let ext = fileURL.pathExtension.lowercased()
        self.isImage = ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp"].contains(ext)
    }

    /// 流式异步生成分块切片
    public func chunks() -> AsyncThrowingStream<Chunk, Error> {
        AsyncThrowingStream { continuation in
            do {
                guard let handle = try? FileHandle(forReadingFrom: self.fileURL) else {
                    continuation.finish(throwing: EasySendError.securitySandboxDenied)
                    return
                }
                defer {
                    try? handle.close()
                }

                if self.fileSize == 0 {
                    continuation.finish()
                    return
                }

                var transferred: Int64 = 0
                var index: UInt32 = 0

                while transferred < self.fileSize {
                    if Task.isCancelled {
                        throw EasySendError.transferAbortedCleaned
                    }

                    let bytesToRead = min(self.chunkSize, Int(self.fileSize - transferred))
                    guard let chunkData = try handle.read(upToCount: bytesToRead), !chunkData.isEmpty else {
                        break
                    }

                    let chunk = Chunk(
                        index: index,
                        data: chunkData,
                        offset: transferred,
                        isLast: (transferred + Int64(chunkData.count)) >= self.fileSize
                    )
                    continuation.yield(chunk)

                    transferred += Int64(chunkData.count)
                    index += 1
                }

                guard transferred == self.fileSize else {
                    throw EasySendError.networkInterrupted("文件流式读取提前结束: \(transferred)/\(self.fileSize)")
                }

                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    /// 读取指定索引的分块切片
    public func readChunk(at index: UInt32) throws -> Chunk? {
        guard index < totalChunks else { return nil }
        let offset = UInt64(index) * UInt64(chunkSize)

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        try handle.seek(toOffset: offset)
        let bytesToRead = min(chunkSize, Int(fileSize - Int64(offset)))
        guard let chunkData = try handle.read(upToCount: bytesToRead) else { return nil }

        let isLast = (Int64(offset) + Int64(chunkData.count)) >= fileSize
        return Chunk(index: index, data: chunkData, offset: Int64(offset), isLast: isLast)
    }

    /// 流式计算文件的 SHA-256 摘要（十六进制小写格式）
    /// 逐块更新 CryptoKit.SHA256，不产生多余内存拷贝
    public static func computeSHA256(for fileURL: URL, chunkSize: Int = defaultChunkSize) throws -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw EasySendError.securitySandboxDenied
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw EasySendError.securitySandboxDenied
        }

        if size > Self.hardLimitBytes {
            throw EasySendError.hardLimitExceeded(size: size)
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: chunkSize)
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 实例便捷方法：计算当前文件的 SHA-256
    public func computeSHA256() throws -> String {
        try Self.computeSHA256(for: fileURL, chunkSize: chunkSize)
    }
}
