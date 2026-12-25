import Combine
import Foundation

public extension Notification.Name {
    /// 已授权设备被吊销时发出（仅 `AuthorizedDeviceManager.shared` 派发，object 为被吊销的 deviceId）
    static let authorizedDeviceRevoked = Notification.Name("com.easysend.authorizedDeviceRevoked")
}

/// 已授权设备管理器 (基于 ObservableObject，支持响应式更新与沙盒持久化存储)
@MainActor
public final class AuthorizedDeviceManager: ObservableObject {
    public static let shared = AuthorizedDeviceManager()

    @Published public private(set) var authorizedDevices: [AuthorizedDevice] = []

    private let userDefaults: UserDefaults
    private let storageKey: String

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "com.easysend.authorizedDevices"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        loadFromStorage()
    }

    /// 判定目标设备是否已获授权互信 (支持完整 ID 与短 ID 前缀兼容)
    public func isAuthorized(deviceId: String) -> Bool {
        authorizedDevices.contains(where: {
            $0.id == deviceId || (!deviceId.isEmpty && ($0.id.hasPrefix(deviceId) || deviceId.hasPrefix($0.id)))
        })
    }

    /// 获取特定已授权设备 (支持完整 ID 与短 ID 前缀兼容)
    public func device(for id: String) -> AuthorizedDevice? {
        authorizedDevices.first(where: {
            $0.id == id || (!id.isEmpty && ($0.id.hasPrefix(id) || id.hasPrefix($0.id)))
        })
    }

    /// 授权新设备或更新已有设备
    public func authorize(
        id: String,
        name: String,
        deviceType: AuthorizedDevice.DeviceType,
        customAlias: String? = nil,
        lastKnownIP: String? = nil
    ) {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }
        let isUpgrade: Bool
        if let index = authorizedDevices.firstIndex(where: {
            $0.id == trimmedId || (!trimmedId.isEmpty && ($0.id.hasPrefix(trimmedId) || trimmedId.hasPrefix($0.id)))
        }) {
            var existing = authorizedDevices[index]
            isUpgrade = trimmedId.count > existing.id.count
            // 若新 ID 长度更完整 (如 36 位 UUID 替换历史 8 位 shortId)，升级为完整 ID
            if trimmedId.count > existing.id.count {
                let oldId = existing.id
                existing = AuthorizedDevice(
                    id: trimmedId,
                    rawBonjourName: name,
                    customAlias: existing.customAlias,
                    deviceType: deviceType,
                    lastKnownIP: lastKnownIP ?? existing.lastKnownIP,
                    isOnline: true,
                    authorizedAt: existing.authorizedAt
                )
                _ = oldId
            } else {
                existing.rawBonjourName = name
                existing.isOnline = true
                if let lastKnownIP {
                    existing.lastKnownIP = lastKnownIP
                }
            }
            if let customAlias {
                let trimmed = customAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    existing.customAlias = trimmed
                }
            }
            authorizedDevices[index] = existing
        } else {
            isUpgrade = false
            let validAlias: String? = {
                guard let customAlias else { return nil }
                let trimmed = customAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }()
            let newDevice = AuthorizedDevice(
                id: trimmedId,
                rawBonjourName: name,
                customAlias: validAlias,
                deviceType: deviceType,
                lastKnownIP: lastKnownIP,
                isOnline: true,
                authorizedAt: Date()
            )
            authorizedDevices.append(newDevice)
        }
        saveToStorage()
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.authorized",
            fields: [
                ("peer", DiagnosticLogger.shortId(trimmedId)),
                ("type", deviceType.rawValue),
                ("isUpgrade", "\(isUpgrade)")
            ]
        )
    }

    /// 授权或保存 AuthorizedDevice 对象
    public func authorize(_ device: AuthorizedDevice) {
        let trimmedId = device.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return }
        var updatedDevice = device
        updatedDevice.isOnline = true
        if let index = authorizedDevices.firstIndex(where: {
            $0.id == trimmedId || (!trimmedId.isEmpty && ($0.id.hasPrefix(trimmedId) || trimmedId.hasPrefix($0.id)))
        }) {
            authorizedDevices[index] = updatedDevice
        } else {
            authorizedDevices.append(updatedDevice)
        }
        saveToStorage()
    }

    /// 修改设备自定义备注名 (防全空格/纯空阻断)
    /// - Parameters:
    ///   - deviceId: 目标设备唯一 ID
    ///   - newAlias: 新备注名。如果为 nil，表示主动清除自定义备注名，回退呈现 Bonjour 原始名；
    /// - Returns: 是否更新成功。如果 newAlias 为纯空格或空字符串，则阻断保存并返回 false，原备注维持不变。
    @discardableResult
    public func updateAlias(deviceId: String, newAlias: String?) -> Bool {
        guard let index = authorizedDevices.firstIndex(where: { $0.id == deviceId }) else {
            return false
        }

        if let alias = newAlias {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // 防全空格/纯空输入守卫阻断：维持原有备注名不变，不写入空数据
                return false
            }
            authorizedDevices[index].customAlias = trimmed
        } else {
            // newAlias 为 nil 表示明确清除备注，回退为原始 Bonjour 广播名
            authorizedDevices[index].customAlias = nil
        }

        saveToStorage()
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.alias_updated",
            fields: [
                ("peer", DiagnosticLogger.shortId(deviceId)),
                ("cleared", "\(newAlias == nil)")
            ]
        )
        return true
    }

    /// 更新设备在线状态与 IP 地址
    public func updateDeviceStatus(deviceId: String, isOnline: Bool, ip: String? = nil) {
        guard let index = authorizedDevices.firstIndex(where: { $0.id == deviceId }) else { return }
        authorizedDevices[index].isOnline = isOnline
        if let ip {
            authorizedDevices[index].lastKnownIP = ip
        }
        saveToStorage()
    }

    /// 响应式批量同步当前局域网探知到的在线设备状态 (支持短 ID 前缀兼容)
    /// - Returns: 本次由离线转为在线 (`false -> true`) 的已授权设备 ID 列表
    @discardableResult
    public func syncOnlineStatus(with onlineDeviceIds: Set<String>, ipMap: [String: String] = [:]) -> [String] {
        var newlyOnlineIds: [String] = []
        var updated = authorizedDevices
        var didChange = false
        for i in updated.indices {
            let devId = updated[i].id
            let wasOnline = updated[i].isOnline
            let isNowOnline = onlineDeviceIds.contains(where: {
                $0 == devId || (!devId.isEmpty && ($0.hasPrefix(devId) || devId.hasPrefix($0)))
            })
            if updated[i].isOnline != isNowOnline {
                updated[i].isOnline = isNowOnline
                didChange = true
                if !wasOnline && isNowOnline {
                    newlyOnlineIds.append(devId)
                }
            }
            if let ip = ipMap[devId] ?? ipMap.first(where: { !devId.isEmpty && ($0.key.hasPrefix(devId) || devId.hasPrefix($0.key)) })?.value,
               updated[i].lastKnownIP != ip {
                updated[i].lastKnownIP = ip
                didChange = true
            }
        }
        if didChange {
            authorizedDevices = updated
        }
        return newlyOnlineIds
    }

    /// 吊销/移除指定设备的授权
    public func revoke(deviceId: String) {
        authorizedDevices.removeAll(where: { $0.id == deviceId })
        saveToStorage()
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.revoked",
            fields: [("peer", DiagnosticLogger.shortId(deviceId))]
        )
        if self === Self.shared {
            NotificationCenter.default.post(name: .authorizedDeviceRevoked, object: deviceId)
        }
    }

    /// 清空所有授权缓存
    public func clearAll() {
        authorizedDevices.removeAll()
        saveToStorage()
    }

    private func saveToStorage() {
        do {
            let data = try JSONEncoder().encode(authorizedDevices)
            userDefaults.set(data, forKey: storageKey)
        } catch {
            // 异常兜底，严禁崩溃
        }
    }

    private func loadFromStorage() {
        guard let data = userDefaults.data(forKey: storageKey) else {
            authorizedDevices = []
            return
        }
        do {
            var devices = try JSONDecoder().decode([AuthorizedDevice].self, from: data)
            // 启动初始化时，所有从持久化存储恢复的历史已授权设备默认置为离线 (isOnline = false)
            // 必须等待局域网 Bonjour 探知服务实际发现对端在线并匹配 ID 后，才动态点亮为在线
            for i in devices.indices {
                devices[i].isOnline = false
            }
            authorizedDevices = devices
        } catch {
            authorizedDevices = []
        }
    }
}
