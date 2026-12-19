import Foundation

/// 局域网二进制通信协议帧 (EasyFrame Protocol v2.0)
///
/// 协议头格式 (总长度 12 字节):
/// ```text
///  0                   1                   2                   3
///  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |       Magic Header (4 Bytes: 0x45, 0x53, 0x4E, 0x44 "ESND")     |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |  Version (1B) |  FrameType(1B)|           Reserved (2B)       |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |                     Payload Length (4 Bytes, Big-Endian UInt32)|
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |                     Payload Data (N Bytes) ...                |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// ```
public struct EasyFrame: Sendable, Equatable {
    /// 4 字节魔数: "ESND" (0x45, 0x53, 0x4E, 0x44)
    public static let magicHeader: [UInt8] = [0x45, 0x53, 0x4E, 0x44]
    public static let magicBytes: [UInt8] = [0x45, 0x53, 0x4E, 0x44]

    /// 协议版本号: v2.0 (0x02)
    public static let currentVersion: UInt8 = 0x02

    /// 固定协议头长度: 12 字节
    public static let headerLength: Int = 12

    /// 帧类型枚举定义
    public enum FrameType: UInt8, Sendable, CaseIterable, Equatable {
        case fileTransferPreflight = 0x01 // 传输前预检 (携带文件名、大小、SHA256)
        case fileChunk             = 0x02 // 256KB 流式文件分片
        case fileTransferAck       = 0x03 // 文件分片确认或落盘完成确认
        case crdtSyncDelta         = 0x04 // CRDT 实时画板协同增量
        case pairingRequest        = 0x05 // 动态授权码配对请求
        case pairingResponse       = 0x06 // 配对响应与验证结果
        case heartbeat             = 0x07 // 局域网保活心跳
        case textMessage           = 0x08 // 文本聊天直发帧
        case ping                  = 0x09 // Ping 链路探测
        case pong                  = 0x0A // Pong 探测应答
        case filePreflightResponse = 0x0B // 预检回复 (接受 / 空间不足拒绝)
        case fileTransferComplete  = 0x0C // 文件全量接收完成帧
        case fileCancel            = 0x0D // 传输中断或主动取消信令
        case pairingVerify         = 0x0E // 动态授权码校验提交
        case pairingResult         = 0x0F // 动态授权码校验最终结果
        case handshake             = 0x10 // 局域网设备握手帧
        case crdtSyncState         = 0x11 // CRDT 实时画板全量状态握手与重连同步帧
        case unknown               = 0xFF // 未知类型占位

        // 便捷兼容别名
        public static let pairRequest: FrameType = .pairingRequest
        public static let pairVerify: FrameType = .pairingVerify
        public static let pairResult: FrameType = .pairingResult
    }

    /// 协议版本号
    public let version: UInt8

    /// 帧类型
    public let type: FrameType

    /// 2 字节保留字段 (默认 0x0000)
    public let reserved: UInt16

    /// 负载数据
    public let payload: Data

    /// 构造 EasyFrame 实例
    /// - Parameters:
    ///   - type: 帧类型
    ///   - payload: 负载二进制数据 (默认为空)
    ///   - version: 协议版本 (默认为当前版本 0x02)
    ///   - reserved: 保留字段 (默认为 0)
    public init(
        type: FrameType,
        payload: Data = Data(),
        version: UInt8 = currentVersion,
        reserved: UInt16 = 0
    ) {
        self.version = version
        self.type = type
        self.reserved = reserved
        self.payload = payload
    }

    /// 将当前帧编码为二进制流
    public func encode() -> Data {
        EasyFrameCodec.encode(self)
    }

    /// 从可变数据缓冲区解码出一帧，并自动从缓冲区消费对应字节
    public static func decode(from buffer: inout Data) throws -> EasyFrame? {
        try EasyFrameCodec.decode(from: &buffer)
    }
}
