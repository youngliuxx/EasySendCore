import XCTest
@testable import EasySendCore

final class EasySendCoreTests: XCTestCase {
    func testEasySendCoreInitialization() {
        let core = EasySendCore()
        XCTAssertNotNil(EasySendCore.version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression))
        _ = core
    }
}
