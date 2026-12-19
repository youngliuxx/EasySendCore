import XCTest
import Network
@testable import EasySendCore

final class NetworkResilienceTests: XCTestCase {

    func testNetworkParametersConsistency() {
        let advertiserParams = BonjourAdvertiser.makeNetworkParameters()
        let browserParams = BonjourBrowser.makeNetworkParameters()

        XCTAssertTrue(advertiserParams.includePeerToPeer)
        XCTAssertTrue(browserParams.includePeerToPeer)
        XCTAssertTrue(advertiserParams.prohibitedInterfaceTypes?.contains(.cellular) ?? false)
        XCTAssertTrue(browserParams.prohibitedInterfaceTypes?.contains(.cellular) ?? false)

        let tcpOptions = advertiserParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
        XCTAssertNotNil(tcpOptions)
        XCTAssertTrue(tcpOptions?.enableKeepalive ?? false)
    }

    func testNetworkPathFingerprintDetectsVPNInterfaceAndStatusChanges() {
        let wifi = NetworkPathFingerprint.InterfaceSignature(name: "en0", kind: "wifi")
        let utun = NetworkPathFingerprint.InterfaceSignature(name: "utun4", kind: "other")

        let base = NetworkPathFingerprint(status: .satisfied, interfaces: [wifi])
        let same = NetworkPathFingerprint(status: .satisfied, interfaces: [wifi])
        let withVPN = NetworkPathFingerprint(status: .satisfied, interfaces: [wifi, utun])
        let unsatisfied = NetworkPathFingerprint(status: .unsatisfied, interfaces: [wifi])

        XCTAssertEqual(base, same)
        XCTAssertNotEqual(base, withVPN)
        XCTAssertNotEqual(withVPN, base)
        XCTAssertNotEqual(base, unsatisfied)
    }

    @MainActor
    func testOnlinePresenceTrackerKeepsOnlineDuringBriefDisappearance() async throws {
        let suiteName = "test.easysend.grace.reappear.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "grace_reappear")
        let deviceId = "peer-uuid-1234"
        manager.authorize(id: deviceId, name: "Test Mac", deviceType: .mac)

        let tracker = OnlinePresenceTracker(offlineGracePeriod: 0.25)

        // 模拟 VPN 切换瞬间 Bonjour 结果临时丢失
        tracker.reconcile(
            discoveredIds: [],
            healthyConnectionIds: [],
            ipMap: [:],
            manager: manager,
            onNewlyOnline: { _ in }
        )
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "宽限期内应保持在线")

        // 宽限期结束前重新发现
        try await Task.sleep(nanoseconds: 80_000_000)
        tracker.reconcile(
            discoveredIds: [deviceId],
            healthyConnectionIds: [],
            ipMap: [deviceId: "192.168.1.50"],
            manager: manager,
            onNewlyOnline: { _ in }
        )

        // 等过最初的宽限时间，确认旧任务已被取消，设备仍在线
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "宽限期内重新发现后不应下线")
        XCTAssertEqual(manager.device(for: deviceId)?.lastKnownIP, "192.168.1.50")
    }

    @MainActor
    func testOnlinePresenceTrackerMarksOfflineAfterGracePeriodExpires() async throws {
        let suiteName = "test.easysend.grace.expire.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "grace_expire")
        let deviceId = "peer-uuid-5678"
        manager.authorize(id: deviceId, name: "Test iPhone", deviceType: .iphone)

        let tracker = OnlinePresenceTracker(offlineGracePeriod: 0.15)
        tracker.reconcile(
            discoveredIds: [],
            healthyConnectionIds: [],
            ipMap: [:],
            manager: manager,
            onNewlyOnline: { _ in }
        )
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false)

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(manager.device(for: deviceId)?.isOnline ?? true, "超过宽限期且无活跃连接应正式转为离线")
    }

    @MainActor
    func testOnlinePresenceTrackerUsesHealthyConnectionFallback() async throws {
        let suiteName = "test.easysend.healthy.fallback.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "healthy_fallback")
        let deviceId = "peer-uuid-9012"
        manager.authorize(id: deviceId, name: "Test iPad", deviceType: .ipad)

        let tracker = OnlinePresenceTracker(offlineGracePeriod: 0.1)
        tracker.reconcile(
            discoveredIds: [],
            healthyConnectionIds: [deviceId],
            ipMap: [:],
            manager: manager,
            onNewlyOnline: { _ in }
        )

        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "存在健康活跃 TCP 连接时不应误判下线")
    }

    @MainActor
    func testOnlinePresenceTrackerResetCancelsPendingOfflineTasks() async throws {
        let suiteName = "test.easysend.grace.reset.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "grace_reset")
        let deviceId = "peer-uuid-reset"
        manager.authorize(id: deviceId, name: "Test Reset", deviceType: .mac)

        let tracker = OnlinePresenceTracker(offlineGracePeriod: 0.15)
        tracker.reconcile(
            discoveredIds: [],
            healthyConnectionIds: [],
            ipMap: [:],
            manager: manager,
            onNewlyOnline: { _ in }
        )
        tracker.reset()

        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "调用 reset 后待执行下线任务应被取消")
    }
}
