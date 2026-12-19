import Combine
import XCTest
@testable import EasySendCore

@MainActor
final class PairingHandshakeTests: XCTestCase {

    override func setUp() async throws {
        await PairingRateLimiter.shared.resetAll()
        AuthorizedDeviceManager.shared.clearAll()
    }

    override func tearDown() async throws {
        await PairingRateLimiter.shared.resetAll()
        AuthorizedDeviceManager.shared.clearAll()
    }

    // MARK: - 1. 配对频控器 (PairingRateLimiter) 契约测试

    /// 正常流：输入正确 6 位授权码，校验通过并清空历史错误记录
    func testPairingRateLimiterCorrectCode() async throws {
        let senderId = "test_device_001"
        let expected = "849201"

        let success = try await PairingRateLimiter.shared.verifyPairingCode(
            senderDeviceId: senderId,
            providedCode: "849201",
            expectedCode: expected
        )
        XCTAssertTrue(success, "输入正确 6 位验证码应返回 true")

        let isLocked = await PairingRateLimiter.shared.isLocked(deviceId: senderId)
        XCTAssertFalse(isLocked, "验证成功后不应被锁定")

        let failedCount = await PairingRateLimiter.shared.getFailedAttempts(for: senderId)
        XCTAssertEqual(failedCount, 0, "验证成功后失败计数应归零")
    }

    /// 异常流：输错验证码 1~2 次返回 false，连续第 3 次触发 300s 频控锁定并抛出异常
    func testPairingRateLimiterWrongCodeAndLockout() async throws {
        let senderId = "test_device_attacker"
        let expected = "654321"

        // 第 1 次输错
        let res1 = try await PairingRateLimiter.shared.verifyPairingCode(
            senderDeviceId: senderId,
            providedCode: "111111",
            expectedCode: expected
        )
        XCTAssertFalse(res1, "第 1 次输错应返回 false 且不抛出异常")
        let count1 = await PairingRateLimiter.shared.getFailedAttempts(for: senderId)
        XCTAssertEqual(count1, 1)

        // 第 2 次输错
        let res2 = try await PairingRateLimiter.shared.verifyPairingCode(
            senderDeviceId: senderId,
            providedCode: "222222",
            expectedCode: expected
        )
        XCTAssertFalse(res2, "第 2 次输错应返回 false 且不抛出异常")
        let count2 = await PairingRateLimiter.shared.getFailedAttempts(for: senderId)
        XCTAssertEqual(count2, 2)

        // 第 3 次输错：触发锁定
        do {
            _ = try await PairingRateLimiter.shared.verifyPairingCode(
                senderDeviceId: senderId,
                providedCode: "333333",
                expectedCode: expected
            )
            XCTFail("第 3 次输错必须抛出 EasySendError.pairingRateLimited 异常")
        } catch let EasySendError.pairingRateLimited(retryAfterSeconds) {
            XCTAssertEqual(retryAfterSeconds, 300, "连续输错 3 次应锁定 300 秒")
        } catch {
            XCTFail("抛出的错误类型不正确: \(error)")
        }

        let isLocked = await PairingRateLimiter.shared.isLocked(deviceId: senderId)
        XCTAssertTrue(isLocked, "第 3 次输错后设备应处于锁定状态")
    }

    // MARK: - 2. 已授权设备管理 (AuthorizedDeviceManager) 状态与在线修复测试

    /// 核心修复测试：新授权设备或更新已有设备时，isOnline 必须强制置为 true，防止单聊输入框被误锁
    func testAuthorizedDeviceManagerOnlineStatus() throws {
        let manager = AuthorizedDeviceManager.shared
        let fullUUID = "550e8400-e29b-41d4-a716-446655440000"
        let shortId = "550e8400"

        // 1. 首次授权
        manager.authorize(
            id: fullUUID,
            name: "Alice's MacBook Pro",
            deviceType: .mac,
            lastKnownIP: "192.168.1.100"
        )

        let dev = manager.device(for: fullUUID)
        XCTAssertNotNil(dev)
        XCTAssertTrue(dev?.isOnline == true, "新授权设备必须立即点亮为在线 (isOnline = true)")
        XCTAssertTrue(manager.isAuthorized(deviceId: fullUUID))
        XCTAssertTrue(manager.isAuthorized(deviceId: shortId), "支持短 ID 前缀兼容判定授权")

        // 2. 模拟 App 重新启动场景：缓存设备从持久化恢复为离线
        manager.updateDeviceStatus(deviceId: fullUUID, isOnline: false)
        XCTAssertFalse(manager.device(for: fullUUID)?.isOnline == true)

        // 3. 再次配对或握手刷新授权：必须强制将离线恢复为在线
        manager.authorize(
            id: fullUUID,
            name: "Alice's MacBook Pro",
            deviceType: .mac,
            lastKnownIP: "192.168.1.101"
        )

        let refreshed = manager.device(for: fullUUID)
        XCTAssertTrue(refreshed?.isOnline == true, "再次授权或更新既有设备时，isOnline 必须被重新激活为 true")
        XCTAssertEqual(refreshed?.lastKnownIP, "192.168.1.101")
    }

