import Foundation

/// EasyFrame 编解码错误类型
public enum EasyFrameError: Error, LocalizedError, Equatable, Sendable {
    /// 非法魔数头 (前缀不是 "ESND")
    case invalidMagicHeader(actual: [UInt8])
    /// 不受支持的协议版本号
    case unsupportedVersion(actual: UInt8, expected: UInt8)
    /// 未知未定义的帧类型
    case unknownFrameType(rawValue: UInt8)
    /// 负载尺寸超过单帧允许的最大安全上限
    case payloadTooLarge(size: UInt32, maxSize: UInt32)
    /// 报文损毁或截断异常
    case corruptedData(String)

    public var errorDescription: String? {
        switch self {
        case .invalidMagicHeader(let actual):
            let hex = actual.map { String(format: "%02X", $0) }.joined(separator: " ")
            return "Invalid magic header: [\(hex)], expected [45 53 4E 44] ('ESND')"
        case .unsupportedVersion(let actual, let expected):
            return "Unsupported protocol version: \(actual), expected \(expected)"
        case .unknownFrameType(let rawValue):
            return "Unknown frame type raw value: 0x\(String(format: "%02X", rawValue))"
        case .payloadTooLarge(let size, let maxSize):
            return "Payload size \(size) bytes exceeds maximum allowed \(maxSize) bytes"
        case .corruptedData(let details):
            return "Corrupted data: \(details)"
        }
    }
}

/// 局域网二进制通信协议流式编解码器 (EasyFrameCodec)
///
/// 核心特性：
/// 1. 严格防护粘包（Sticky Packet）与半包（Partial Packet），支持连续流式输入；
/// 2. 状态机明确追踪接收进度（Header 解析态与 Payload 累积态）；
/// 3. 对齐安全的数据拷贝（copyBytes），防范内存未对齐崩溃；
/// 4. 边界长度上限防护，防范内存暴涨与 OOM 拒绝服务攻击；
/// 5. 异常数据包快速失败并丢弃无效字节，避免流解析死锁。
public final class EasyFrameCodec: @unchecked Sendable {
    /// 默认单帧最大负载上限 (64 MB)
    public static let defaultMaxPayloadSize: UInt32 = 64 * 1024 * 1024

    /// 流式解码状态机状态
    public enum State: Sendable, Equatable {
        /// 正在等待 12 字节固定帧头
        case waitingForHeader
        /// 帧头已成功解析，正在等待累积完整的 Payload
        case waitingForPayload(
            expectedType: EasyFrame.FrameType,
            expectedLength: Int,
            version: UInt8,
            reserved: UInt16
        )
    }

    private let lock = NSLock()
    private var buffer = Data()
    private var internalState: State = .waitingForHeader
    public let maxPayloadSize: UInt32

    /// 初始化流式编解码器
    /// - Parameter maxPayloadSize: 单帧允许的最大负载字节数 (默认为 64MB)
    public init(maxPayloadSize: UInt32 = defaultMaxPayloadSize) {
        self.maxPayloadSize = maxPayloadSize
    }

    // MARK: - 静态编码 / 解码方法 (无状态一次性操作)

    /// 将 EasyFrame 打包编码为二进制流
    public static func encode(_ frame: EasyFrame) -> Data {
        let payloadCount = frame.payload.count
        var data = Data(capacity: EasyFrame.headerLength + payloadCount)

        // 1. Magic (4B: 0x45, 0x53, 0x4E, 0x44)
        data.append(contentsOf: EasyFrame.magicHeader)

        // 2. Version (1B: 0x02)
        data.append(frame.version)

        // 3. FrameType (1B)
        data.append(frame.type.rawValue)

        // 4. Reserved (2B, Big-Endian)
        var reservedBE = frame.reserved.bigEndian
        withUnsafeBytes(of: &reservedBE) { data.append(contentsOf: $0) }

        // 5. Payload Length (4B, Big-Endian)
        var lengthBE = UInt32(payloadCount).bigEndian
        withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }

        // 6. Payload Data (NB)
        if !frame.payload.isEmpty {
            data.append(frame.payload)
        }

