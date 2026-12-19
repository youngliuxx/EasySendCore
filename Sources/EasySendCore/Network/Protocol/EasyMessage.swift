import Foundation

/// 局域网传输层强类型消息体
public enum EasyMessage: Sendable, Equatable {
    case handshake(deviceId: String, deviceName: String, deviceType: PeerDevice.DeviceType)
    case text(id: UUID, text: String, senderName: String, senderDeviceId: String, timestamp: Date)
    case boardDelta(id: UUID, deltaData: Data, senderId: String)
    case ack(messageId: UUID)

    // 动态授权码配对协商消息
    case pairingRequest(id: UUID, senderDeviceId: String, senderName: String, senderType: PeerDevice.DeviceType)
    case pairingVerify(id: UUID, senderDeviceId: String, targetDeviceId: String, code: String)
    case pairingResult(id: UUID, success: Bool, message: String, deviceId: String, deviceName: String, deviceType: PeerDevice.DeviceType)

    /// 向后兼容的文本直发便捷工厂方法
    public static func text(id: UUID = UUID(), text: String, senderName: String, timestamp: Date = Date()) -> EasyMessage {
        .text(id: id, text: text, senderName: senderName, senderDeviceId: "", timestamp: timestamp)
    }

    // DTO 用于内部 JSON 序列化
    private struct HandshakeDTO: Codable {
        let deviceId: String
        let deviceName: String
        let deviceType: PeerDevice.DeviceType
    }

    private struct TextDTO: Codable {
        let id: UUID
        let text: String
        let senderName: String
        let senderDeviceId: String?
        let timestamp: Date
    }

    private struct BoardDeltaDTO: Codable {
        let id: UUID
        let deltaData: Data
        let senderId: String
    }

    private struct AckDTO: Codable {
        let messageId: UUID
    }

    private struct PairingRequestDTO: Codable {
        let id: UUID
        let senderDeviceId: String
        let senderName: String
        let senderType: PeerDevice.DeviceType
    }

    private struct PairingVerifyDTO: Codable {
        let id: UUID
        let senderDeviceId: String
        let targetDeviceId: String
        let code: String
    }

    private struct PairingResultDTO: Codable {
        let id: UUID
        let success: Bool
        let message: String
        let deviceId: String
        let deviceName: String
        let deviceType: PeerDevice.DeviceType
    }

    /// 将消息打包为对应的 EasyFrame
    public func toFrame() throws -> EasyFrame {
        let encoder = JSONEncoder()
        switch self {
        case .handshake(let deviceId, let deviceName, let deviceType):
            let payload = try encoder.encode(HandshakeDTO(deviceId: deviceId, deviceName: deviceName, deviceType: deviceType))
            return EasyFrame(type: .handshake, payload: payload)

        case .text(let id, let text, let senderName, let senderDeviceId, let timestamp):
            let payload = try encoder.encode(TextDTO(id: id, text: text, senderName: senderName, senderDeviceId: senderDeviceId, timestamp: timestamp))
            return EasyFrame(type: .textMessage, payload: payload)

        case .boardDelta(let id, let deltaData, let senderId):
            let payload = try encoder.encode(BoardDeltaDTO(id: id, deltaData: deltaData, senderId: senderId))
            return EasyFrame(type: .crdtSyncDelta, payload: payload)

        case .ack(let messageId):
            let payload = try encoder.encode(AckDTO(messageId: messageId))
            return EasyFrame(type: .fileTransferAck, payload: payload)

        case .pairingRequest(let id, let senderDeviceId, let senderName, let senderType):
            let payload = try encoder.encode(PairingRequestDTO(id: id, senderDeviceId: senderDeviceId, senderName: senderName, senderType: senderType))
            return EasyFrame(type: .pairingRequest, payload: payload)

        case .pairingVerify(let id, let senderDeviceId, let targetDeviceId, let code):
            let payload = try encoder.encode(PairingVerifyDTO(id: id, senderDeviceId: senderDeviceId, targetDeviceId: targetDeviceId, code: code))
            return EasyFrame(type: .pairingVerify, payload: payload)

        case .pairingResult(let id, let success, let message, let deviceId, let deviceName, let deviceType):
            let payload = try encoder.encode(PairingResultDTO(id: id, success: success, message: message, deviceId: deviceId, deviceName: deviceName, deviceType: deviceType))
            return EasyFrame(type: .pairingResult, payload: payload)
        }
    }

    /// 从 EasyFrame 解码为强类型消息
    public static func from(frame: EasyFrame) -> EasyMessage? {
        let decoder = JSONDecoder()
        do {
            switch frame.type {
            case .handshake:
                let dto = try decoder.decode(HandshakeDTO.self, from: frame.payload)
                return .handshake(deviceId: dto.deviceId, deviceName: dto.deviceName, deviceType: dto.deviceType)

            case .textMessage:
                let dto = try decoder.decode(TextDTO.self, from: frame.payload)
                return .text(id: dto.id, text: dto.text, senderName: dto.senderName, senderDeviceId: dto.senderDeviceId ?? "", timestamp: dto.timestamp)

            case .crdtSyncDelta:
                let dto = try decoder.decode(BoardDeltaDTO.self, from: frame.payload)
                return .boardDelta(id: dto.id, deltaData: dto.deltaData, senderId: dto.senderId)

            case .fileTransferAck:
                let dto = try decoder.decode(AckDTO.self, from: frame.payload)
                return .ack(messageId: dto.messageId)

            case .pairingRequest:
                let dto = try decoder.decode(PairingRequestDTO.self, from: frame.payload)
                return .pairingRequest(id: dto.id, senderDeviceId: dto.senderDeviceId, senderName: dto.senderName, senderType: dto.senderType)

            case .pairingVerify:
                let dto = try decoder.decode(PairingVerifyDTO.self, from: frame.payload)
                return .pairingVerify(id: dto.id, senderDeviceId: dto.senderDeviceId, targetDeviceId: dto.targetDeviceId, code: dto.code)

            case .pairingResult:
                let dto = try decoder.decode(PairingResultDTO.self, from: frame.payload)
                return .pairingResult(id: dto.id, success: dto.success, message: dto.message, deviceId: dto.deviceId, deviceName: dto.deviceName, deviceType: dto.deviceType)

            default:
                return nil
            }
        } catch {
            return nil
        }
    }
}
