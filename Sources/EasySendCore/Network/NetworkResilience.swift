import Foundation
import Network

/// 网络路径指纹：用于识别 VPN 切换、接口增删或路由状态变动
public struct NetworkPathFingerprint: Equatable, Hashable, Sendable {
    public enum PathStatus: String, Equatable, Hashable, Sendable {
        case satisfied
        case unsatisfied
        case requiresConnection
    }

    public struct InterfaceSignature: Equatable, Hashable, Sendable {
        public let name: String
        public let kind: String

        public init(name: String, kind: String) {
            self.name = name
            self.kind = kind
        }
    }

    public let status: PathStatus
    public let interfaces: Set<InterfaceSignature>

    public init(status: PathStatus, interfaces: Set<InterfaceSignature>) {
        self.status = status
        self.interfaces = interfaces
    }

    public init(path: NWPath) {
        switch path.status {
        case .satisfied:
            self.status = .satisfied
        case .unsatisfied:
            self.status = .unsatisfied
        case .requiresConnection:
            self.status = .requiresConnection
        @unknown default:
            self.status = .unsatisfied
        }

        let mappedInterfaces = path.availableInterfaces.map { interface in
            InterfaceSignature(
                name: interface.name,
                kind: Self.interfaceKind(interface.type)
            )
        }
        self.interfaces = Set(mappedInterfaces)
    }

    private static func interfaceKind(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi:
            return "wifi"
        case .wiredEthernet:
            return "wiredEthernet"
        case .cellular:
            return "cellular"
        case .loopback:
            return "loopback"
        case .other:
            return "other"
        @unknown default:
            return "other"
        }
    }
}

/// 在线状态防抖与活跃连接兜底协调器
/// 避免切换 VPN 期间 Bonjour 短暂重探导致对端设备闪烁离线
@MainActor
public final class OnlinePresenceTracker {
    public let offlineGracePeriod: TimeInterval

    private var pendingOfflineTasks: [String: Task<Void, Never>] = [:]
    private var lastDiscoveredIds: Set<String> = []
    private var lastHealthyConnectionIds: Set<String> = []

    public init(offlineGracePeriod: TimeInterval = 4.0) {
        self.offlineGracePeriod = offlineGracePeriod
    }

    /// 匹配设备 ID（兼容完整 UUID 与 8 位短 ID 前缀）
    public static func matches(_ candidateId: String, in idSet: Set<String>) -> Bool {
        guard !candidateId.isEmpty else { return false }
        return idSet.contains(where: {
            $0 == candidateId || (!$0.isEmpty && ($0.hasPrefix(candidateId) || candidateId.hasPrefix($0)))
        })
    }

    /// 合并 Bonjour 发现集合与健康活跃 TCP 连接集合
    public func effectiveOnlineIds(discoveredIds: Set<String>, healthyConnectionIds: Set<String>) -> Set<String> {
        discoveredIds.union(healthyConnectionIds)
    }

    /// 协调最新探知结果与已授权设备在线状态，支持离线宽限期防抖
    public func reconcile(
        discoveredIds: Set<String>,
        healthyConnectionIds: Set<String>,
        ipMap: [String: String],
        manager: AuthorizedDeviceManager,
        onNewlyOnline: @escaping @MainActor ([String]) -> Void
    ) {
        lastDiscoveredIds = discoveredIds
        lastHealthyConnectionIds = healthyConnectionIds

        let effectiveOnline = effectiveOnlineIds(
            discoveredIds: discoveredIds,
            healthyConnectionIds: healthyConnectionIds
        )
        var syncOnlineSet = effectiveOnline

        for device in manager.authorizedDevices {
            if Self.matches(device.id, in: effectiveOnline) {
                pendingOfflineTasks.removeValue(forKey: device.id)?.cancel()
            } else if device.isOnline {
                // 宽限期内暂保持在线标记，防止 VPN 切换瞬时闪断
                syncOnlineSet.insert(device.id)
                if pendingOfflineTasks[device.id] == nil {
                    let deviceId = device.id
                    let grace = max(0, offlineGracePeriod)
                    pendingOfflineTasks[deviceId] = Task { @MainActor [weak self, weak manager] in
                        let nanoseconds = UInt64(grace * 1_000_000_000)
                        if nanoseconds > 0 {
                            try? await Task.sleep(nanoseconds: nanoseconds)
                        }
                        guard !Task.isCancelled, let self, let manager else { return }
                        self.pendingOfflineTasks.removeValue(forKey: deviceId)

                        let currentEffective = self.effectiveOnlineIds(
                            discoveredIds: self.lastDiscoveredIds,
                            healthyConnectionIds: self.lastHealthyConnectionIds
                        )
                        if !Self.matches(deviceId, in: currentEffective) {
                            manager.updateDeviceStatus(deviceId: deviceId, isOnline: false)
                        }
                    }
                }
            }
        }

        let newlyOnline = manager.syncOnlineStatus(with: syncOnlineSet, ipMap: ipMap)
        if !newlyOnline.isEmpty {
            onNewlyOnline(newlyOnline)
        }
    }

    /// 重置并取消所有待执行的离线宽限计时任务
    public func reset() {
        for task in pendingOfflineTasks.values {
            task.cancel()
        }
        pendingOfflineTasks.removeAll()
        lastDiscoveredIds.removeAll()
        lastHealthyConnectionIds.removeAll()
    }
}
