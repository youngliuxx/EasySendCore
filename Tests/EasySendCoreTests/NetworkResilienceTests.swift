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

    @MainActor
    func testObtainConnectionEvictsTimedOutInFlightConnection() async throws {
        let service = DeviceDiscoveryService.shared
        let deviceId = "TIMEOUT1-2222-3333-4444-555555555555"
        let shortId = String(deviceId.prefix(8))
        service.start()
        defer {
            service.disconnectPeer(deviceId: deviceId)
            service.stop()
        }

        let nonexistentService = NWConnection(
            to: .service(
                name: "easysend-nonexistent-\(UUID().uuidString)",
                type: BonjourAdvertiser.serviceType,
                domain: "local",
                interface: nil
            ),
            using: BonjourBrowser.makeNetworkParameters()
        )
        let pendingConn = PeerConnection(connection: nonexistentService, direction: "outbound")
        service.registerConnectionForTesting(pendingConn, for: deviceId, inFlight: true)
        pendingConn.start()

        do {
            _ = try await service.obtainConnection(for: deviceId, timeout: 0.25)
            XCTFail("不可达黑洞地址应超时失败")
        } catch {
            // Expected timeout/failure
        }

        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertNil(service.activeConnections[deviceId], "超时后不应污染 activeConnections（完整 ID）")
        XCTAssertNil(service.activeConnections[shortId], "超时后不应污染 activeConnections（短 ID）")
        XCTAssertNil(service.inFlightConnections[deviceId], "超时后必须清除 inFlightConnections（完整 ID）")
        XCTAssertNil(service.inFlightConnections[shortId], "超时后必须清除 inFlightConnections（短 ID）")
        XCTAssertFalse(pendingConn.isValid, "超时后底层连接必须被取消关闭")
    }

    @MainActor
    func testRecoverDiscoveryEvictsNonReadyAndInFlightConnections() async throws {
        let service = DeviceDiscoveryService.shared
        let activeId = "STALEACT-1111-2222-3333-444444444444"
        let flightId = "STALEFLT-1111-2222-3333-444444444444"
        service.start()
        defer {
            service.disconnectPeer(deviceId: activeId)
            service.disconnectPeer(deviceId: flightId)
            service.stop()
        }

        let staleActive = PeerConnection(
            connection: NWConnection(
                to: .service(
                    name: "easysend-stale-active-\(UUID().uuidString)",
                    type: BonjourAdvertiser.serviceType,
                    domain: "local",
                    interface: nil
                ),
                using: BonjourBrowser.makeNetworkParameters()
            ),
            direction: "outbound"
        )
        let staleFlight = PeerConnection(
            connection: NWConnection(
                to: .service(
                    name: "easysend-stale-flight-\(UUID().uuidString)",
                    type: BonjourAdvertiser.serviceType,
                    domain: "local",
                    interface: nil
                ),
                using: BonjourBrowser.makeNetworkParameters()
            ),
            direction: "outbound"
        )
        service.registerConnectionForTesting(staleActive, for: activeId, inFlight: false)
        service.registerConnectionForTesting(staleFlight, for: flightId, inFlight: true)
        staleActive.start()
        staleFlight.start()

        service.recoverDiscoveryAfterNetworkChange(reason: "unit_test")
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertNil(service.activeConnections[activeId], "网络恢复应清理非 .ready 的 activeConnections")
        XCTAssertNil(service.inFlightConnections[flightId], "网络恢复应清空 inFlightConnections")
        XCTAssertFalse(staleActive.isValid, "被清理的旧连接应已取消")
        XCTAssertFalse(staleFlight.isValid, "被清理的在途连接应已取消")
    }

    @MainActor
    func testRevokeAuthorizationDisconnectsAndEvictsPeerConnections() async throws {
        let service = DeviceDiscoveryService.shared
        let manager = AuthorizedDeviceManager.shared
        let deviceId = "REVOKE01-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
        let shortId = String(deviceId.prefix(8))
        manager.clearAll()
        service.start()
        defer {
            service.disconnectPeer(deviceId: deviceId)
            manager.clearAll()
            service.stop()
        }

        manager.authorize(id: deviceId, name: "Peer To Revoke", deviceType: .mac)
        let activeConn = PeerConnection(
            connection: NWConnection(
                to: .service(
                    name: "easysend-revoke-active-\(UUID().uuidString)",
                    type: BonjourAdvertiser.serviceType,
                    domain: "local",
                    interface: nil
                ),
                using: BonjourBrowser.makeNetworkParameters()
            ),
            direction: "outbound"
        )
        let flightConn = PeerConnection(
            connection: NWConnection(
                to: .service(
                    name: "easysend-revoke-flight-\(UUID().uuidString)",
                    type: BonjourAdvertiser.serviceType,
                    domain: "local",
                    interface: nil
                ),
                using: BonjourBrowser.makeNetworkParameters()
            ),
            direction: "outbound"
        )
        service.registerConnectionForTesting(activeConn, for: deviceId, inFlight: false)
        service.registerConnectionForTesting(flightConn, for: deviceId, inFlight: true)
        activeConn.start()
        flightConn.start()

        manager.revoke(deviceId: deviceId)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertFalse(manager.isAuthorized(deviceId: deviceId))
        XCTAssertNil(service.activeConnections[deviceId], "吊销授信应移除 activeConnections（完整 ID）")
        XCTAssertNil(service.activeConnections[shortId], "吊销授信应移除 activeConnections（短 ID）")
        XCTAssertNil(service.inFlightConnections[deviceId], "吊销授信应移除 inFlightConnections（完整 ID）")
        XCTAssertNil(service.inFlightConnections[shortId], "吊销授信应移除 inFlightConnections（短 ID）")
        XCTAssertFalse(activeConn.isValid, "吊销授信应关闭活跃连接")
        XCTAssertFalse(flightConn.isValid, "吊销授信应关闭在途连接")
    }

    #if os(macOS)
    @MainActor
    func testMacSleepAndWakeLifecycleSuspendsAndResumesService() async throws {
        let service = DeviceDiscoveryService.shared
        service.stop()
        defer {
            service.stop()
        }

        service.start()
        let peerId = "SLEEP001-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
        let dummyConn = PeerConnection(
            connection: NWConnection(
                to: .service(
                    name: "easysend-sleep-dummy-\(UUID().uuidString)",
                    type: BonjourAdvertiser.serviceType,
                    domain: "local",
                    interface: nil
                ),
                using: BonjourBrowser.makeNetworkParameters()
            ),
            direction: "outbound"
        )
        service.registerConnectionForTesting(dummyConn, for: peerId, inFlight: true)
        dummyConn.start()

        service.handleSystemWillSleep()
        XCTAssertFalse(service.isRunning, "系统进入睡眠后应暂停发现服务")
        XCTAssertTrue(service.activeConnections.isEmpty, "系统睡眠应清空 activeConnections")
        XCTAssertTrue(service.inFlightConnections.isEmpty, "系统睡眠应清空 inFlightConnections")

        service.handleSystemDidWake(recoveryDelay: 0.05)
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertTrue(service.isRunning, "休眠前处于运行态的服务在唤醒后应自动恢复")

        service.stop()
        service.handleSystemWillSleep()
        service.handleSystemDidWake(recoveryDelay: 0.05)
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertFalse(service.isRunning, "休眠前已手动停止的服务在唤醒后不应误启动")
    }
    #endif
}
