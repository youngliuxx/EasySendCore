import XCTest
@testable import EasySendCore

final class EasySendCoreTests: XCTestCase {
    func testEasySendCoreInitialization() {
        let core = EasySendCore()
        XCTAssertEqual(EasySendCore.version, "1.0.0")
        _ = core
    }
}
