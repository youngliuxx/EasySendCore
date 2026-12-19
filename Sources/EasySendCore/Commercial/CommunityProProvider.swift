import Foundation

/// 供开源构建与自动化测试使用的 Mock / 社区版能力提供者
/// 支持动态设置 isProUnlocked，可模拟免费态与会员态
public final class CommunityProProvider: ProCapabilityProviding, @unchecked Sendable {
    public static let shared = CommunityProProvider()

    private let lock = NSLock()
    private var _isProUnlocked: Bool
    private var _mockPurchaseResult: Result<Bool, Error>?
    private var _mockRestoreResult: Result<Bool, Error>?

    /// 当前是否已解锁 Pro 权益 (支持动态修改)
    public var isProUnlocked: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isProUnlocked
        }
        set {
            lock.lock()
            _isProUnlocked = newValue
            lock.unlock()
        }
    }

    /// 动态单文件传输上限：解锁态为 10GB，未解锁态为 500MB
    public var maxFileSizeBytes: Int64 {
        isProUnlocked ? CommercialConstants.proMaxFileSizeBytes : CommercialConstants.freeMaxFileSizeBytes
    }

    /// 初始化社区版 Provider
    /// - Parameter isProUnlocked: 初始解锁状态，默认为 false
    public init(isProUnlocked: Bool = false) {
        self._isProUnlocked = isProUnlocked
    }

    /// 动态修改 Pro 状态
    public func setProUnlocked(_ unlocked: Bool) {
        self.isProUnlocked = unlocked
    }

    /// 设置模拟购买返回值 (用于测试)
    public func setMockPurchaseResult(_ result: Result<Bool, Error>?) {
        lock.lock()
        _mockPurchaseResult = result
        lock.unlock()
    }

    /// 设置模拟恢复购买返回值 (用于测试)
    public func setMockRestoreResult(_ result: Result<Bool, Error>?) {
        lock.lock()
        _mockRestoreResult = result
        lock.unlock()
    }

    private func getMockPurchaseResult() -> Result<Bool, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return _mockPurchaseResult
    }

    private func getMockRestoreResult() -> Result<Bool, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return _mockRestoreResult
    }

    /// 触发购买：未配置 Mock 时抛出社区版无支付凭据错误；配置 Mock 则按配置返回或抛出
    public func purchasePro() async throws -> Bool {
        if let mock = getMockPurchaseResult() {
            let success = try mock.get()
            if success {
                isProUnlocked = true
            }
            return success
        }

        throw EasySendError.purchaseFailed("社区版未配置商业化支付凭据")
    }

    /// 恢复购买：未配置 Mock 时返回 false；配置 Mock 则按配置返回或抛出
    public func restorePurchases() async throws -> Bool {
        if let mock = getMockRestoreResult() {
            let success = try mock.get()
            if success {
                isProUnlocked = true
            }
            return success
        }

        return false
    }
}
