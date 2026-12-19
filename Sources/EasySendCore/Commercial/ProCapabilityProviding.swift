import Foundation

// MARK: - Commercial Constants

/// EasySend 商业化相关全局常量
public enum CommercialConstants {
    /// 官方买断商品 ID (Non-Consumable)
    public static let proProductID = "com.easysend.pro.lifetime"

    /// 免费版单文件传输体积上限: 500MB (524,288,000 bytes)
    public static let freeMaxFileSizeBytes: Int64 = 524_288_000

    /// Pro 版单文件传输体积上限: 10GB (10,737,418,240 bytes)
    public static let proMaxFileSizeBytes: Int64 = 10_737_418_240

    /// Keychain 中记录 Pro 激活状态的 Account Key
    public static let keychainProUnlockedKey = "com.easysend.pro.unlocked"

    /// Keychain 服务名称
    public static let keychainServiceName = "com.easysend.keys"
}

// MARK: - EasySendError

/// EasySend 统一错误域枚举
public enum EasySendError: LocalizedError, Sendable, Equatable {
    case hardLimitExceeded(size: Int64)
    case fileExceedsProLimit(size: Int64)
    case fileExceedsFreeLimit(size: Int64)
    case paywallRequired(size: Int64)
    case purchaseCancelled
    case purchaseFailed(String)
    case deviceOffline(String)
    case insufficientStorage(required: Int64, available: Int64)
    case fileSizeExceedsLimit(size: Int64, limit: Int64)
    case networkInterrupted(String)
    case transferAbortedCleaned
    case checksumMismatch
    case pairingRejected
    case securitySandboxDenied
    case pairingRateLimited(retryAfterSeconds: Int)
    case unverifiedDeviceBlocked(deviceId: String)
    case storageOperationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .hardLimitExceeded(let size):
            return "单文件传输上限为 10GB，超限文件无法通过局域网流式发送 (\(size) 字节)"
        case .fileExceedsProLimit(let size):
            return "当前版本建议传输 10GB 以内文件 (\(size) 字节)"
        case .fileExceedsFreeLimit(let size):
            return "文件超过 500MB 免费上限，需开通 EasySend Pro (\(size) 字节)"
        case .paywallRequired(let size):
            return "文件体积超过免费版 500MB 上限，需升级 Pro (\(size) 字节)"
        case .purchaseCancelled:
            return "购买已取消"
        case .purchaseFailed(let reason):
            return "支付失败: \(reason)"
        case .deviceOffline(let name):
            return "设备「\(name)」未在线，请确保接入同一局域网"
        case .insufficientStorage:
            return "目标设备存储空间不足，传输已取消"
        case .fileSizeExceedsLimit(_, let limit):
            return "文件体积超出当前配额上限 (\(limit / 1024 / 1024) MB)"
        case .networkInterrupted(let reason):
            return "传输中断: \(reason)"
        case .transferAbortedCleaned:
            return "传输已中止，临时数据已安全擦除"
        case .checksumMismatch:
            return "文件完整性校验失败 (SHA-256 不一致)"
        case .pairingRejected:
            return "设备配对验证失败，请重试"
        case .securitySandboxDenied:
            return "系统沙盒访问受限，无法读取所选文件"
        case .pairingRateLimited(let sec):
            return "验证码错误次数超限，请 \(sec) 秒后再试"
        case .unverifiedDeviceBlocked:
            return "未授权设备通信已阻断"
        case .storageOperationFailed(let msg):
            return "本地存储操作失败: \(msg)"
        }
    }
}

// MARK: - ProCapabilityProviding Protocol

/// 商业化 Pro 权益能力提供者协议
public protocol ProCapabilityProviding: Sendable {
    /// 当前是否已解锁 Pro 会员买断权益
    var isProUnlocked: Bool { get }

    /// 单文件传输体积硬上限 (免费版: 524,288,000 bytes / 500MB; Pro版: 10,737,418,240 bytes / 10GB)
    var maxFileSizeBytes: Int64 { get }

    /// 触发 Pro 会员买断购买流程
    func purchasePro() async throws -> Bool

    /// 恢复已有购买凭据
    func restorePurchases() async throws -> Bool
}

// MARK: - Protocol Extensions for Architecture Compatibility

extension ProCapabilityProviding {
    /// 兼容 ADR-04 架构契约别名
    public var isProUser: Bool {
        get async { isProUnlocked }
    }

    /// 兼容 ADR-04 架构契约别名
    public var maxAllowedFileBytes: Int64 {
        get async { maxFileSizeBytes }
    }

    /// 兼容旧版命名契约
    public func requestPurchasePro() async throws -> Bool {
        try await purchasePro()
    }
}

// MARK: - Transfer Preflight Check Gate

/// 传输能力校验网关
/// - Parameters:
///   - fileSizeBytes: 待发送文件体积 (字节)
///   - provider: 商业化能力提供者
/// - Throws: 超过 10GB 抛 hardLimit 错误 (`EasySendError.hardLimitExceeded`)，免费用户超 500MB 抛 `EasySendError.fileExceedsFreeLimit`
public func checkTransferAllowed(fileSizeBytes: Int64, provider: ProCapabilityProviding) throws {
    // 1. 全局物理硬上限优先拦截 (无论是否 Pro)
    if fileSizeBytes > CommercialConstants.proMaxFileSizeBytes {
        throw EasySendError.hardLimitExceeded(size: fileSizeBytes)
    }

    // 2. 免费版 500MB 拦截
    if !provider.isProUnlocked && fileSizeBytes > CommercialConstants.freeMaxFileSizeBytes {
        throw EasySendError.fileExceedsFreeLimit(size: fileSizeBytes)
    }
}

/// 传输能力校验网关别名 (遵循 ADR-03 命名契约)
@inlinable
public func checkTransferAllowance(fileSizeBytes: Int64, provider: ProCapabilityProviding) throws {
    try checkTransferAllowed(fileSizeBytes: fileSizeBytes, provider: provider)
}
