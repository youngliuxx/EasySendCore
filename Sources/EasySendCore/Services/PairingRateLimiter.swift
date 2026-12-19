import Foundation

/// 配对防暴力破解限流保护器
/// 严格映射 docs/01-prd.md 异常场景 13 规范：
/// 连续 3 次输错动态 6 位配对码触发 300 秒（5 分钟）限流锁定
public actor PairingRateLimiter {
    public static let shared = PairingRateLimiter()

    public struct DeviceAttemptState: Sendable {
        public var failedAttempts: Int = 0
        public var lockedUntil: Date? = nil

        public init(failedAttempts: Int = 0, lockedUntil: Date? = nil) {
            self.failedAttempts = failedAttempts
            self.lockedUntil = lockedUntil
        }
    }

    private var attempts: [String: DeviceAttemptState] = [:]
    public let maxAllowedAttempts: Int
    public let lockoutDuration: TimeInterval // 默认 300 秒 (5 分钟)

    public init(maxAllowedAttempts: Int = 3, lockoutDuration: TimeInterval = 300) {
        self.maxAllowedAttempts = maxAllowedAttempts
        self.lockoutDuration = lockoutDuration
    }

    /// 获取指定设备的剩余锁定秒数 (0 表示未锁定或已冷却解锁)
    public func getRemainingLockoutSeconds(for deviceId: String, at currentTime: Date = Date()) -> Int {
        guard let state = attempts[deviceId], let lockedUntil = state.lockedUntil else {
            return 0
        }
        let remaining = Int(lockedUntil.timeIntervalSince(currentTime))
        return max(0, remaining)
    }

    /// 判断指定设备是否处于锁定状态
    public func isLocked(deviceId: String, at currentTime: Date = Date()) -> Bool {
        return getRemainingLockoutSeconds(for: deviceId, at: currentTime) > 0
    }

    /// 获取指定设备当前已失败的尝试次数
    public func getFailedAttempts(for deviceId: String) -> Int {
        return attempts[deviceId]?.failedAttempts ?? 0
    }

    /// 校验配对码并维护频控状态机
    /// - Returns: true 表示校验通过；false 表示未通过但尚未触发锁定
    /// - Throws: EasySendError.pairingRateLimited 处于锁定中或刚好达到 3 次失败触发锁定
    @discardableResult
    public func verifyPairingCode(
        senderDeviceId: String,
        providedCode: String,
        expectedCode: String,
        currentTime: Date = Date()
    ) throws -> Bool {
        // 1. 检查是否处于既有锁定状态
        let remaining = getRemainingLockoutSeconds(for: senderDeviceId, at: currentTime)
        if remaining > 0 {
            throw EasySendError.pairingRateLimited(retryAfterSeconds: remaining)
        }

        // 2. 校验核验码
        if providedCode == expectedCode {
            // 校验成功：清零错误尝试
            attempts.removeValue(forKey: senderDeviceId)
            return true
        } else {
            // 校验失败：累加错误计数
            var state = attempts[senderDeviceId] ?? DeviceAttemptState()
            // 若历史锁定冷却期已过，重置计数
            if let locked = state.lockedUntil, currentTime >= locked {
                state.failedAttempts = 0
                state.lockedUntil = nil
            }

            state.failedAttempts += 1

            if state.failedAttempts >= maxAllowedAttempts {
                // 达到连续输错上限，锁定 300 秒
                state.lockedUntil = currentTime.addingTimeInterval(lockoutDuration)
                attempts[senderDeviceId] = state
                throw EasySendError.pairingRateLimited(retryAfterSeconds: Int(lockoutDuration))
            } else {
                attempts[senderDeviceId] = state
                return false
            }
        }
    }

    /// 重置指定设备的错误尝试记录
    public func reset(for deviceId: String) {
        attempts.removeValue(forKey: deviceId)
    }

    /// 清空所有设备的限流记录 (用于单测环境初始化)
    public func resetAll() {
        attempts.removeAll()
    }
}
