import XCTest
@testable import EasySendCore

final class CommercialTests: XCTestCase {

    // MARK: - 1. 正常流：免费状态下单文件上限为 524,288,000 字节 (500MB)

    func testFreeTierTransferLimits_CommunityProvider() {
        let provider = CommunityProProvider(isProUnlocked: false)

        XCTAssertFalse(provider.isProUnlocked, "社区版默认应为未激活 Pro 状态")
        XCTAssertEqual(provider.maxFileSizeBytes, 524_288_000, "免费版单文件上限必须严格为 524,288,000 字节 (500MB)")

        let mb499: Int64 = 499 * 1024 * 1024
        let mb500: Int64 = 524_288_000
        let mb500Plus1: Int64 = 524_288_001
        let mb600: Int64 = 600 * 1024 * 1024

        // 499MB 和 500MB 允许通过
        XCTAssertNoThrow(try checkTransferAllowed(fileSizeBytes: mb499, provider: provider))
        XCTAssertNoThrow(try checkTransferAllowed(fileSizeBytes: mb500, provider: provider))

        // 500MB + 1 字节必须抛出 fileExceedsFreeLimit
        XCTAssertThrowsError(try checkTransferAllowed(fileSizeBytes: mb500Plus1, provider: provider)) { error in
            guard case let EasySendError.fileExceedsFreeLimit(size) = error else {
                XCTFail("预期抛出 EasySendError.fileExceedsFreeLimit，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, mb500Plus1)
        }

        // 600MB 必须抛出 fileExceedsFreeLimit
        XCTAssertThrowsError(try checkTransferAllowed(fileSizeBytes: mb600, provider: provider)) { error in
            guard case let EasySendError.fileExceedsFreeLimit(size) = error else {
                XCTFail("预期抛出 EasySendError.fileExceedsFreeLimit，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, mb600)
        }
    }

    // MARK: - 2. 正常流：激活 Pro 状态下单文件上限为 10,737,418,240 字节 (10GB)

    func testProTierTransferLimits_CommunityProvider() {
        let provider = CommunityProProvider(isProUnlocked: true)

        XCTAssertTrue(provider.isProUnlocked, "已激活 Pro 状态")
        XCTAssertEqual(provider.maxFileSizeBytes, 10_737_418_240, "Pro 版单文件上限必须严格为 10,737,418,240 字节 (10GB)")

        let mb600: Int64 = 600 * 1024 * 1024
        let gb1: Int64 = 1024 * 1024 * 1024
        let gb10: Int64 = 10_737_418_240
        let gb10Plus1: Int64 = 10_737_418_241
        let gb11: Int64 = 11 * 1024 * 1024 * 1024

        // 600MB、1GB、10GB 允许传输
        XCTAssertNoThrow(try checkTransferAllowed(fileSizeBytes: mb600, provider: provider))
        XCTAssertNoThrow(try checkTransferAllowed(fileSizeBytes: gb1, provider: provider))
        XCTAssertNoThrow(try checkTransferAllowed(fileSizeBytes: gb10, provider: provider))

        // 10GB + 1 字节必须抛出 hardLimitExceeded 错误
        XCTAssertThrowsError(try checkTransferAllowed(fileSizeBytes: gb10Plus1, provider: provider)) { error in
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, gb10Plus1)
        }

        // 11GB 必须抛出 hardLimitExceeded 错误
        XCTAssertThrowsError(try checkTransferAllowed(fileSizeBytes: gb11, provider: provider)) { error in
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, gb11)
        }
    }

    func testHardLimitPrecedenceOverFreeLimit() {
        let freeProvider = CommunityProProvider(isProUnlocked: false)
        let gb10Plus1: Int64 = 10_737_418_241

        // 即使是免费用户，超过 10GB 物理硬上限也必须优先抛出 hardLimitExceeded 而不是 fileExceedsFreeLimit
        XCTAssertThrowsError(try checkTransferAllowed(fileSizeBytes: gb10Plus1, provider: freeProvider)) { error in
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期优先触发全局硬限制 hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, gb10Plus1)
        }
    }

    // MARK: - 3. CommunityProProvider 动态配置与边界测试

    func testCommunityProviderDynamicToggling() {
        let provider = CommunityProProvider(isProUnlocked: false)
        XCTAssertFalse(provider.isProUnlocked)
        XCTAssertEqual(provider.maxFileSizeBytes, 524_288_000)

        // 动态设置为 true
        provider.setProUnlocked(true)
        XCTAssertTrue(provider.isProUnlocked)
        XCTAssertEqual(provider.maxFileSizeBytes, 10_737_418_240)

        // 动态改回 false
        provider.setProUnlocked(false)
        XCTAssertFalse(provider.isProUnlocked)
        XCTAssertEqual(provider.maxFileSizeBytes, 524_288_000)
    }

    func testCommunityProviderDefaultPurchaseAndRestore() async {
        let provider = CommunityProProvider()

        // 默认恢复购买返回 false
        do {
            let restored = try await provider.restorePurchases()
            XCTAssertFalse(restored)
        } catch {
            XCTFail("默认社区版 restorePurchases 不应抛出异常: \(error)")
        }

        // 默认购买抛出 purchaseFailed
        do {
            _ = try await provider.purchasePro()
            XCTFail("社区版默认购买必须抛出异常")
        } catch {
            guard case let EasySendError.purchaseFailed(msg) = error else {
                XCTFail("预期抛出 purchaseFailed，实际收到: \(error)")
                return
            }
            XCTAssertEqual(msg, "社区版未配置商业化支付凭据")
        }

        // 测试配置 Mock 恢复成功
        provider.setMockRestoreResult(.success(true))
        let mockRestored = try? await provider.restorePurchases()
        XCTAssertEqual(mockRestored, true)
        XCTAssertTrue(provider.isProUnlocked)
    }

    // MARK: - 4. 架构兼容性与错误描述验证

    func testArchitectureContractAliases() async throws {
        let provider = CommunityProProvider(isProUnlocked: false)

        let isUser = await provider.isProUser
        XCTAssertFalse(isUser)

        let maxBytes = await provider.maxAllowedFileBytes
        XCTAssertEqual(maxBytes, 524_288_000)

        provider.setProUnlocked(true)
        let isUserAfter = await provider.isProUser
        XCTAssertTrue(isUserAfter)

        let maxBytesAfter = await provider.maxAllowedFileBytes
        XCTAssertEqual(maxBytesAfter, 10_737_418_240)
    }

    func testEasySendErrorDescriptionsAndEquatable() {
        let err1 = EasySendError.hardLimitExceeded(size: 11_000_000_000)
        let err2 = EasySendError.fileExceedsFreeLimit(size: 600_000_000)
        let err3 = EasySendError.purchaseCancelled
        let err4 = EasySendError.purchaseFailed("凭证失效")

        XCTAssertTrue(err1.errorDescription?.contains("10GB") == true)
        XCTAssertTrue(err2.errorDescription?.contains("500MB") == true)
        XCTAssertEqual(err3.errorDescription, "购买已取消")
        XCTAssertEqual(err4.errorDescription, "支付失败: 凭证失效")

        XCTAssertEqual(err1, EasySendError.hardLimitExceeded(size: 11_000_000_000))
        XCTAssertNotEqual(err1, EasySendError.hardLimitExceeded(size: 12_000_000_000))
        XCTAssertEqual(err3, EasySendError.purchaseCancelled)
    }
}