    /// 核心修复测试：支持从 8 位短 ID 平滑升级为 36 位完整 UUID
    func testAuthorizedDeviceIdUpgrade() throws {
        let manager = AuthorizedDeviceManager.shared
        let shortId = "ABCDEF12"
        let fullUUID = "ABCDEF12-3456-7890-ABCD-EF1234567890"

        // 先通过 Bonjour 实例名记录短 ID
        manager.authorize(
            id: shortId,
            name: "Bob's iPhone",
            deviceType: .iphone
        )
        XCTAssertEqual(manager.authorizedDevices.count, 1)
        XCTAssertEqual(manager.authorizedDevices.first?.id, shortId)

        // 配对结果返回 36 位完整 UUID，应升级既有记录而非追加重复记录
        manager.authorize(
            id: fullUUID,
            name: "Bob's iPhone",
            deviceType: .iphone,
            lastKnownIP: "192.168.1.150"
        )

        XCTAssertEqual(manager.authorizedDevices.count, 1, "升级 ID 时不应产生重复设备记录")
        XCTAssertEqual(manager.authorizedDevices.first?.id, fullUUID, "记录的主键 ID 应升级为完整 36 位 UUID")
        XCTAssertTrue(manager.authorizedDevices.first?.isOnline == true)
        XCTAssertEqual(manager.authorizedDevices.first?.lastKnownIP, "192.168.1.150")
    }

    // MARK: - 3. 弹窗状态与会话生命周期保护测试

    /// 核心修复测试：SwiftUI 隐式重绘触发 activePairingSheet = nil 时，不得误杀接收端的配对会话
    func testActivePairingSheetDoesNotPrematurelyWipeSession() async {
        let service = DeviceDiscoveryService.shared

        // 模拟接收方收到配对请求
        let incoming = IncomingPairingSession(
            requestId: UUID(),
            senderDeviceId: "test_sender_uuid_123",
            senderName: "Alice",
            senderType: .iphone,
            authCode: "123456"
        )
        service.incomingPairingSession = incoming

        // 此时 activePairingSheet 应呈现为 .display
        if case .display(let sess) = service.activePairingSheet {
            XCTAssertEqual(sess.authCode, "123456")
        } else {
            XCTFail("activePairingSheet 应处于 .display 状态")
        }

        // 模拟 SwiftUI 视图刷新微调向 binding 赋 nil
        service.activePairingSheet = nil

        // 关键断言：会话不应被隐式 Setter 误杀！
        XCTAssertNotNil(service.incomingPairingSession, "SwiftUI 隐式赋 nil 时不得提前清除 incomingPairingSession")
        XCTAssertEqual(service.incomingPairingSession?.authCode, "123456")

        // 只有显式用户点击取消/拒绝时才真正清理
        service.rejectIncomingPairing()
        XCTAssertNil(service.incomingPairingSession, "用户明确拒绝后 incomingPairingSession 应被安全清理")
    }

    // MARK: - 4. 配对授权实时响应式观测测试

    /// 核心回归测试：调用 authorize 后，ObservableObject 的 authorizedDevices 与未授权列表过滤判定必须立即触发变更通知
    func testAuthorizeUpdatesObservationAndFiltersUnauthorizedPeers() {
        let manager = AuthorizedDeviceManager.shared
        let fullUUID = "11223344-5566-7788-99AA-BBCCDDEEFF00"
        let shortPeer = PeerDevice(id: "11223344", name: "iPhone", deviceType: .iphone, isOnline: true)
        let lock = NSLock()
        var didObserveChange = false
        let cancellable = manager.objectWillChange.sink { _ in
            lock.lock()
            didObserveChange = true
            lock.unlock()
        }
        defer { cancellable.cancel() }

        let authorizedCount = manager.authorizedDevices.count
        XCTAssertEqual(authorizedCount, 0)
        let initiallyFiltered = [shortPeer].filter { !manager.isAuthorized(deviceId: $0.id) }

        XCTAssertEqual(initiallyFiltered.count, 1, "授权前对端应处于待配对列表")
        lock.lock()
        XCTAssertFalse(didObserveChange)
        lock.unlock()

        // 模拟配对成功后写入已授权设备
        manager.authorize(
            id: fullUUID,
            name: "iPhone",
            deviceType: .iphone,
            lastKnownIP: "192.168.1.88"
        )

        lock.lock()
        let observed = didObserveChange
        lock.unlock()
        XCTAssertTrue(
            observed,
            "authorize 写入后必须立即触发 ObservableObject 变更回调以驱动侧边栏刷新"
        )

        let afterAuthorizeFiltered = [shortPeer].filter { !manager.isAuthorized(deviceId: $0.id) }
        XCTAssertTrue(afterAuthorizeFiltered.isEmpty, "授权后对端必须立即从待配对列表中过滤移除")
        XCTAssertEqual(manager.authorizedDevices.count, 1)
        XCTAssertTrue(manager.authorizedDevices.first?.isOnline == true)
    }
}