        return data
    }

    /// 从可变数据缓冲区解码出一帧，并自动从缓冲区消费对应字节
    /// - Parameters:
    ///   - buffer: 包含流式字节的缓冲区 (解码成功后自动消费对应字节)
    ///   - maxPayloadSize: 单帧允许的最大负载字节数
    /// - Returns: 解码出的完整 EasyFrame，若数据不足构成完整帧则返回 nil
    /// - Throws: `EasyFrameError` (魔数非法、版本不支持、未知类型、载荷超限等)
    public static func decode(
        from buffer: inout Data,
        maxPayloadSize: UInt32 = defaultMaxPayloadSize
    ) throws -> EasyFrame? {
        guard !buffer.isEmpty else { return nil }

        // 1. 快速检查 Magic 前缀
        let magic = EasyFrame.magicHeader
        let checkCount = min(buffer.count, magic.count)
        let bufferPrefix = [UInt8](buffer[buffer.startIndex..<(buffer.startIndex + checkCount)])
        let expectedPrefix = [UInt8](magic.prefix(checkCount))

        if bufferPrefix != expectedPrefix {
            // 非法 Magic，快速失败并丢弃无效字节
            let actualBytes = [UInt8](buffer.prefix(min(buffer.count, magic.count)))

            // 1. 若后续存在完整 ESND 魔数，丢弃魔数之前的所有脏数据并重新对齐
            if let nextMagicRange = buffer.range(of: Data(magic)) {
                let removeCount = nextMagicRange.lowerBound - buffer.startIndex
                buffer.removeFirst(removeCount)
            } else {
                // 2. 检查尾部是否包含部分魔数前缀 (如以 0x45, 0x53 结尾)，保留合法前缀以待拼接
                var preservedPartial = false
                for len in stride(from: min(buffer.count, magic.count - 1), through: 1, by: -1) {
                    if Array(buffer.suffix(len)) == Array(magic.prefix(len)) {
                        let removeCount = buffer.count - len
                        buffer.removeFirst(removeCount)
                        preservedPartial = true
                        break
                    }
                }
                if !preservedPartial {
                    buffer.removeAll()
                }
            }

            throw EasyFrameError.invalidMagicHeader(actual: actualBytes)
        }

        // 2. 若数据不足 12 字节帧头，保持缓冲区并等待半包
        guard buffer.count >= EasyFrame.headerLength else {
            return nil
        }

        // 3. 读取并校验 Version
        let version = buffer[buffer.startIndex + 4]
        guard version == EasyFrame.currentVersion else {
            buffer.removeFirst(min(buffer.count, EasyFrame.headerLength))
            throw EasyFrameError.unsupportedVersion(actual: version, expected: EasyFrame.currentVersion)
        }

        // 4. 读取并校验 FrameType
        let rawType = buffer[buffer.startIndex + 5]
        guard let frameType = EasyFrame.FrameType(rawValue: rawType) else {
            buffer.removeFirst(min(buffer.count, EasyFrame.headerLength))
            throw EasyFrameError.unknownFrameType(rawValue: rawType)
        }

        // 5. 安全对齐读取 2 字节 Reserved
        var reservedBE: UInt16 = 0
        withUnsafeMutableBytes(of: &reservedBE) { dest in
            let start = buffer.startIndex + 6
            buffer.copyBytes(to: dest, from: start..<(start + 2))
        }
        let reserved = UInt16(bigEndian: reservedBE)

        // 6. 安全对齐读取 4 字节 PayloadLength (大端序)
        var lengthBE: UInt32 = 0
        withUnsafeMutableBytes(of: &lengthBE) { dest in
            let start = buffer.startIndex + 8
            buffer.copyBytes(to: dest, from: start..<(start + 4))
        }
        let payloadLength = UInt32(bigEndian: lengthBE)

        // 严格防护缓冲区尺寸边界，防范 OOM 攻击
        guard payloadLength <= maxPayloadSize else {
            buffer.removeFirst(min(buffer.count, EasyFrame.headerLength))
            throw EasyFrameError.payloadTooLarge(size: payloadLength, maxSize: maxPayloadSize)
        }

        // 7. 检查半包：缓冲区是否已接收完整 Payload
        let totalFrameSize = EasyFrame.headerLength + Int(payloadLength)
        guard buffer.count >= totalFrameSize else {
            return nil
        }

        // 8. 提取 Payload 并消费对应字节
        let payloadStart = buffer.startIndex + EasyFrame.headerLength
        let payloadEnd = payloadStart + Int(payloadLength)
        let payload: Data
        if payloadLength > 0 {
            payload = buffer.subdata(in: payloadStart..<payloadEnd)
        } else {
            payload = Data()
        }

        buffer.removeFirst(totalFrameSize)

        return EasyFrame(
            type: frameType,
            payload: payload,
            version: version,
            reserved: reserved
        )
    }

    /// 解码缓冲区内当前所有已完整到达的帧
    public static func decodeAll(
        from buffer: inout Data,
        maxPayloadSize: UInt32 = defaultMaxPayloadSize
    ) throws -> [EasyFrame] {
        var frames: [EasyFrame] = []
        while let frame = try decode(from: &buffer, maxPayloadSize: maxPayloadSize) {
            frames.append(frame)
        }
        return frames
    }

    // MARK: - 实例状态机方法 (流式会话生命周期)

    /// 追加/喂入新接收到的二进制流数据
    public func feed(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
    }

    /// 追加/喂入的同义便捷方法
    public func append(_ data: Data) {
        feed(data)
    }

    /// 尝试从当前内部缓冲区解码出下一个完整的 EasyFrame
    ///
    /// - Returns: 解码出的 EasyFrame，若数据不足或半包则返回 nil
    /// - Throws: `EasyFrameError` (魔数非法、版本不支持等)
    public func nextFrame() throws -> EasyFrame? {
        lock.lock()
        defer { lock.unlock() }

        do {
            let result = try Self.decode(from: &buffer, maxPayloadSize: maxPayloadSize)
            if result != nil {
                // 帧已完整提取并消费，状态回归等待下一帧头
                internalState = .waitingForHeader
            } else if buffer.count >= EasyFrame.headerLength {
                // 帧头已满足，但 Payload 尚未完整到达
                let rawType = buffer[buffer.startIndex + 5]
                let frameType = EasyFrame.FrameType(rawValue: rawType) ?? .unknown
                let version = buffer[buffer.startIndex + 4]

                var reservedBE: UInt16 = 0
                withUnsafeMutableBytes(of: &reservedBE) { dest in
                    let start = buffer.startIndex + 6
                    buffer.copyBytes(to: dest, from: start..<(start + 2))
                }
                let reserved = UInt16(bigEndian: reservedBE)

                var lengthBE: UInt32 = 0
                withUnsafeMutableBytes(of: &lengthBE) { dest in
                    let start = buffer.startIndex + 8
                    buffer.copyBytes(to: dest, from: start..<(start + 4))
                }
                let payloadLen = UInt32(bigEndian: lengthBE)

                internalState = .waitingForPayload(
                    expectedType: frameType,
                    expectedLength: Int(payloadLen),
                    version: version,
                    reserved: reserved
                )
            } else {
                internalState = .waitingForHeader
            }
            return result
        } catch {
            internalState = .waitingForHeader
            throw error
        }
    }

    /// 解码下一个完整帧 (nextFrame 的同义方法)
    public func decodeNext() throws -> EasyFrame? {
        try nextFrame()
    }

    /// 解码并提取当前缓冲区中所有可用的完整帧
    public func decodeAll() throws -> [EasyFrame] {
        lock.lock()
        defer { lock.unlock() }

        var frames: [EasyFrame] = []
        while let frame = try Self.decode(from: &buffer, maxPayloadSize: maxPayloadSize) {
            frames.append(frame)
        }
        internalState = .waitingForHeader
        return frames
    }

    /// 获取当前解码状态机所处状态
    public var state: State {
        lock.lock()
        defer { lock.unlock() }
        return internalState
    }

    /// 获取内部缓冲区当前累积的未解码字节数
    public var bufferedBytesCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buffer.count
    }

    /// 获取内部缓冲区当前的数据快照
    public var currentBuffer: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    /// 重置状态机并清空内部缓冲区
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        buffer.removeAll()
        internalState = .waitingForHeader
    }
}
