import XCTest
@testable import EasySendCore

final class PairingProtocolTests: XCTestCase {

    func testPairingRequestRoundTrip() throws {
        let msgId = UUID()
        let senderId = "sender-uuid-999"
        let senderName = "Mac Studio"

        let originalMsg = EasyMessage.pairingRequest(
            id: msgId,
            senderDeviceId: senderId,
            senderName: senderName,
            senderType: .mac
        )

        let frame = try originalMsg.toFrame()
        XCTAssertEqual(frame.type, .pairingRequest)

        var buffer = frame.encode()
        let decodedFrame = try EasyFrame.decode(from: &buffer)
        XCTAssertNotNil(decodedFrame)
        XCTAssertEqual(decodedFrame?.type, .pairingRequest)

        guard let decodedFrame, let restoredMsg = EasyMessage.from(frame: decodedFrame) else {
            XCTFail("消息解码失败")
            return
        }

        guard case .pairingRequest(let id, let sId, let sName, let sType) = restoredMsg else {
            XCTFail("消息还原类型错误")
            return
        }

        XCTAssertEqual(id, msgId)
        XCTAssertEqual(sId, senderId)
        XCTAssertEqual(sName, senderName)
        XCTAssertEqual(sType, .mac)
    }

    func testPairingVerifyRoundTrip() throws {
        let msgId = UUID()
        let senderId = "sender-uuid-888"
        let targetId = "target-uuid-777"
        let code = "654321"

        let originalMsg = EasyMessage.pairingVerify(
            id: msgId,
            senderDeviceId: senderId,
            targetDeviceId: targetId,
            code: code
        )

        let frame = try originalMsg.toFrame()
        XCTAssertEqual(frame.type, .pairingVerify)

        var buffer = frame.encode()
        let decodedFrame = try EasyFrame.decode(from: &buffer)
        XCTAssertNotNil(decodedFrame)
        XCTAssertEqual(decodedFrame?.type, .pairingVerify)

        guard let decodedFrame, let restoredMsg = EasyMessage.from(frame: decodedFrame) else {
            XCTFail("消息解码失败")
            return
        }

        guard case .pairingVerify(let id, let sId, let tId, let c) = restoredMsg else {
            XCTFail("消息还原类型错误")
            return
        }

        XCTAssertEqual(id, msgId)
        XCTAssertEqual(sId, senderId)
        XCTAssertEqual(tId, targetId)
        XCTAssertEqual(c, code)
    }

    func testPairingResultRoundTrip() throws {
        let msgId = UUID()
        let devId = "device-uuid-666"

        let originalMsg = EasyMessage.pairingResult(
            id: msgId,
            success: true,
            message: "配对成功",
            deviceId: devId,
            deviceName: "iPhone 16 Pro",
            deviceType: .iphone
        )

        let frame = try originalMsg.toFrame()
        XCTAssertEqual(frame.type, .pairingResult)

        var buffer = frame.encode()
        let decodedFrame = try EasyFrame.decode(from: &buffer)
        XCTAssertNotNil(decodedFrame)

        guard let decodedFrame, let restoredMsg = EasyMessage.from(frame: decodedFrame) else {
            XCTFail("消息解码失败")
            return
        }

        guard case .pairingResult(let id, let success, let msg, let dId, let dName, let dType) = restoredMsg else {
            XCTFail("消息还原类型错误")
            return
        }

        XCTAssertEqual(id, msgId)
        XCTAssertTrue(success)
        XCTAssertEqual(msg, "配对成功")
        XCTAssertEqual(dId, devId)
        XCTAssertEqual(dName, "iPhone 16 Pro")
        XCTAssertEqual(dType, .iphone)
    }

    func testPairingRateLimiter3StrikesLockout() async throws {
        let limiter = PairingRateLimiter(maxAllowedAttempts: 3, lockoutDuration: 300)
        let deviceId = "attacker-device"
        let expectedCode = "123456"

        // Attempt 1: Wrong code -> returns false
        let r1 = try await limiter.verifyPairingCode(senderDeviceId: deviceId, providedCode: "000000", expectedCode: expectedCode)
        XCTAssertFalse(r1)

        // Attempt 2: Wrong code -> returns false
        let r2 = try await limiter.verifyPairingCode(senderDeviceId: deviceId, providedCode: "111111", expectedCode: expectedCode)
        XCTAssertFalse(r2)

        // Attempt 3: Wrong code -> triggers lockout exception
        do {
            _ = try await limiter.verifyPairingCode(senderDeviceId: deviceId, providedCode: "222222", expectedCode: expectedCode)
            XCTFail("第 3 次输错应抛出限流异常")
        } catch EasySendError.pairingRateLimited(let retrySec) {
            XCTAssertEqual(retrySec, 300)
        }

        // Even with correct code during lockout -> still throws rate limited
        let isLocked = await limiter.isLocked(deviceId: deviceId)
        XCTAssertTrue(isLocked)
    }
}
