import Foundation
import Security
#if os(macOS)
import IOKit
#endif

/// 系统钥匙串 (Keychain) 设备安全标识持久化服务
public final class KeychainManager: Sendable {
    private static let serviceName = "com.easysend.keys"
    private static let deviceIdAccount = "com.easysend.deviceId"
    private static let userDefaultsFallbackKey = "com.easysend.deviceId.fallback"
    private static let macFallbackKey = "com.easysend.mac.deviceId"

    /// 线程安全锁
    private static let lock = NSLock()
    /// 进程内内存缓存
    private nonisolated(unsafe) static var cachedDeviceId: String?

    #if os(macOS)
    /// 获取 macOS 硬件级持久化 UUID (IOPlatformUUID)，无需钥匙串授权弹窗
    private static func getMacHardwareUUID() -> String? {
        let platformExpert = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard platformExpert != 0 else { return nil }
        defer { IOObjectRelease(platformExpert) }

        guard let property = IORegistryEntryCreateCFProperty(
            platformExpert,
            kIOPlatformUUIDKey as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return nil
        }
        let trimmed = property.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    #endif

    /// 获取或生成本机唯一的硬件级安全设备标识 (Secure Device UUID)
    /// macOS 端直接读取硬件 IOPlatformUUID；iOS 端使用 kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly 存入系统 Keychain
    public static func getOrCreateDeviceId() -> String {
        lock.lock()
        defer { lock.unlock() }

        // 1. 优先使用进程内缓存
        if let cached = cachedDeviceId, !cached.isEmpty {
            return cached
        }

        #if os(macOS)
        // 2. macOS 端优先使用系统硬件 UUID (IOPlatformUUID)，绕过 login.keychain ACL 弹窗
        if let hardwareUUID = getMacHardwareUUID() {
            cachedDeviceId = hardwareUUID
            return hardwareUUID
        }

        // 3. 极端异常/受限环境降级至 UserDefaults
        if let cached = UserDefaults.standard.string(forKey: macFallbackKey),
           !cached.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cachedDeviceId = cached
            return cached
        }
        let fallbackId = UUID().uuidString
        UserDefaults.standard.set(fallbackId, forKey: macFallbackKey)
        cachedDeviceId = fallbackId
        return fallbackId
        #else
        // 2. 尝试从 Keychain 读取
        if let existing = loadUnsynchronized(account: deviceIdAccount),
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cachedDeviceId = existing
            return existing
        }

        // 3. 检查 UserDefaults 降级缓存，避免升级或 Keychain 暂不可用时重复生成
        if let legacy = UserDefaults.standard.string(forKey: userDefaultsFallbackKey),
           !legacy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = saveUnsynchronized(account: deviceIdAccount, value: legacy)
            cachedDeviceId = legacy
            return legacy
        }

        // 4. 首次启动生成全新 UUIDv4
        let newId = UUID().uuidString
        _ = saveUnsynchronized(account: deviceIdAccount, value: newId)
        UserDefaults.standard.set(newId, forKey: userDefaultsFallbackKey)
        cachedDeviceId = newId
        return newId
        #endif
    }

    /// 安全存储字符串至 Keychain
    @discardableResult
    public static func save(account: String, value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return saveUnsynchronized(account: account, value: value)
    }

    /// 从 Keychain 读取字符串
    public static func load(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadUnsynchronized(account: account)
    }

    /// 从 Keychain 删除指定键
    @discardableResult
    public static func delete(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if account == deviceIdAccount {
            cachedDeviceId = nil
            UserDefaults.standard.removeObject(forKey: userDefaultsFallbackKey)
        }
        return deleteUnsynchronized(account: account)
    }

    /// 仅供单元测试重置状态使用
    public static func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        cachedDeviceId = nil
        #if !os(macOS)
        _ = deleteUnsynchronized(account: deviceIdAccount)
        #endif
        UserDefaults.standard.removeObject(forKey: userDefaultsFallbackKey)
        UserDefaults.standard.removeObject(forKey: "com.easysend.deviceId")
        UserDefaults.standard.removeObject(forKey: macFallbackKey)
    }

    // MARK: - 内部私有方法 (必须在 lock 保护下调用)

    private static func saveUnsynchronized(account: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        // 先清理旧数据防冲突
        SecItemDelete(query as CFDictionary)

        var newAttributes = query
        newAttributes[kSecValueData as String] = data
        newAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(newAttributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    private static func loadUnsynchronized(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let str = String(data: data, encoding: .utf8) {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        // 降级兜底：从 UserDefaults 读取
        if account == deviceIdAccount {
            return UserDefaults.standard.string(forKey: userDefaultsFallbackKey)
        }
        return nil
    }

    private static func deleteUnsynchronized(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
