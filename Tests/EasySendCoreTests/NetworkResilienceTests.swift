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

    private final class LoopbackStateBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    private static func makeReadyLoopbackPeerConnection() async throws -> (NWListener, PeerConnection, PeerConnection) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "com.easysend.tests.loopback")

        let serverConnBox = LoopbackStateBox<(NWConnection?, CheckedContinuation<NWConnection, Error>?)>((nil, nil))
        listener.newConnectionHandler = { conn in
            let cont: CheckedContinuation<NWConnection, Error>? = serverConnBox.withLock { state in
                if let c = state.1 {
                    state.1 = nil
                    return c
                } else {
                    state.0 = conn
                    return nil
                }
            }
            cont?.resume(returning: conn)
        }

        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let resumedBox = LoopbackStateBox(false)
            listener.stateUpdateHandler = { state in
                let shouldResume = resumedBox.withLock { resumed -> Bool in
                    if resumed { return false }
                    switch state {
                    case .ready:
                        if listener.port != nil {
                            resumed = true
                            return true
                        }
                        return false
                    case .failed:
                        resumed = true
                        return true
                    default:
                        return false
                    }
                }
                guard shouldResume else { return }
                switch state {
                case .ready:
                    if let listenerPort = listener.port {
                        continuation.resume(returning: listenerPort)
                    }
                case .failed(let err):
                    continuation.resume(throwing: err)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        let clientNWConn = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        let clientPeer = PeerConnection(connection: clientNWConn, direction: "outbound")
        clientPeer.start()
        try await clientPeer.waitUntilReady(timeout: 3.0)

        let serverNWConn: NWConnection = try await withCheckedThrowingContinuation { continuation in
            let buffered: NWConnection? = serverConnBox.withLock { state in
                if let existing = state.0 {
                    state.0 = nil
                    return existing
                } else {
                    state.1 = continuation
                    return nil
                }
            }
            if let buffered {
                continuation.resume(returning: buffered)
            }
        }
        let serverPeer = PeerConnection(connection: serverNWConn, direction: "inbound")
        serverPeer.start()
        try await serverPeer.waitUntilReady(timeout: 3.0)

        return (listener, clientPeer, serverPeer)
    }

    @MainActor
    func testRegisterActiveConnectionMarksOfflineAuthorizedPeerOnline() async throws {
        let service = DeviceDiscoveryService.shared
        let manager = AuthorizedDeviceManager.shared
        let deviceId = "INBOUND1-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
        manager.clearAll()
        service.stop()
        service.start()

        let (listener, clientPeer, serverPeer) = try await Self.makeReadyLoopbackPeerConnection()
        defer {
            clientPeer.close()
            serverPeer.close()
            listener.cancel()
            service.disconnectPeer(deviceId: deviceId)
            manager.clearAll()
            service.stop()
        }

        manager.authorize(id: deviceId, name: "Peer A", deviceType: .mac)
        manager.updateDeviceStatus(deviceId: deviceId, isOnline: false)
        XCTAssertFalse(manager.device(for: deviceId)?.isOnline ?? true)
        XCTAssertTrue(service.nearbyDevices.isEmpty, "模拟 Bonjour 单向未发现对端")

        XCTAssertTrue(serverPeer.isReady && serverPeer.isViable)
        service.registerActiveConnection(serverPeer, for: deviceId)

        XCTAssertTrue(
            manager.device(for: deviceId)?.isOnline ?? false,
            "健康入站连接入池后应立即兜底点亮已授权设备在线状态"
        )
    }

    @MainActor
    func testTriggerRescanKeepsHealthyActiveConnection() async throws {
        let service = DeviceDiscoveryService.shared
        let manager = AuthorizedDeviceManager.shared
        let deviceId = "RESCAN01-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
        manager.clearAll()
        service.stop()
        service.start()

        let (listener, clientPeer, serverPeer) = try await Self.makeReadyLoopbackPeerConnection()
        defer {
            clientPeer.close()
            serverPeer.close()
            listener.cancel()
            service.disconnectPeer(deviceId: deviceId)
            manager.clearAll()
            service.stop()
        }

        manager.authorize(id: deviceId, name: "Peer Rescan", deviceType: .mac)
        service.registerActiveConnection(serverPeer, for: deviceId)
        XCTAssertTrue(service.activeConnections[deviceId] === serverPeer)

        service.triggerRescan()
        XCTAssertTrue(service.isRunning, "手动刷新应保持发现服务运行")
        XCTAssertTrue(service.activeConnections[deviceId] === serverPeer, "手动刷新不应切断健康活跃连接")
        XCTAssertTrue(serverPeer.isReady && serverPeer.isViable, "健康活跃连接在手动刷新后应保持可用")
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "设备在线状态应继续保持")
    }

    @MainActor
    func testHandleDiscoveredDevicesUpdateReconcilesPresence() async throws {
        let service = DeviceDiscoveryService.shared
        let manager = AuthorizedDeviceManager.shared
        let deviceId = "DISCOV01-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
        manager.clearAll()
        service.stop()
        service.start()
        defer {
            service.disconnectPeer(deviceId: deviceId)
            manager.clearAll()
            service.stop()
        }

        manager.authorize(id: deviceId, name: "Peer Disc", deviceType: .mac)
        manager.updateDeviceStatus(deviceId: deviceId, isOnline: false)

        let peer = PeerDevice(id: deviceId, name: "Peer Disc", deviceType: .mac, isOnline: true)
        let ep = NWEndpoint.service(name: "Peer Disc@DISCOV01", type: BonjourAdvertiser.serviceType, domain: "local", interface: nil)

        // 首次发现 -> 在线
        service.handleDiscoveredDevicesUpdate([peer], endpoints: [deviceId: ep])
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false)
        XCTAssertEqual(service.nearbyDevices.count, 1)

        // 消失后立即重现（宽限期内仍在线，不应崩溃且状态保持）
        service.handleDiscoveredDevicesUpdate([], endpoints: [:])
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false, "4s 宽限期内应暂保持在线")
        service.handleDiscoveredDevicesUpdate([peer], endpoints: [deviceId: ep])
        XCTAssertTrue(manager.device(for: deviceId)?.isOnline ?? false)
        XCTAssertEqual(service.nearbyDevices.count, 1)
    }

    func testPeerConnectionPipelinedSendAndReceiveBackpressureLoopbackTransfer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EasySendPipelineLoopback_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let senderBase = tempDir.appendingPathComponent("Sender")
        let receiverBase = tempDir.appendingPathComponent("Receiver")
        let sender = FileTransferPipeline(
            baseDirectory: senderBase,
            currentDeviceId: "sender-loopback",
            currentDeviceName: "Sender Mac"
        )
        let receiver = FileTransferPipeline(
            baseDirectory: receiverBase,
            currentDeviceId: "receiver-loopback",
            currentDeviceName: "Receiver Mac"
        )

        // 6MB = 24 个 256KB 分块（> receiveHighWatermark 16，确保触发背压暂停与恢复）
        let fileSize = 6 * 1024 * 1024
        let testFile = tempDir.appendingPathComponent("loopback_6mb.bin")
        var payload = Data(count: fileSize)
        payload.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<fileSize {
                ptr[i] = UInt8(i & 0xFF)
            }
        }
        try payload.write(to: testFile)
        let originalHash = try ChunkReader.computeSHA256(for: testFile)

        let (listener, clientPeer, serverPeer) = try await Self.makeReadyLoopbackPeerConnection()
        defer {
            clientPeer.close()
            serverPeer.close()
            listener.cancel()
        }

        let completedExp = expectation(description: "Receiver completes 6MB loopback transfer")
        let completedOnce = LoopbackStateBox(false)
        await receiver.addObserver { event in
            if case .completed = event {
                let shouldFulfill = completedOnce.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldFulfill {
                    completedExp.fulfill()
                }
            }
        }

        var continuationBox: AsyncStream<EasyFrame>.Continuation?
        let frameStream = AsyncStream<EasyFrame> { continuation in
            continuationBox = continuation
        }
        guard let frameContinuation = continuationBox else {
            XCTFail("无法创建接收帧流")
            return
        }

        serverPeer.setReceiveBackpressureEnabled(true)
        let receiveTask = Task.detached(priority: .userInitiated) {
            for await frame in frameStream {
                defer { serverPeer.markFrameConsumed() }
                try? await receiver.handleIncomingFrame(frame)
            }
        }
        serverPeer.onFrameReceived = { frame in
            frameContinuation.yield(frame)
        }
        serverPeer.onDisconnected = {
            frameContinuation.finish()
        }

        let messageId = UUID()
        _ = try await sender.enqueueSend(
            fileURL: testFile,
            messageId: messageId,
            to: "receiver-loopback",
            frameSender: { frame in
                if frame.type == .fileChunk {
                    try await clientPeer.sendPipelined(frame: frame, maxInFlight: 4)
                } else {
                    try await clientPeer.flushPipelinedSends()
                    try await clientPeer.send(frame: frame)
                }
            }
        )

        await fulfillment(of: [completedExp], timeout: 10.0)
        frameContinuation.finish()
        await receiveTask.value

        let receivedURL = receiverBase.appendingPathComponent("Media/sender-loopback/loopback_6mb.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: receivedURL.path))
        let receivedHash = try ChunkReader.computeSHA256(for: receivedURL)
        XCTAssertEqual(receivedHash, originalHash, "4x 流水线发送 + 接收端水位背压下 6MB 数据应严格有序且哈希完全一致")
    }
}
