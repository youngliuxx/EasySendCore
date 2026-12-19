import XCTest
@testable import EasySendCore

@MainActor
final class DeviceAliasTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        KeychainManager.resetForTesting()
    }

    override func tearDown() async throws {
        KeychainManager.resetForTesting()
        try await super.tearDown()
    }

    // MARK: - 1. 正常流：设置备注名“办公 Mac”，displayName 返回“办公 Mac”
    func testNormalDeviceAliasUpdate() throws {
        let testSuiteName = "test.easysend.devicealias.\(UUID().uuidString)"
        guard let userDefaults = UserDefaults(suiteName: testSuiteName) else {
            XCTFail("无法创建隔离 UserDefaults")
            return
        }
        defer { userDefaults.removePersistentDomain(forName: testSuiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: userDefaults, storageKey: "test_devices")
        let deviceId = "device-1234-uuid"
        let rawName = "Alice's MacBook Pro"

        manager.authorize(id: deviceId, name: rawName, deviceType: .mac)
        let initialDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertEqual(initialDevice.displayName, rawName)
        XCTAssertNil(initialDevice.customAlias)

        // 设置备注名“办公 Mac”
        let success = manager.updateAlias(deviceId: deviceId, newAlias: "办公 Mac")
        XCTAssertTrue(success, "有效备注名应更新成功")

        let updatedDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertEqual(updatedDevice.displayName, "办公 Mac")
        XCTAssertEqual(updatedDevice.customAlias, "办公 Mac")
        XCTAssertEqual(updatedDevice.rawBonjourName, rawName)

        // 验证持久化一致性 (重新初始化 AuthorizedDeviceManager)
        let reloadedManager = AuthorizedDeviceManager(userDefaults: userDefaults, storageKey: "test_devices")
        let reloadedDevice = try XCTUnwrap(reloadedManager.device(for: deviceId))
        XCTAssertEqual(reloadedDevice.displayName, "办公 Mac")
        XCTAssertEqual(reloadedDevice.customAlias, "办公 Mac")
    }

    // MARK: - 2. 异常边界 1：备注名设置为包含全空格，保存被阻断或回退为 Bonjour 原始名
    func testWhitespaceAliasBlockedAndFallback() throws {
        let testSuiteName = "test.easysend.devicealias.\(UUID().uuidString)"
        guard let userDefaults = UserDefaults(suiteName: testSuiteName) else {
            XCTFail("无法创建隔离 UserDefaults")
            return
        }
        defer { userDefaults.removePersistentDomain(forName: testSuiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: userDefaults, storageKey: "test_devices")
        let deviceId = "device-5678-uuid"
        let rawName = "Bob's iPhone"

        manager.authorize(id: deviceId, name: rawName, deviceType: .iphone)

        // 场景 1：初始状态下设置全空格字符串，保存被阻断，displayName 保持为 Bonjour 原始名
        let whitespaceBlocked = manager.updateAlias(deviceId: deviceId, newAlias: "     \t\n  ")
        XCTAssertFalse(whitespaceBlocked, "全空格字符串必须被阻断保存")

        var currentDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertEqual(currentDevice.displayName, rawName, "阻断后 displayName 必须保持为 Bonjour 原始名")
        XCTAssertNil(currentDevice.customAlias)

        // 场景 2：先设置有效备注名
        _ = manager.updateAlias(deviceId: deviceId, newAlias: "随身手机")
        currentDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertEqual(currentDevice.displayName, "随身手机")

        // 尝试用全空格修改已有有效备注名 -> 必须被阻断，维持原有有效备注名
        let secondWhitespaceBlocked = manager.updateAlias(deviceId: deviceId, newAlias: "   ")
        XCTAssertFalse(secondWhitespaceBlocked, "已存在有效备注时，全空格修改同样必须被阻断")

        currentDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertEqual(currentDevice.displayName, "随身手机", "阻断后维持原有有效备注名不变")

        // 场景 3：传 nil 表示主动清除备注名，回退为 Bonjour 原始名
        let clearSuccess = manager.updateAlias(deviceId: deviceId, newAlias: nil)
        XCTAssertTrue(clearSuccess, "传 nil 清除备注名应返回 true")

        currentDevice = try XCTUnwrap(manager.device(for: deviceId))
        XCTAssertNil(currentDevice.customAlias)
        XCTAssertEqual(currentDevice.displayName, rawName, "清除备注名后 displayName 必须回退为 Bonjour 原始名")
    }

    // MARK: - 3. 异常边界 2：多次调用 Keychain 获取 UUID 严格一致且不重复生成
    func testKeychainDeviceIdConsistency() async {
        // 多次单线程与并发调用
        let firstUUID = KeychainManager.getOrCreateDeviceId()
        XCTAssertFalse(firstUUID.isEmpty)
        XCTAssertNotNil(UUID(uuidString: firstUUID), "生成的设备标识必须是合法的 UUIDv4 格式")

        // 顺序连续调用 10 次
        for _ in 0..<10 {
            let nextUUID = KeychainManager.getOrCreateDeviceId()
            XCTAssertEqual(firstUUID, nextUUID, "多次调用 KeychainManager.getOrCreateDeviceId() 必须严格一致")
        }

        // 并发多任务调用 50 次
        await withTaskGroup(of: String.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    KeychainManager.getOrCreateDeviceId()
                }
            }
            for await uuid in group {
                XCTAssertEqual(firstUUID, uuid, "并发环境下获取的 UUID 必须保证严格一致且不重复生成")
            }
        }
    }

    #if os(macOS)
    // MARK: - 4. T-305: macOS 端重置缓存与 UserDefaults 后仍返回一致的硬件 IOPlatformUUID
    func testMacHardwareDeviceIdPersistsAcrossCacheAndDefaultsReset() {
        let firstUUID = KeychainManager.getOrCreateDeviceId()
        XCTAssertFalse(firstUUID.isEmpty)
        XCTAssertNotNil(UUID(uuidString: firstUUID), "macOS 硬件设备标识必须是合法 UUID")

        // 清空进程内缓存与 UserDefaults 降级键，模拟全新进程冷启动（不触碰 login.keychain）
        KeychainManager.resetForTesting()

        let secondUUID = KeychainManager.getOrCreateDeviceId()
        XCTAssertEqual(firstUUID, secondUUID, "macOS 端重置内存与 UserDefaults 后应仍返回一致的硬件 IOPlatformUUID")
    }
    #endif
}
