import XCTest
import Network
@testable import EasySendCore

final class BonjourBrowserTests: XCTestCase {

    func testParsePeerWithTXTRecord() {
        let txtRecord = NWTXTRecord([
            "id": "target-uuid-1",
            "name": "Bob's MacBook Pro",
            "type": "mac"
        ])
        let endpoint = NWEndpoint.service(
            name: "Bob's MacBook Pro@target-uuid-1",
            type: "_easysend._tcp",
            domain: "local",
            interface: nil
        )

        let parsed = BonjourBrowser.parsePeer(
            endpoint: endpoint,
            metadata: .bonjour(txtRecord),
            currentDeviceId: "my-mac-uuid"
        )
        XCTAssertNotNil(parsed)
        guard let peer = parsed?.0 else { return }
        XCTAssertEqual(peer.id, "target-uuid-1")
        XCTAssertEqual(peer.name, "Bob's MacBook Pro")
        XCTAssertEqual(peer.deviceType, PeerDevice.DeviceType.mac)
        XCTAssertTrue(peer.isOnline)
    }

    func testParsePeerWithFallbackEndpointWhenTXTRecordIsNone() {
        // 当 metadata 为 .none 时，应自动从 endpoint service 实例名解构
        let endpoint = NWEndpoint.service(
            name: "iPhone@iphone-uuid-999",
            type: "_easysend._tcp",
            domain: "local",
            interface: nil
        )

        let parsed = BonjourBrowser.parsePeer(
            endpoint: endpoint,
            metadata: .none,
            currentDeviceId: "my-mac-uuid"
        )
        XCTAssertNotNil(parsed)
        guard let peer = parsed?.0 else { return }
        XCTAssertEqual(peer.id, "iphone-uuid-999")
        XCTAssertEqual(peer.name, "iPhone")
        XCTAssertEqual(peer.deviceType, PeerDevice.DeviceType.iphone)
    }

    func testParsePeerFiltersOutSelf() {
        let selfId = "my-own-device-id"
        let txtRecord = NWTXTRecord([
            "id": selfId,
            "name": "My Mac",
            "type": "mac"
        ])
        let endpoint = NWEndpoint.service(
            name: "My Mac@\(selfId)",
            type: "_easysend._tcp",
            domain: "local",
            interface: nil
        )

        let parsed = BonjourBrowser.parsePeer(
            endpoint: endpoint,
            metadata: .bonjour(txtRecord),
            currentDeviceId: selfId
        )
        XCTAssertNil(parsed, "应该过滤本机自身，避免在列表内循环显示自己")
    }

    @MainActor
    func testDeviceOnlineStatusOnStartupIsOffline() {
        let suiteName = "test.easysend.startup.offline.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建测试 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "startup_test")
        manager.authorize(id: "peer-1", name: "Peer Mac", deviceType: .mac)
        // 模拟重启：重新从持久化存储加载
        let reloadedManager = AuthorizedDeviceManager(userDefaults: defaults, storageKey: "startup_test")
        let loadedDevice = reloadedManager.device(for: "peer-1")
        XCTAssertNotNil(loadedDevice)
        XCTAssertFalse(loadedDevice?.isOnline ?? true, "新启动时历史设备必须默认为离线，待局域网 Bonjour 探知后再点亮")
    }
}
