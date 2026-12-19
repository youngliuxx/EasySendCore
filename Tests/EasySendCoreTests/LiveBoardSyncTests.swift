import XCTest
@testable import EasySendCore

@MainActor
final class LiveBoardSyncTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveBoardSyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testAuthorizedDeviceManagerSyncOnlineStatusReturnsNewlyOnlineTransitionsOnly() {
        let defaultsSuite = "com.easysend.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: defaultsSuite) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "test_devices")
        manager.authorize(id: "peer-1111-aaaa", name: "MacBook", deviceType: .mac)
        manager.authorize(id: "peer-2222-bbbb", name: "iPad", deviceType: .ipad)

        // 先模拟全部离线
        let initialOffline = manager.syncOnlineStatus(with: [])
        XCTAssertTrue(initialOffline.isEmpty)

        // peer-1111 上线（使用 8 位短 ID 验证前缀匹配）
        let firstOnline = manager.syncOnlineStatus(with: ["peer-111"], ipMap: ["peer-111": "192.168.1.10"])
        XCTAssertEqual(firstOnline, ["peer-1111-aaaa"])

        // peer-1111 持续在线，不应重复返回为“新上线”
        let repeatOnline = manager.syncOnlineStatus(with: ["peer-111"], ipMap: ["peer-111": "192.168.1.10"])
        XCTAssertTrue(repeatOnline.isEmpty)

        // peer-2222 随后上线
        let secondOnline = manager.syncOnlineStatus(with: ["peer-111", "peer-2222-bbbb"])
        XCTAssertEqual(secondOnline, ["peer-2222-bbbb"])
    }

    func testLiveBoardStateSyncPayloadRoundTripInEasyFrame() throws {
        let docState = DocumentState(
            docId: "global_liveboard",
            text: "Synced content across devices",
            logicalClock: 12,
            lastPeerId: "device-mac",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500)
        )
        let payload = LiveBoardStateSyncPayload(
            senderDeviceId: "device-mac",
            state: docState,
            requestReply: true
        )

        let encoded = try JSONEncoder().encode(payload)
        let frame = EasyFrame(type: .crdtSyncState, payload: encoded)
        var wireBuffer = frame.encode()

        let decodedFrame = try EasyFrame.decode(from: &wireBuffer)
        XCTAssertEqual(decodedFrame?.type, .crdtSyncState)
        XCTAssertTrue(wireBuffer.isEmpty)

        let decodedPayload = try JSONDecoder().decode(
            LiveBoardStateSyncPayload.self,
            from: decodedFrame?.payload ?? Data()
        )
        XCTAssertEqual(decodedPayload, payload)
    }

    func testLiveBoardStoragePersistenceAndColdStartRestore() async {
        let storage = LiveBoardStorage(baseDirectory: tempDir)
        let original = DocumentState(
            docId: "global_liveboard",
            text: "Persisted offline draft",
            logicalClock: 7,
            lastPeerId: "device-iphone",
            updatedAt: Date(timeIntervalSince1970: 1_700_001_000)
        )

        await storage.saveState(original)

        let loadedAsync = await storage.loadState()
        XCTAssertEqual(loadedAsync, original)

        let loadedSync = LiveBoardStorage.loadStateSync(baseDirectory: tempDir)
        XCTAssertEqual(loadedSync, original)

        // 验证注入 CRDTEngine 后逻辑时钟与文本均完整保留
        let restoredEngine = CRDTEngine(clientId: "device-iphone", initialState: loadedSync)
        XCTAssertEqual(restoredEngine.currentText, "Persisted offline draft")
        XCTAssertEqual(restoredEngine.logicalClock, 7)
    }
}
