import Combine
import Foundation
import Network
import os
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// 主动发起配对的目标设备状态 (用于弹出 6 位授权码输入弹窗)
public struct PairingTargetState: Identifiable, Sendable, Equatable {
    public var id: String { device.id }
    public let device: PeerDevice
    public var isVerifying: Bool
    public var errorMessage: String?

    public init(device: PeerDevice, isVerifying: Bool = false, errorMessage: String? = nil) {
        self.device = device
        self.isVerifying = isVerifying
        self.errorMessage = errorMessage
    }
}

/// 收到对端发起的配对请求会话 (用于弹出 6 位授权码展示弹窗)
public struct IncomingPairingSession: Identifiable, Sendable, Equatable {
    public var id: UUID { requestId }
    public let requestId: UUID
    public let senderDeviceId: String
    public let senderName: String
    public let senderType: PeerDevice.DeviceType
    public let authCode: String

    public init(
        requestId: UUID = UUID(),
        senderDeviceId: String,
        senderName: String,
        senderType: PeerDevice.DeviceType,
        authCode: String
    ) {
        self.requestId = requestId
        self.senderDeviceId = senderDeviceId
        self.senderName = senderName
        self.senderType = senderType
        self.authCode = authCode
    }
}

public extension Notification.Name {
    /// 实时协同文案画板文本更新通知 (object 为最新全量文本 String)
    static let liveBoardTextUpdated = Notification.Name("com.easysend.liveBoardTextUpdated")
}

/// 统一配对弹窗状态枚举 (解决 SwiftUI 单个 View 层级多 .sheet 互相覆盖丢失弹窗的问题)
public enum ActivePairingSheet: Identifiable, Sendable, Equatable {
    case input(PairingTargetState)
    case display(IncomingPairingSession)

    public var id: String {
        switch self {
        case .input(let target): return "input_\(target.id)"
        case .display(let session): return "display_\(session.id.uuidString)"
        }
    }
}

/// EasySend 全局局域网设备自发现与在线状态管理中枢
/// 基于 ObservableObject 与 @MainActor，统一驱动 macOS 与 iOS 端的 Bonjour 广播与探测、互信配对握手与聊天报文传输
@MainActor
public final class DeviceDiscoveryService: ObservableObject {
    public static let shared = DeviceDiscoveryService()
    private let logger = Logger(subsystem: "EasySend", category: "DeviceDiscoveryService")

    /// 本机安全设备标识 (Keychain 持久化)
    public let currentDeviceId: String
    /// 本机广播名称
    public let currentDeviceName: String
    /// 本机硬件形态
    public let currentDeviceType: PeerDevice.DeviceType

    /// 当前局域网实时探知到的所有在线对端设备 (已排除本机自身)
    @Published public private(set) var nearbyDevices: [PeerDevice] = []
    /// 当前局域网探知到且「尚未授权」的周边新设备列表
    public var unauthorizedNearbyDevices: [PeerDevice] {
        let authManager = AuthorizedDeviceManager.shared
        return nearbyDevices.filter { !authManager.isAuthorized(deviceId: $0.id) }
    }

    /// 服务运行状态
    @Published public private(set) var isRunning: Bool = false
    /// 手动扫描中状态动画标记
    @Published public private(set) var isScanning: Bool = false
    /// 本地网络受限或权限被拒标记 (供 UI 展示警示横幅)
    @Published public private(set) var isNetworkRestricted: Bool = false
    /// 状态摘要文案
    @Published public private(set) var statusMessage: String = "未启动"

    /// 256KB 流式分块传输管道 (接收与发送统一中枢)
    public let fileTransferPipeline: FileTransferPipeline
    /// 局域网去中心化实时画板协同引擎
    public let crdtEngine: CRDTEngine
    /// 活跃文件传输会话映射 [sessionId: (messageId, deviceId)] (保持非 @Published，避免分块传输期间引发全局视图重绘)
    public private(set) var activeTransferSessions: [UUID: (messageId: UUID, deviceId: String)] = [:]
    /// 会话 ID 到消息 ID 的快捷映射
    public var activeTransferMessageIds: [UUID: UUID] {
        activeTransferSessions.mapValues { $0.messageId }
    }

    /// 主动发起配对的会话状态（非空时展示输入 6 位授权码弹窗）
    @Published public var pairingTarget: PairingTargetState? = nil

    /// 被动接收到的配对请求会话（非空时展示展示 6 位授权码弹窗）
    @Published public var incomingPairingSession: IncomingPairingSession? = nil

    /// 统一弹窗展示属性（优先展示收到的对端授权码弹窗，其次展示主动发起的输入授权码弹窗）
    public var activePairingSheet: ActivePairingSheet? {
        get {
            if let session = incomingPairingSession {
                return .display(session)
            }
            if let target = pairingTarget {
                return .input(target)
            }
            return nil
        }
        set {
            if newValue == nil {
                // 防御 SwiftUI 隐式重绘赋空引发的误杀：仅当非校验中时清理发起端状态；
                // 绝不在 SwiftUI 渲染回调中静默向对端发送拒绝信令 (明确取消由 cancel/reject 函数驱动)
                if let target = pairingTarget, !target.isVerifying {
                    pairingTarget = nil
                }
            }
        }
    }

    /// 活跃的对端连接缓存 [deviceId: PeerConnection]（仅存放已就绪 .ready 连接）
    public private(set) var activeConnections: [String: PeerConnection] = [:]
    /// 正在建立握手中的出站连接缓存 [deviceId: PeerConnection]（避免并发重复握手，失败/超时立即清除不污染 activeConnections）
    internal private(set) var inFlightConnections: [String: PeerConnection] = [:]
    /// 暂存尚未识别设备身份的进站连接，防止被 ARC 立即释放
    private var pendingConnections: [UUID: PeerConnection] = [:]

    private var advertiser: BonjourAdvertiser?
    private var browser: BonjourBrowser?
    private var advertiserGeneration: UInt64 = 0
    private var browserGeneration: UInt64 = 0
    private var endpointMap: [String: NWEndpoint] = [:]
    private var previousDiscoveredIds: Set<String> = []
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.easysend.pathmonitor.queue")
    private var lastPathFingerprint: NetworkPathFingerprint?
    private var networkRecoveryTask: Task<Void, Never>?
    private var wasRunningBeforeSleep: Bool = false
    private var wakeRecoveryTask: Task<Void, Never>?
    #if os(macOS)
    private var workspaceSleepObserver: NSObjectProtocol?
    private var workspaceWakeObserver: NSObjectProtocol?
    #endif
    private var deviceRevokedObserver: NSObjectProtocol?
    private let presenceTracker = OnlinePresenceTracker(offlineGracePeriod: 4.0)
    private var liveBoardSaveTask: Task<Void, Never>?
    private var liveBoardBroadcastTail: Task<Void, Never>?

    /// 供诊断日志导出头部与设置诊断页展示的当前网络与活跃连接摘要
    public func diagnosticNetworkSummary() -> [String: String] {
        var info: [String: String] = [:]
        info["deviceShortId"] = DiagnosticLogger.shortId(currentDeviceId)
        info["deviceType"] = currentDeviceType.rawValue
        info["serviceRunning"] = "\(isRunning)"
        info["networkRestricted"] = "\(isNetworkRestricted)"
        info["nearbyCount"] = "\(nearbyDevices.count)"
        info["authorizedCount"] = "\(AuthorizedDeviceManager.shared.authorizedDevices.count)"

        if let fp = lastPathFingerprint {
            info["lastPathStatus"] = fp.status.rawValue
            let ifaces = fp.interfaces.map { "\($0.name)(\($0.kind))" }.sorted().joined(separator: ",")
            info["lastPathInterfaces"] = ifaces.isEmpty ? "none" : ifaces
        } else {
            info["lastPathStatus"] = "none"
            info["lastPathInterfaces"] = "none"
        }

        // 去重同一个 PeerConnection（因完整 UUID 和 8 位 shortId 会指向同一实例）
        var seen = Set<ObjectIdentifier>()
        var connDescriptions: [String] = []
        for (key, conn) in activeConnections.sorted(by: { $0.key < $1.key }) {
            let oid = ObjectIdentifier(conn)
            if seen.contains(oid) { continue }
            seen.insert(oid)
            let snap = conn.currentLinkSnapshot
            let peerShort = DiagnosticLogger.shortId(key)
            let ageSec = Int(Date().timeIntervalSince(conn.createdAt))
            connDescriptions.append(
                "\(peerShort)->\(snap.medium.rawValue)(\(snap.primaryInterfaceName)) remote=\(snap.remoteEndpoint) age=\(ageSec)s betterPath=\(conn.didSeeBetterPath)"
            )
        }
        info["activeConnections"] = connDescriptions.isEmpty ? "none" : connDescriptions.joined(separator: " | ")
        return info
    }

    #if os(iOS)
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var backgroundMonitorTask: Task<Void, Never>?
    private var didEnterBackgroundSinceActive: Bool = false
    #endif

    /// 后台超时主动优雅休眠阈值（秒），防 Watchdog 强杀
    public static let backgroundGracefulSleepThreshold: TimeInterval = 5.0

    private init() {
        let deviceId = KeychainManager.getOrCreateDeviceId()
        self.currentDeviceId = deviceId

        let resolvedName: String
        #if os(macOS)
        resolvedName = Host.current().localizedName ?? "Mac"
        self.currentDeviceName = resolvedName
        self.currentDeviceType = .mac
        #elseif os(iOS)
        resolvedName = UIDevice.current.name
        self.currentDeviceName = resolvedName
        self.currentDeviceType = (UIDevice.current.userInterfaceIdiom == .pad) ? .ipad : .iphone
        #else
        resolvedName = "Apple Device"
        self.currentDeviceName = resolvedName
        self.currentDeviceType = .unknown
        #endif

        let savedBoardState = LiveBoardStorage.loadStateSync()
        self.crdtEngine = CRDTEngine(clientId: deviceId, initialState: savedBoardState)
        self.fileTransferPipeline = FileTransferPipeline(
            currentDeviceId: deviceId,
            currentDeviceName: resolvedName
        )

        Task { @MainActor [weak self] in
            await self?.setupPipelineCallbacks()
        }

        #if os(macOS)
        // 监听 Mac 系统真正休眠与唤醒（必须注册在 NSWorkspace.shared.notificationCenter）
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWillSleep()
            }
        }
        workspaceWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemDidWake()
            }
        }
        #endif

        // 监听已授权设备吊销事件，同步关闭并清理该对端连接
        deviceRevokedObserver = NotificationCenter.default.addObserver(
            forName: .authorizedDeviceRevoked,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let deviceId = notification.object as? String else { return }
            Task { @MainActor [weak self] in
                self?.disconnectPeer(deviceId: deviceId)
            }
        }
    }

    /// 处理 macOS 系统进入睡眠：暂停广播与探测，避免合盖 DarkWake 期间反复超时建连毒化连接池
    internal func handleSystemWillSleep() {
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        DiagnosticLogger.shared.info(
            category: .lifecycle,
            event: "life.mac_sleep",
            fields: [("wasRunning", "\(isRunning)")]
        )
        if isRunning {
            wasRunningBeforeSleep = true
            scheduleLiveBoardPersistence(immediate: true)
            stop()
        }
    }

    /// 处理 macOS 系统唤醒：等待网卡就绪缓冲后重建监听与扫描（若休眠前已手动停止则不误启动）
    internal func handleSystemDidWake(recoveryDelay: TimeInterval = 0.8) {
        DiagnosticLogger.shared.info(
            category: .lifecycle,
            event: "life.mac_wake",
            fields: [
                ("wasRunningBeforeSleep", "\(wasRunningBeforeSleep)"),
                ("isRunning", "\(isRunning)")
            ]
        )
        guard wasRunningBeforeSleep || isRunning else { return }
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(max(0, recoveryDelay) * 1_000_000_000)
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled, let self else { return }
            self.wakeRecoveryTask = nil
            if self.isRunning {
                self.wasRunningBeforeSleep = false
                self.restart()
            } else if self.wasRunningBeforeSleep {
                self.wasRunningBeforeSleep = false
                self.start()
            }
        }
    }

    /// 启动局域网 Bonjour 广播与周边设备监听
    public func start() {
        guard !isRunning else { return }
        wasRunningBeforeSleep = false
        isRunning = true
        isNetworkRestricted = false
        statusMessage = "正在启动发现服务..."
        logger.info("启动 EasySend 局域网自发现服务: \(self.currentDeviceName) [\(self.currentDeviceId)]")
        DiagnosticLogger.shared.info(
            category: .lifecycle,
            event: "discovery.start",
            fields: [
                ("self", DiagnosticLogger.shortId(currentDeviceId)),
                ("type", currentDeviceType.rawValue)
            ]
        )

        startAdvertiser()
        startBrowser()
        startPathMonitor()
    }

    private func startAdvertiser() {
        advertiser?.stopAdvertising()
        advertiser = nil
        advertiserGeneration &+= 1
        let gen = advertiserGeneration

        let adv = BonjourAdvertiser(
            onNewConnection: { [weak self] connection in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.advertiserGeneration == gen else {
                        connection.cancel()
                        return
                    }
                    self.handleIncomingConnection(connection)
                }
            },
            onStateChanged: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.advertiserGeneration == gen else { return }
                    switch state {
                    case .ready:
                        self.isNetworkRestricted = false
                    case .waiting(let error):
                        let desc = error.localizedDescription.lowercased()
                        if desc.contains("policy") || desc.contains("-65555") || desc.contains("denied") {
                            self.handleNetworkFailure(error)
                        } else {
                            self.logger.warning("Bonjour 广播进入 waiting 状态，尝试路径恢复: \(error.localizedDescription)")
                            self.scheduleNetworkRecovery(delay: 1.5, reason: "Bonjour 广播进入 waiting 状态")
                        }
                    case .failed(let error):
                        let desc = error.localizedDescription.lowercased()
                        if desc.contains("policy") || desc.contains("-65555") || desc.contains("denied") {
                            self.handleNetworkFailure(error)
                        } else {
                            self.logger.warning("Bonjour 广播异常，1秒后尝试自动恢复: \(error.localizedDescription)")
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            if self.isRunning && self.advertiserGeneration == gen {
                                self.restart()
                            }
                        }
                    default:
                        break
                    }
                }
            }
        )

        do {
            try adv.startAdvertising(
                deviceId: currentDeviceId,
                deviceName: currentDeviceName,
                deviceType: currentDeviceType.rawValue
            )
            self.advertiser = adv
        } catch {
            logger.error("Bonjour 广播启动失败: \(error.localizedDescription)")
        }
    }

    private func startBrowser() {
        browser?.stopBrowsing()
        browser = nil
        browserGeneration &+= 1
        let gen = browserGeneration

        let brw = BonjourBrowser(
            onDevicesUpdated: { [weak self] devices, endpoints in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.browserGeneration == gen else { return }
                    if self.isNetworkRestricted {
                        self.isNetworkRestricted = false
                    }
                    self.handleDiscoveredDevicesUpdate(devices, endpoints: endpoints)
                }
            },
            onStateChanged: { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.browserGeneration == gen else { return }
                    switch state {
                    case .ready:
                        self.isNetworkRestricted = false
                    case .waiting(let error):
                        let desc = error.localizedDescription.lowercased()
                        if desc.contains("policy") || desc.contains("-65555") || desc.contains("denied") {
                            self.handleNetworkFailure(error)
                        } else {
                            self.logger.warning("Bonjour 扫描进入 waiting 状态，尝试路径恢复: \(error.localizedDescription)")
                            self.scheduleNetworkRecovery(delay: 1.5, reason: "Bonjour 扫描进入 waiting 状态")
                        }
                    case .failed(let error):
                        let desc = error.localizedDescription.lowercased()
                        if desc.contains("policy") || desc.contains("-65555") || desc.contains("denied") {
                            self.handleNetworkFailure(error)
                        } else {
                            self.logger.warning("Bonjour 扫描异常，1秒后尝试自动恢复: \(error.localizedDescription)")
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            if self.isRunning && self.browserGeneration == gen {
                                self.restart()
                            }
                        }
                    default:
                        break
                    }
                }
            }
        )

        brw.startBrowsing(currentDeviceId: currentDeviceId)
        self.browser = brw
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        lastPathFingerprint = nil

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let fingerprint = NetworkPathFingerprint(path: path)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(fingerprint)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathMonitorQueue)
    }

    private func handleNetworkPathUpdate(_ fingerprint: NetworkPathFingerprint) {
        guard isRunning else { return }
        guard let previous = lastPathFingerprint else {
            lastPathFingerprint = fingerprint
            let initialIfaces = fingerprint.interfaces.map { "\($0.name)(\($0.kind))" }.sorted().joined(separator: ",")
            DiagnosticLogger.shared.info(
                category: .network,
                event: "net.path_initial",
                fields: [
                    ("status", fingerprint.status.rawValue),
                    ("ifaces", initialIfaces.isEmpty ? "none" : initialIfaces)
                ]
            )
            return
        }
        guard previous != fingerprint else { return }

        let added = fingerprint.interfaces.subtracting(previous.interfaces).map { "\($0.name)(\($0.kind))" }.sorted()
        let removed = previous.interfaces.subtracting(fingerprint.interfaces).map { "\($0.name)(\($0.kind))" }.sorted()
        let allIfaces = fingerprint.interfaces.map { "\($0.name)(\($0.kind))" }.sorted()

        lastPathFingerprint = fingerprint
        logger.info("检测到网络路径变化 (\(previous.status.rawValue) -> \(fingerprint.status.rawValue))，计划温和恢复发现服务")
        DiagnosticLogger.shared.info(
            category: .network,
            event: "net.path_update",
            fields: [
                ("prevStatus", previous.status.rawValue),
                ("status", fingerprint.status.rawValue),
                ("added", added.isEmpty ? "none" : added.joined(separator: ",")),
                ("removed", removed.isEmpty ? "none" : removed.joined(separator: ",")),
                ("ifaces", allIfaces.isEmpty ? "none" : allIfaces.joined(separator: ","))
            ]
        )
        scheduleNetworkRecovery(delay: 1.5, reason: "网络路径变更")
    }

    private func scheduleNetworkRecovery(delay: TimeInterval, reason: String) {
        networkRecoveryTask?.cancel()
        networkRecoveryTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.networkRecoveryTask = nil
            self.recoverDiscoveryAfterNetworkChange(reason: reason)
        }
    }

    internal func recoverDiscoveryAfterNetworkChange(reason: String) {
        guard isRunning else { return }
        logger.info("触发温和网络发现恢复，原因: \(reason)")

        let staleEntries = activeConnections.filter { !$0.value.isReady || !$0.value.isViable }
        var staleConnections: [ObjectIdentifier: PeerConnection] = [:]
        for (key, conn) in staleEntries {
            activeConnections.removeValue(forKey: key)
            staleConnections[ObjectIdentifier(conn)] = conn
        }
        for (_, conn) in inFlightConnections {
            staleConnections[ObjectIdentifier(conn)] = conn
        }
        inFlightConnections.removeAll()
        for conn in staleConnections.values {
            conn.close()
        }
        DiagnosticLogger.shared.info(
            category: .network,
            event: "net.recovery",
            fields: [
                ("reason", reason),
                ("staleConnCount", "\(staleConnections.count)"),
                ("activeConnCount", "\(activeConnections.count)")
            ]
        )

        startAdvertiser()
        startBrowser()
    }

    internal func handleDiscoveredDevicesUpdate(_ devices: [PeerDevice], endpoints: [String: NWEndpoint]) {
        if !Self.areDeviceListsVisuallyEqual(nearbyDevices, devices) {
            nearbyDevices = devices
        }
        endpointMap = endpoints

        let onlineIds = Set(devices.map { $0.id })
        var ipMap: [String: String] = [:]
        for device in devices {
            if let ip = device.ipAddress {
                ipMap[device.id] = ip
            }
        }

        // 覆盖 4 秒离线宽限期内对端快速重启的场景：
        // 若已授权设备从 Bonjour 中消失后重新出现，且当前无健康活跃连接，则主动触发一次轻量同步
        let reappearedAuthorizedWithoutConn = AuthorizedDeviceManager.shared.authorizedDevices
            .filter { dev in
                guard OnlinePresenceTracker.matches(dev.id, in: onlineIds),
                      !OnlinePresenceTracker.matches(dev.id, in: previousDiscoveredIds) else {
                    return false
                }
                let conn = findConnection(for: dev.id, in: activeConnections)
                return !(conn?.isReady == true && conn?.isViable == true)
            }
            .map { $0.id }

        previousDiscoveredIds = onlineIds

        let newlyOnlineIds = reconcileOnlinePresence(discoveredIds: onlineIds, ipMap: ipMap)
        let extraSyncIds = reappearedAuthorizedWithoutConn.filter { !newlyOnlineIds.contains($0) }
        if !extraSyncIds.isEmpty {
            syncLiveBoardState(to: extraSyncIds)
        }

        let nextStatus = devices.isEmpty ? "局域网待命 (未发现邻居)" : "已发现 \(devices.count) 台设备"
        if statusMessage != nextStatus {
            statusMessage = nextStatus
        }
    }

    @discardableResult
    private func reconcileOnlinePresence(discoveredIds: Set<String>, ipMap: [String: String]) -> [String] {
        let healthyConnIds = Set(activeConnections.compactMap { ($0.value.isReady && $0.value.isViable) ? $0.key : nil })
        var newlyOnlineIds: [String] = []
        presenceTracker.reconcile(
            discoveredIds: discoveredIds,
            healthyConnectionIds: healthyConnIds,
            ipMap: ipMap,
            manager: AuthorizedDeviceManager.shared
        ) { [weak self] ids in
            newlyOnlineIds = ids
            self?.syncLiveBoardState(to: ids)
        }
        return newlyOnlineIds
    }

    private func reconcileOnlinePresenceWithCurrentState() {
        let discoveredIds = Set(nearbyDevices.map { $0.id })
        var ipMap: [String: String] = [:]
        for device in nearbyDevices {
            if let ip = device.ipAddress {
                ipMap[device.id] = ip
            }
        }
        reconcileOnlinePresence(discoveredIds: discoveredIds, ipMap: ipMap)
    }

    /// 处理对端接入的进站 TCP 连接
    public func handleIncomingConnection(_ connection: NWConnection) {
        logger.info("收到来自对端设备的 TCP 接入连接: \(String(describing: connection.endpoint))")
        let connId = UUID()
        let peerConn = PeerConnection(connection: connection, direction: "inbound")
        DiagnosticLogger.shared.info(
            category: .connection,
            event: "conn.incoming",
            fields: [
                ("conn", peerConn.connectionId),
                ("endpoint", NetworkDiagnostics.describeEndpoint(connection.endpoint))
            ]
        )
        pendingConnections[connId] = peerConn
        setupPeerConnectionHandlers(peerConn, connectionId: connId)
        peerConn.start()
    }

    /// 处理局域网受限或权限被拒异常降级
    public func handleNetworkFailure(_ error: Error) {
        logger.error("局域网服务异常中断或本地网络权限受限: \(error.localizedDescription)")
        DiagnosticLogger.shared.error(
            category: .network,
            event: "net.restricted",
            fields: [("err", error.localizedDescription)]
        )
        isNetworkRestricted = true
        statusMessage = "本地网络受限或权限被拒，请在系统设置中开启权限"
        stop()
    }

    /// 停止局域网广播与监听
    public func stop() {
        #if os(iOS)
        endCurrentBackgroundTask()
        didEnterBackgroundSinceActive = false
        #endif
        guard isRunning else { return }
        isRunning = false
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathFingerprint = nil
        presenceTracker.reset()
        advertiserGeneration &+= 1
        browserGeneration &+= 1
        advertiser?.stopAdvertising()
        advertiser = nil
        browser?.stopBrowsing()
        browser = nil
        nearbyDevices.removeAll()
        endpointMap.removeAll()
        previousDiscoveredIds.removeAll()

        var allConnectionsToClose: [ObjectIdentifier: PeerConnection] = [:]
        for conn in activeConnections.values {
            allConnectionsToClose[ObjectIdentifier(conn)] = conn
        }
        for conn in inFlightConnections.values {
            allConnectionsToClose[ObjectIdentifier(conn)] = conn
        }
        for conn in pendingConnections.values {
            allConnectionsToClose[ObjectIdentifier(conn)] = conn
        }
        activeConnections.removeAll()
        inFlightConnections.removeAll()
        pendingConnections.removeAll()
        for conn in allConnectionsToClose.values {
            conn.close()
        }
        pairingTarget = nil
        incomingPairingSession = nil

        // 停止发现后，所有已授权设备状态回退为离线 (isOnline = false)
        AuthorizedDeviceManager.shared.syncOnlineStatus(with: [])
        if !isNetworkRestricted {
            statusMessage = "服务已暂停"
        }
        DiagnosticLogger.shared.info(
            category: .lifecycle,
            event: "discovery.stop",
            fields: [("restricted", "\(isNetworkRestricted)")]
        )
        logger.info("已注销局域网发现与广播")
    }

    /// 重启服务
    public func restart() {
        DiagnosticLogger.shared.info(category: .lifecycle, event: "discovery.restart")
        stop()
        start()
    }

    // MARK: - 前后台自适应生命周期管理 (含 iOS 5 秒 Watchdog 防强杀优雅休眠)

    public func handleBackgroundExpiration() {
        logger.warning("系统后台时间即将耗尽，安全退出广播以防 Watchdog 强杀...")
        DiagnosticLogger.shared.warning(category: .lifecycle, event: "life.bg_expiration")
        stop()
        #if os(iOS)
        endCurrentBackgroundTask()
        #endif
    }

    public func handleAppEnteredBackground() {
        scheduleLiveBoardPersistence(immediate: true)
        DiagnosticLogger.shared.info(category: .lifecycle, event: "life.enter_background")
        #if os(iOS)
        didEnterBackgroundSinceActive = true
        guard isRunning else { return }
        endCurrentBackgroundTask()

        logger.info("应用退入后台，申请系统后台保活任务配额...")
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "com.easysend.background-discovery") { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleBackgroundExpiration()
            }
        }

        backgroundMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let remaining = UIApplication.shared.backgroundTimeRemaining
                    if remaining <= Self.backgroundGracefulSleepThreshold && self.backgroundTaskId != .invalid {
                        self.logger.info("后台剩余时间仅 \(remaining)s，主动优雅休眠...")
                        self.handleBackgroundExpiration()
                    }
                }
            }
        }
        #endif
    }

    public func handleAppBecameActive() {
        DiagnosticLogger.shared.info(category: .lifecycle, event: "life.become_active", fields: [("isRunning", "\(isRunning)")])
        #if os(iOS)
        endCurrentBackgroundTask()
        let wasInBackground = didEnterBackgroundSinceActive
        didEnterBackgroundSinceActive = false
        if !isRunning {
            logger.info("应用切回前台，重启局域网发现服务...")
            restart()
        } else if wasInBackground {
            recoverDiscoveryAfterNetworkChange(reason: "iOS 应用切回前台")
            syncLiveBoardWithAllOnlinePeers()
        } else {
            syncLiveBoardWithAllOnlinePeers()
        }
        #elseif os(macOS)
        if !isRunning {
            start()
        } else {
            syncLiveBoardWithAllOnlinePeers()
        }
        #endif
    }

    #if os(iOS)
    private func endCurrentBackgroundTask() {
        backgroundMonitorTask?.cancel()
        backgroundMonitorTask = nil
        if backgroundTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskId)
            backgroundTaskId = .invalid
        }
    }
    #endif

    /// 触发重新扫描 (供 UI 按钮调用)
    public func triggerRescan() {
        isScanning = true
        DiagnosticLogger.shared.info(category: .discovery, event: "discovery.manual_rescan")
        if isRunning {
            startAdvertiser()
            startBrowser()
            reconcileOnlinePresenceWithCurrentState()
        } else {
            browser?.stopBrowsing()
            browser?.startBrowsing(currentDeviceId: currentDeviceId)
        }

        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await MainActor.run {
                self.isScanning = false
            }
        }
    }

    public func endpoint(for deviceId: String) -> NWEndpoint? {
        endpointMap[deviceId] ?? endpointMap.first(where: {
            !deviceId.isEmpty && ($0.key.hasPrefix(deviceId) || deviceId.hasPrefix($0.key))
        })?.value
    }

    // MARK: - 互信配对核心握手流程 (Pairing Handshake)

    /// 发起方：主动发起对端配对，弹出 6 位授权码输入框并向对方发送 pairingRequest
    public func initiatePairing(with target: PeerDevice) async {
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.initiate",
            fields: [
                ("peer", DiagnosticLogger.shortId(target.id)),
                ("type", target.deviceType.rawValue)
            ]
        )
        pairingTarget = PairingTargetState(device: target, isVerifying: false, errorMessage: nil)
        do {
            let (conn, wasReused) = try await obtainConnectionWithReuseFlag(for: target.id)
            let request = EasyMessage.pairingRequest(
                id: UUID(),
                senderDeviceId: currentDeviceId,
                senderName: currentDeviceName,
                senderType: currentDeviceType
            )
            do {
                try await conn.send(message: request)
            } catch {
                evictConnection(conn, for: target.id)
                if wasReused {
                    let freshConn = try await obtainConnection(for: target.id)
                    do {
                        try await freshConn.send(message: request)
                    } catch let retryError {
                        evictConnection(freshConn, for: target.id)
                        throw retryError
                    }
                } else {
                    throw error
                }
            }
            logger.info("已成功向「\(target.name)」发送配对请求")
        } catch {
            logger.error("向「\(target.name)」发起配对失败: \(error.localizedDescription)")
            DiagnosticLogger.shared.error(
                category: .pairing,
                event: "pairing.initiate_fail",
                fields: [("peer", DiagnosticLogger.shortId(target.id)), ("err", error.localizedDescription)]
            )
            pairingTarget?.errorMessage = "连接对端失败: \(error.localizedDescription)"
        }
    }

    /// 发起方：用户在输入框中填入对方屏幕展示的 6 位数字并提交校验
    public func submitPairingCode(_ code: String) async {
        guard let target = pairingTarget?.device else { return }
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.verify_submit",
            fields: [("peer", DiagnosticLogger.shortId(target.id)), ("codeLen", "\(code.count)")]
        )
        pairingTarget?.isVerifying = true
        pairingTarget?.errorMessage = nil

        do {
            let (conn, wasReused) = try await obtainConnectionWithReuseFlag(for: target.id)
            let verify = EasyMessage.pairingVerify(
                id: UUID(),
                senderDeviceId: currentDeviceId,
                targetDeviceId: target.id,
                code: code
            )
            do {
                try await conn.send(message: verify)
            } catch {
                evictConnection(conn, for: target.id)
                if wasReused {
                    let freshConn = try await obtainConnection(for: target.id)
                    do {
                        try await freshConn.send(message: verify)
                    } catch let retryError {
                        evictConnection(freshConn, for: target.id)
                        throw retryError
                    }
                } else {
                    throw error
                }
            }
            logger.info("已提交 6 位授权码至「\(target.name)」等待核验")
        } catch {
            logger.error("向「\(target.name)」提交授权码失败: \(error.localizedDescription)")
            DiagnosticLogger.shared.error(
                category: .pairing,
                event: "pairing.verify_submit_fail",
                fields: [("peer", DiagnosticLogger.shortId(target.id)), ("err", error.localizedDescription)]
            )
            pairingTarget?.isVerifying = false
            pairingTarget?.errorMessage = "网络提交失败: \(error.localizedDescription)"
        }
    }

    /// 发起方：主动取消配对弹窗
    public func cancelPairing() {
        if let target = pairingTarget?.device {
            DiagnosticLogger.shared.info(
                category: .pairing,
                event: "pairing.cancelled",
                fields: [("peer", DiagnosticLogger.shortId(target.id))]
            )
        }
        pairingTarget = nil
    }

    /// 接收方：拒绝对端发起的配对请求并关闭弹窗
    public func rejectIncomingPairing() {
        guard let session = incomingPairingSession else { return }
        DiagnosticLogger.shared.info(
            category: .pairing,
            event: "pairing.rejected_incoming",
            fields: [("peer", DiagnosticLogger.shortId(session.senderDeviceId))]
        )
        let conn = activeConnections[session.senderDeviceId] ?? activeConnections.first(where: {
            !session.senderDeviceId.isEmpty && ($0.key.hasPrefix(session.senderDeviceId) || session.senderDeviceId.hasPrefix($0.key))
        })?.value
        if let conn {
            let rejectResult = EasyMessage.pairingResult(
                id: session.requestId,
                success: false,
                message: "对方已取消或拒绝配对",
                deviceId: currentDeviceId,
                deviceName: currentDeviceName,
                deviceType: currentDeviceType
            )
            Task {
                try? await conn.send(message: rejectResult)
            }
        }
        incomingPairingSession = nil
    }

    // MARK: - 实时文本、文件与协同画板传输 (Chat & Transfer & LiveBoard)

    /// 向指定已授权设备发送文本聊天消息
    public func sendTextMessage(_ text: String, to targetDeviceId: String) async throws {
        let authManager = AuthorizedDeviceManager.shared
        guard authManager.isAuthorized(deviceId: targetDeviceId) else {
            throw EasySendError.unverifiedDeviceBlocked(deviceId: targetDeviceId)
        }

        let (peerConn, wasReused) = try await obtainConnectionWithReuseFlag(for: targetDeviceId)
        let msgId = UUID()
        let now = Date()

        let outgoingMsg = ChatMessage(
            id: msgId,
            peerDeviceId: targetDeviceId,
            direction: .outgoing,
            payloadType: .text,
            textContent: text,
            transferStatus: .success,
            transferProgress: 1.0,
            senderDeviceId: currentDeviceId,
            senderName: currentDeviceName,
            timestamp: now
        )
        try await ChatStorageService.shared.appendMessage(outgoingMsg)
        NotificationCenter.default.post(name: .chatMessagesUpdated, object: targetDeviceId)

        let netMessage = EasyMessage.text(
            id: msgId,
            text: text,
            senderName: currentDeviceName,
            senderDeviceId: currentDeviceId,
            timestamp: now
        )
        let sendStart = CFAbsoluteTimeGetCurrent()
        do {
            try await peerConn.send(message: netMessage)
            logMessageSendSuccess(targetDeviceId: targetDeviceId, chars: text.count, conn: peerConn, startedAt: sendStart)
        } catch {
            evictConnection(peerConn, for: targetDeviceId)
            if wasReused {
                let retryStart = CFAbsoluteTimeGetCurrent()
                let freshConn: PeerConnection
                do {
                    freshConn = try await obtainConnection(for: targetDeviceId)
                } catch let reconnectError {
                    logMessageSendFailure(targetDeviceId: targetDeviceId, chars: text.count, conn: peerConn, error: reconnectError)
                    throw reconnectError
                }
                do {
                    try await freshConn.send(message: netMessage)
                    logMessageSendSuccess(targetDeviceId: targetDeviceId, chars: text.count, conn: freshConn, startedAt: retryStart)
                } catch let retryError {
                    evictConnection(freshConn, for: targetDeviceId)
                    logMessageSendFailure(targetDeviceId: targetDeviceId, chars: text.count, conn: freshConn, error: retryError)
                    throw retryError
                }
            } else {
                logMessageSendFailure(targetDeviceId: targetDeviceId, chars: text.count, conn: peerConn, error: error)
                throw error
            }
        }
        HapticFeedbackService.shared.triggerSuccessFeedback()
        logger.info("文本消息已成功发出至对端「\(targetDeviceId)」")
    }

    private func logMessageSendSuccess(targetDeviceId: String, chars: Int, conn: PeerConnection, startedAt: CFAbsoluteTime) {
        let sendMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0
        let snap = conn.currentLinkSnapshot
        DiagnosticLogger.shared.info(
            category: .connection,
            event: "msg.send_ok",
            fields: [
                ("peer", DiagnosticLogger.shortId(targetDeviceId)),
                ("chars", "\(chars)"),
                ("conn", conn.connectionId),
                ("medium", snap.medium.rawValue),
                ("iface", snap.primaryInterfaceName),
                ("sendMs", String(format: "%.1f", sendMs))
            ]
        )
    }

    private func logMessageSendFailure(targetDeviceId: String, chars: Int, conn: PeerConnection, error: Error) {
        let snap = conn.currentLinkSnapshot
        DiagnosticLogger.shared.error(
            category: .connection,
            event: "msg.send_fail",
            fields: [
                ("peer", DiagnosticLogger.shortId(targetDeviceId)),
                ("chars", "\(chars)"),
                ("conn", conn.connectionId),
                ("medium", snap.medium.rawValue),
                ("iface", snap.primaryInterfaceName),
                ("err", error.localizedDescription)
            ]
        )
    }

    /// 向指定已授权设备流式发送本地文件或图片 (256KB 分块)
    @discardableResult
    public func sendFile(
        at fileURL: URL,
        to targetDeviceId: String,
        existingMessageId: UUID? = nil
    ) async throws -> UUID {
        let authManager = AuthorizedDeviceManager.shared
        guard authManager.isAuthorized(deviceId: targetDeviceId) else {
            throw EasySendError.unverifiedDeviceBlocked(deviceId: targetDeviceId)
        }

        let didStartSec = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didStartSec {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        let standardizedURL = fileURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardizedURL.path) else {
            throw EasySendError.securitySandboxDenied
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: standardizedURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let ext = standardizedURL.pathExtension.lowercased()
        let isImage = ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp"].contains(ext)

        let messageId = existingMessageId ?? UUID()
        let sessionId = UUID()
        let now = Date()

        let outgoingMsg = ChatMessage(
            id: messageId,
            peerDeviceId: targetDeviceId,
            direction: .outgoing,
            payloadType: isImage ? .image : .file,
            fileName: standardizedURL.lastPathComponent,
            fileSize: fileSize,
            transferStatus: .transferring,
            transferProgress: 0.0,
            localRelativePath: standardizedURL.path,
            senderDeviceId: currentDeviceId,
            senderName: currentDeviceName,
            lastAccessedAt: now,
            timestamp: now
        )
        activeTransferSessions[sessionId] = (messageId: messageId, deviceId: targetDeviceId)
        try await ChatStorageService.shared.appendMessage(outgoingMsg)
        NotificationCenter.default.post(name: .chatMessagesUpdated, object: targetDeviceId)

        let sidShort = DiagnosticLogger.shortId(sessionId.uuidString)
        let peerShort = DiagnosticLogger.shortId(targetDeviceId)
        let hadHealthyConn = findConnection(for: targetDeviceId, in: activeConnections)
            .map { $0.isReady && $0.isViable } ?? false

        do {
            let connectStart = CFAbsoluteTimeGetCurrent()
            let peerConn = try await obtainConnection(for: targetDeviceId)
            let connectMs = (CFAbsoluteTimeGetCurrent() - connectStart) * 1000.0
            let snap = peerConn.currentLinkSnapshot
            let connAgeSec = Date().timeIntervalSince(peerConn.createdAt)

            var initFields: [(String, String)] = [
                ("sid", sidShort),
                ("peer", peerShort),
                ("file", standardizedURL.lastPathComponent),
                ("sizeBytes", "\(fileSize)"),
                ("conn", peerConn.connectionId),
                ("connReused", "\(hadHealthyConn)"),
                ("connAgeSec", String(format: "%.1f", connAgeSec)),
                ("connectMs", String(format: "%.1f", connectMs)),
                ("betterPath", "\(peerConn.didSeeBetterPath)")
            ]
            initFields.append(contentsOf: snap.toLogFields())
            DiagnosticLogger.shared.info(
                category: .transfer,
                event: "transfer.send_init",
                fields: initFields
            )

            // 周期采样内核 TCP RTT / 重传率 / 乱序字节 / 无线制式（每 2 秒一次）
            let initialPendingReport = peerConn.startDataTransferReport()
            let samplingTask = Task.detached(priority: .utility) { [weak peerConn] in
                var currentPending = initialPendingReport
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let conn = peerConn else { break }
                    if let metrics = await conn.collectTransferMetrics(from: currentPending) {
                        var fields: [(String, String)] = [
                            ("sid", sidShort),
                            ("dir", "send"),
                            ("conn", conn.connectionId),
                            ("betterPath", "\(conn.didSeeBetterPath)")
                        ]
                        fields.append(contentsOf: metrics.toLogFields())
                        DiagnosticLogger.shared.info(
                            category: .transfer,
                            event: "transfer.tcp_sample",
                            fields: fields
                        )
                    }
                    guard !Task.isCancelled else { break }
                    currentPending = conn.startDataTransferReport()
                }
            }
            defer {
                samplingTask.cancel()
            }

            let finalReport = peerConn.startDataTransferReport()
            do {
                _ = try await fileTransferPipeline.enqueueSend(
                    fileURL: standardizedURL,
                    messageId: messageId,
                    sessionId: sessionId,
                    to: targetDeviceId
                ) { frame in
                    if frame.type == .fileChunk {
                        try await peerConn.sendPipelined(frame: frame, maxInFlight: 4)
                    } else {
                        try await peerConn.flushPipelinedSends()
                        try await peerConn.send(frame: frame)
                    }
                }
            } catch {
                samplingTask.cancel()
                if let metrics = await peerConn.collectTransferMetrics(from: finalReport) {
                    var fields: [(String, String)] = [
                        ("sid", sidShort),
                        ("dir", "send"),
                        ("status", "failed"),
                        ("conn", peerConn.connectionId),
                        ("betterPath", "\(peerConn.didSeeBetterPath)")
                    ]
                    fields.append(contentsOf: metrics.toLogFields())
                    DiagnosticLogger.shared.warning(
                        category: .transfer,
                        event: "transfer.tcp_final",
                        fields: fields
                    )
                }
                let shouldEvict: Bool
                if let easyErr = error as? EasySendError {
                    switch easyErr {
                    case .transferAbortedCleaned, .securitySandboxDenied, .hardLimitExceeded:
                        shouldEvict = false
                    default:
                        shouldEvict = true
                    }
                } else {
                    shouldEvict = true
                }
                if shouldEvict {
                    evictConnection(peerConn, for: targetDeviceId)
                }
                throw error
            }

            samplingTask.cancel()
            if let metrics = await peerConn.collectTransferMetrics(from: finalReport) {
                var fields: [(String, String)] = [
                    ("sid", sidShort),
                    ("dir", "send"),
                    ("status", "success"),
                    ("conn", peerConn.connectionId),
                    ("betterPath", "\(peerConn.didSeeBetterPath)")
                ]
                fields.append(contentsOf: metrics.toLogFields())
                DiagnosticLogger.shared.info(
                    category: .transfer,
                    event: "transfer.tcp_final",
                    fields: fields
                )
            }

            try? await ChatStorageService.shared.updateMessageStatus(
                id: messageId,
                deviceId: targetDeviceId,
                status: .success,
                progress: 1.0,
                localRelativePath: standardizedURL.path
            )
            activeTransferSessions.removeValue(forKey: sessionId)
            NotificationCenter.default.post(name: .chatMessagesUpdated, object: targetDeviceId)
            HapticFeedbackService.shared.triggerSuccessFeedback()
            logger.info("文件「\(standardizedURL.lastPathComponent)」流式发送完成")
            return messageId
        } catch {
            activeTransferSessions.removeValue(forKey: sessionId)
            try? await ChatStorageService.shared.updateMessageStatus(
                id: messageId,
                deviceId: targetDeviceId,
                status: .failed,
                progress: 0.0
            )
            NotificationCenter.default.post(name: .chatMessagesUpdated, object: targetDeviceId)
            DiagnosticLogger.shared.error(
                category: .transfer,
                event: "transfer.send_error",
                fields: [
                    ("sid", sidShort),
                    ("peer", peerShort),
                    ("file", standardizedURL.lastPathComponent),
                    ("err", error.localizedDescription)
                ]
            )
            logger.error("文件发送失败: \(error.localizedDescription)")
            throw error
        }
    }

    /// 广播 CRDT 实时文案画板增量至所有在线且已授权的对端设备 (保持顺序发送与本地持久化)
    public func broadcastLiveBoardDelta(_ delta: OperationDelta) async {
        scheduleLiveBoardPersistence(immediate: delta.fullText.isEmpty)
        guard !delta.operations.isEmpty else { return }
        guard let payload = try? JSONEncoder().encode(delta) else { return }
        let frame = EasyFrame(type: .crdtSyncDelta, payload: payload)

        // 严格安全隔离：仅同步给已授权且当前在线的设备
        let targetDeviceIds = AuthorizedDeviceManager.shared.authorizedDevices
            .filter { $0.isOnline }
            .map { $0.id }
        guard !targetDeviceIds.isEmpty else { return }

        let previousTask = liveBoardBroadcastTail
        let orderedTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                for deviceId in targetDeviceIds {
                    group.addTask { [weak self] in
                        await self?.sendLiveBoardFrame(frame, to: deviceId)
                    }
                }
            }
        }
        liveBoardBroadcastTail = orderedTask
        await orderedTask.value
    }

    /// 当互信设备上线、完成配对或应用回到前台时，主动同步当前实时画板全量状态
    public func syncLiveBoardState(to deviceIds: [String], requestReply: Bool = true) {
        let uniqueAuthorizedIds = Array(Set(deviceIds)).filter {
            AuthorizedDeviceManager.shared.isAuthorized(deviceId: $0)
        }
        guard !uniqueAuthorizedIds.isEmpty else { return }

        let snapshot = crdtEngine.currentState
        let syncPayload = LiveBoardStateSyncPayload(
            senderDeviceId: currentDeviceId,
            state: snapshot,
            requestReply: requestReply
        )
        guard let encodedPayload = try? JSONEncoder().encode(syncPayload) else { return }
        let frame = EasyFrame(type: .crdtSyncState, payload: encodedPayload)

        for deviceId in uniqueAuthorizedIds {
            Task { @MainActor [weak self] in
                await self?.sendLiveBoardFrame(frame, to: deviceId)
            }
        }
    }

    /// 向当前所有已授权在线设备发起画板状态对齐
    public func syncLiveBoardWithAllOnlinePeers() {
        let onlineIds = AuthorizedDeviceManager.shared.authorizedDevices
            .filter { $0.isOnline }
            .map { $0.id }
        syncLiveBoardState(to: onlineIds, requestReply: true)
    }

    /// 向指定设备发送画板协议帧；若复用连接已失效则自动剔除死连接并重连一次
    private func sendLiveBoardFrame(_ frame: EasyFrame, to deviceId: String) async {
        do {
            let conn = try await obtainConnection(for: deviceId)
            do {
                try await conn.send(frame: frame)
            } catch {
                evictConnection(conn, for: deviceId)
                let freshConn = try await obtainConnection(for: deviceId)
                try await freshConn.send(frame: frame)
            }
        } catch {
            logger.debug("发送画板帧至「\(deviceId)」未完成: \(error.localizedDescription)")
        }
    }

    private func findConnection(for deviceId: String, in map: [String: PeerConnection]) -> PeerConnection? {
        if let exact = map[deviceId] {
            return exact
        }
        guard !deviceId.isEmpty else { return nil }
        return map.first(where: { $0.key.hasPrefix(deviceId) || deviceId.hasPrefix($0.key) })?.value
    }

    private func storeConnection(_ conn: PeerConnection, for deviceId: String, in map: inout [String: PeerConnection]) {
        map[deviceId] = conn
        if deviceId.count > 8 {
            map[String(deviceId.prefix(8))] = conn
        }
    }

    @discardableResult
    private func removeConnection(_ conn: PeerConnection, for deviceId: String, from map: inout [String: PeerConnection]) -> Bool {
        var didRemove = false
        let keysToRemove = map.compactMap { key, value -> String? in
            guard value === conn else { return nil }
            let matches = key == deviceId || (!deviceId.isEmpty && (key.hasPrefix(deviceId) || deviceId.hasPrefix(key)))
            return matches ? key : nil
        }
        for key in keysToRemove {
            map.removeValue(forKey: key)
            didRemove = true
        }
        return didRemove
    }

    private func evictInFlightConnection(_ conn: PeerConnection, for deviceId: String) {
        _ = removeConnection(conn, for: deviceId, from: &inFlightConnections)
        conn.close()
    }

    private func evictConnection(_ conn: PeerConnection, for deviceId: String) {
        _ = removeConnection(conn, for: deviceId, from: &activeConnections)
        _ = removeConnection(conn, for: deviceId, from: &inFlightConnections)
        conn.close()
    }

    /// 供单元测试注入连接池状态
    internal func registerConnectionForTesting(_ conn: PeerConnection, for deviceId: String, inFlight: Bool) {
        if inFlight {
            storeConnection(conn, for: deviceId, in: &inFlightConnections)
        } else {
            storeConnection(conn, for: deviceId, in: &activeConnections)
        }
    }

    /// 主动断开并清理指定设备的所有连接与在途会话（如吊销授信时调用）
    internal func disconnectPeer(deviceId: String) {
        guard !deviceId.isEmpty else { return }
        var connectionsToClose: [ObjectIdentifier: PeerConnection] = [:]

        let activeKeys = activeConnections.keys.filter {
            $0 == deviceId || $0.hasPrefix(deviceId) || deviceId.hasPrefix($0)
        }
        for key in activeKeys {
            if let conn = activeConnections.removeValue(forKey: key) {
                connectionsToClose[ObjectIdentifier(conn)] = conn
            }
        }

        let inFlightKeys = inFlightConnections.keys.filter {
            $0 == deviceId || $0.hasPrefix(deviceId) || deviceId.hasPrefix($0)
        }
        for key in inFlightKeys {
            if let conn = inFlightConnections.removeValue(forKey: key) {
                connectionsToClose[ObjectIdentifier(conn)] = conn
            }
        }

        for conn in connectionsToClose.values {
            conn.close()
        }

        if let target = pairingTarget?.device,
           (target.id == deviceId || target.id.hasPrefix(deviceId) || deviceId.hasPrefix(target.id)) {
            pairingTarget = nil
        }
        if let session = incomingPairingSession,
           (session.senderDeviceId == deviceId || session.senderDeviceId.hasPrefix(deviceId) || deviceId.hasPrefix(session.senderDeviceId)) {
            incomingPairingSession = nil
        }

        Task { [weak self] in
            guard let self else { return }
            await self.fileTransferPipeline.cancelIncomingTransfers(from: deviceId)
        }
        reconcileOnlinePresenceWithCurrentState()

        if !connectionsToClose.isEmpty {
            DiagnosticLogger.shared.info(
                category: .connection,
                event: "conn.disconnected_on_revoke",
                fields: [
                    ("peer", DiagnosticLogger.shortId(deviceId)),
                    ("count", "\(connectionsToClose.count)")
                ]
            )
        }
    }

    private func scheduleLiveBoardPersistence(immediate: Bool = false) {
        liveBoardSaveTask?.cancel()
        liveBoardSaveTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            let snapshot = self.crdtEngine.currentState
            await LiveBoardStorage.shared.saveState(snapshot)
        }
    }

    /// 注册流式文件传输管道的接收端回调与异常观测
    private func setupPipelineCallbacks() async {
        await fileTransferPipeline.setOnFileStartReceived { [weak self] messageId, sessionId, senderDeviceId, senderName, fileName, fileSize, isImage in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeTransferSessions[sessionId] = (messageId: messageId, deviceId: senderDeviceId)
                let incoming = ChatMessage(
                    id: messageId,
                    peerDeviceId: senderDeviceId,
                    direction: .incoming,
                    payloadType: isImage ? .image : .file,
                    fileName: fileName,
                    fileSize: fileSize,
                    transferStatus: .transferring,
                    transferProgress: 0.0,
                    senderDeviceId: senderDeviceId,
                    senderName: senderName,
                    timestamp: Date()
                )
                try? await ChatStorageService.shared.appendMessage(incoming)
                NotificationCenter.default.post(name: .chatMessagesUpdated, object: senderDeviceId)
                NotificationCenter.default.post(
                    name: .incomingChatMessageReceived,
                    object: senderDeviceId,
                    userInfo: [
                        EasySendNotificationKey.deviceId: senderDeviceId,
                        EasySendNotificationKey.messageId: messageId.uuidString,
                        EasySendNotificationKey.payloadType: (isImage ? ChatMessage.PayloadType.image : ChatMessage.PayloadType.file).rawValue
                    ]
                )
            }
        }

        await fileTransferPipeline.setOnFileReceived { [weak self] messageId, senderDeviceId, senderName, fileName, fileSize, isImage, relativePath in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let completedMsg = ChatMessage(
                    id: messageId,
                    peerDeviceId: senderDeviceId,
                    direction: .incoming,
                    payloadType: isImage ? .image : .file,
                    fileName: fileName,
                    fileSize: fileSize,
                    transferStatus: .success,
                    transferProgress: 1.0,
                    localRelativePath: relativePath,
                    senderDeviceId: senderDeviceId,
                    senderName: senderName,
                    lastAccessedAt: Date(),
                    timestamp: Date()
                )
                try? await ChatStorageService.shared.appendMessage(completedMsg)
                StorageHygieneManager.shared.registerMessage(completedMsg)
                StorageHygieneManager.shared.recalculateCacheSize()
                NotificationCenter.default.post(name: .chatMessagesUpdated, object: senderDeviceId)
                HapticFeedbackService.shared.triggerSuccessFeedback()
                self.logger.info("接收端文件落盘成功并已刷新会话: \(fileName)")
            }
        }

        await fileTransferPipeline.addObserver { [weak self] event in
            switch event {
            case .completed(let sessionId, _):
                Task { @MainActor [weak self] in
                    self?.activeTransferSessions.removeValue(forKey: sessionId)
                }
            case .failed(let sessionId, _):
                Task { @MainActor [weak self] in
                    guard let self,
                          let meta = self.activeTransferSessions.removeValue(forKey: sessionId) else { return }
                    try? await ChatStorageService.shared.updateMessageStatus(
                        id: meta.messageId,
                        deviceId: meta.deviceId,
                        status: .failed,
                        progress: 0.0
                    )
                    NotificationCenter.default.post(name: .chatMessagesUpdated, object: meta.deviceId)
                }
            default:
                break
            }
        }
    }

    // MARK: - 连接复用与网络事件调度

    /// 获取或按需新建到指定设备的 TCP 链路
    public func obtainConnection(for deviceId: String) async throws -> PeerConnection {
        try await obtainConnectionWithReuseFlag(for: deviceId, timeout: 5.0).connection
    }

    /// 供内部与测试指定建连超时阈值
    internal func obtainConnection(for deviceId: String, timeout: TimeInterval) async throws -> PeerConnection {
        try await obtainConnectionWithReuseFlag(for: deviceId, timeout: timeout).connection
    }

    private func obtainConnectionWithReuseFlag(
        for deviceId: String,
        timeout: TimeInterval = 5.0
    ) async throws -> (connection: PeerConnection, wasReused: Bool) {
        // 1. 仅复用已就绪且路径可用的活跃连接；若命中僵尸/非就绪连接则立即淘汰
        if let existing = findConnection(for: deviceId, in: activeConnections) {
            if existing.isReady && existing.isViable {
                let snap = existing.currentLinkSnapshot
                DiagnosticLogger.shared.debug(
                    category: .connection,
                    event: "conn.reuse",
                    fields: [
                        ("peer", DiagnosticLogger.shortId(deviceId)),
                        ("conn", existing.connectionId),
                        ("ageSec", String(format: "%.1f", Date().timeIntervalSince(existing.createdAt))),
                        ("medium", snap.medium.rawValue),
                        ("iface", snap.primaryInterfaceName),
                        ("remote", snap.remoteEndpoint),
                        ("betterPath", "\(existing.didSeeBetterPath)")
                    ]
                )
                return (existing, true)
            } else {
                evictConnection(existing, for: deviceId)
            }
        }

        // 2. 并发建连去重：若已有在途握手连接且仍有效，等待同一握手完成
        if let pending = findConnection(for: deviceId, in: inFlightConnections) {
            if pending.isValid {
                do {
                    try await pending.waitUntilReady(timeout: timeout)
                    guard isRunning, pending.isReady, pending.isViable else {
                        evictInFlightConnection(pending, for: deviceId)
                        throw NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "连接未就绪"])
                    }
                    _ = removeConnection(pending, for: deviceId, from: &inFlightConnections)
                    if findConnection(for: deviceId, in: activeConnections) == nil {
                        storeConnection(pending, for: deviceId, in: &activeConnections)
                        if AuthorizedDeviceManager.shared.device(for: deviceId)?.isOnline == false {
                            reconcileOnlinePresenceWithCurrentState()
                        }
                    }
                    return (pending, false)
                } catch {
                    evictInFlightConnection(pending, for: deviceId)
                    throw error
                }
            } else {
                evictInFlightConnection(pending, for: deviceId)
            }
        }

        // 3. 优先使用 Bonjour 解析出的原生 NWEndpoint (支持点对点 AWDL/局域网动态端口)
        let nwConn: NWConnection
        let connSource: String
        let targetDesc: String
        let fallbackIP: String? = nearbyDevices.first(where: { $0.id == deviceId || (!deviceId.isEmpty && ($0.id.hasPrefix(deviceId) || deviceId.hasPrefix($0.id))) })?.ipAddress
            ?? AuthorizedDeviceManager.shared.authorizedDevices.first(where: { $0.id == deviceId || (!deviceId.isEmpty && ($0.id.hasPrefix(deviceId) || deviceId.hasPrefix($0.id))) })?.lastKnownIP
        let fallbackPort: UInt16? = nearbyDevices.first(where: { $0.id == deviceId || (!deviceId.isEmpty && ($0.id.hasPrefix(deviceId) || deviceId.hasPrefix($0.id))) })?.port

        if let endpoint = endpoint(for: deviceId) {
            let params = BonjourAdvertiser.makeNetworkParameters()
            nwConn = NWConnection(to: endpoint, using: params)
            connSource = "bonjour_endpoint"
            targetDesc = NetworkDiagnostics.describeEndpoint(endpoint)
        } else if let ip = fallbackIP, let targetPort = fallbackPort, targetPort > 0 {
            // 降级使用探知到的局域网 IP 与探测端口 (动态端口，非硬编码 52026)
            let host = NWEndpoint.Host(ip)
            let port = NWEndpoint.Port(rawValue: targetPort) ?? .init(integerLiteral: targetPort)
            let params = BonjourAdvertiser.makeNetworkParameters()
            nwConn = NWConnection(host: host, port: port, using: params)
            connSource = "fallback_ip_port"
            targetDesc = "\(ip):\(targetPort)"
        } else {
            DiagnosticLogger.shared.warning(
                category: .connection,
                event: "conn.offline",
                fields: [("peer", DiagnosticLogger.shortId(deviceId))]
            )
            throw EasySendError.deviceOffline(deviceId)
        }

        let peerConn = PeerConnection(connection: nwConn, direction: "outbound")
        let connectStart = CFAbsoluteTimeGetCurrent()
        DiagnosticLogger.shared.info(
            category: .connection,
            event: "conn.create",
            fields: [
                ("peer", DiagnosticLogger.shortId(deviceId)),
                ("conn", peerConn.connectionId),
                ("source", connSource),
                ("target", targetDesc)
            ]
        )
        storeConnection(peerConn, for: deviceId, in: &inFlightConnections)
        setupPeerConnectionHandlers(peerConn, deviceId: deviceId)
        peerConn.start()
        do {
            try await peerConn.waitUntilReady(timeout: timeout)
            _ = removeConnection(peerConn, for: deviceId, from: &inFlightConnections)
            guard isRunning, peerConn.isReady, peerConn.isViable else {
                peerConn.close()
                throw NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "连接未就绪"])
            }
            storeConnection(peerConn, for: deviceId, in: &activeConnections)
            if AuthorizedDeviceManager.shared.device(for: deviceId)?.isOnline == false {
                reconcileOnlinePresenceWithCurrentState()
            }
            let connectMs = (CFAbsoluteTimeGetCurrent() - connectStart) * 1000.0
            let snap = peerConn.currentLinkSnapshot
            DiagnosticLogger.shared.info(
                category: .connection,
                event: "conn.create_ok",
                fields: [
                    ("peer", DiagnosticLogger.shortId(deviceId)),
                    ("conn", peerConn.connectionId),
                    ("connectMs", String(format: "%.1f", connectMs)),
                    ("medium", snap.medium.rawValue),
                    ("iface", snap.primaryInterfaceName)
                ]
            )
            return (peerConn, false)
        } catch {
            evictInFlightConnection(peerConn, for: deviceId)
            DiagnosticLogger.shared.error(
                category: .connection,
                event: "conn.create_fail",
                fields: [
                    ("peer", DiagnosticLogger.shortId(deviceId)),
                    ("conn", peerConn.connectionId),
                    ("source", connSource),
                    ("err", error.localizedDescription)
                ]
            )
            throw error
        }
    }

    @MainActor
    private final class BoundDeviceBox {
        var deviceId: String?
        init(_ deviceId: String?) {
            self.deviceId = deviceId
        }
    }

    private func setupPeerConnectionHandlers(
        _ peerConn: PeerConnection,
        deviceId: String? = nil,
        connectionId: UUID? = nil
    ) {
        let boundBox = BoundDeviceBox(deviceId)

        peerConn.onMessageReceived = { [weak self, weak peerConn] message in
            guard let self, let peerConn else { return }
            Task { @MainActor in
                await self.handleReceivedMessage(message, from: peerConn, boundBox: boundBox)
                if let boundId = boundBox.deviceId {
                    self.registerActiveConnection(peerConn, for: boundId, connectionId: connectionId)
                }
            }
        }

        // 启用接收端水位背压，防止高速传输时帧队列无限积压占用内存
        peerConn.setReceiveBackpressureEnabled(true)

        // 构建后台独占串行帧消费通道：将 256KB 文件分块与落盘 I/O 彻底脱离 @MainActor，
        // 防止主线程卡顿引发队列雪崩，同时严格保证单连接 FIFO 顺序
        var frameContinuationBox: AsyncStream<(EasyFrame, CFAbsoluteTime)>.Continuation?
        let frameStream = AsyncStream<(EasyFrame, CFAbsoluteTime)> { continuation in
            frameContinuationBox = continuation
        }
        guard let frameContinuation = frameContinuationBox else { return }
        let pipeline = self.fileTransferPipeline
        let logger = self.logger
        let frameProcessingTask = Task.detached(priority: .userInitiated) { [weak self, weak peerConn] in
            var queueSampleStart = CFAbsoluteTimeGetCurrent()
            var queueDelaySumMs = 0.0
            var queueDelayMaxMs = 0.0
            var queueChunkCount = 0

            for await (frame, enqueuedAt) in frameStream {
                guard let peerConn else { break }
                defer { peerConn.markFrameConsumed() }

                switch frame.type {
                case .fileChunk:
                    let delayMs = max(0.0, (CFAbsoluteTimeGetCurrent() - enqueuedAt) * 1000.0)
                    queueDelaySumMs += delayMs
                    if delayMs > queueDelayMaxMs {
                        queueDelayMaxMs = delayMs
                    }
                    queueChunkCount += 1
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - queueSampleStart >= 2.0 {
                        let snap = peerConn.currentLinkSnapshot
                        DiagnosticLogger.shared.info(
                            category: .transfer,
                            event: "transfer.recv_queue_sample",
                            fields: [
                                ("conn", peerConn.connectionId),
                                ("chunks", "\(queueChunkCount)"),
                                ("queueMsAvg", String(format: "%.2f", queueDelaySumMs / Double(max(1, queueChunkCount)))),
                                ("queueMsMax", String(format: "%.2f", queueDelayMaxMs)),
                                ("recvBufMax", "\(peerConn.maxReceiveBufferBytes)"),
                                ("medium", snap.medium.rawValue),
                                ("iface", snap.primaryInterfaceName)
                            ]
                        )
                        queueSampleStart = now
                        queueDelaySumMs = 0.0
                        queueDelayMaxMs = 0.0
                        queueChunkCount = 0
                    }
                    do {
                        try await pipeline.handleIncomingFrame(frame)
                    } catch {
                        logger.error("处理文件分块帧失败: \(error.localizedDescription)")
                    }

                case .fileTransferComplete, .fileCancel:
                    do {
                        try await pipeline.handleIncomingFrame(frame)
                    } catch {
                        logger.error("处理文件控制帧失败: \(error.localizedDescription)")
                    }

                default:
                    guard let self else { break }
                    let shouldForwardToPipeline = await self.handleMainActorFrame(
                        frame,
                        from: peerConn,
                        boundBox: boundBox,
                        connectionId: connectionId
                    )
                    if shouldForwardToPipeline {
                        do {
                            try await pipeline.handleIncomingFrame(frame)
                        } catch {
                            logger.error("处理文件预检帧失败: \(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        peerConn.onFrameReceived = { frame in
            frameContinuation.yield((frame, CFAbsoluteTimeGetCurrent()))
        }

        peerConn.onDisconnected = { [weak self, weak peerConn] in
            let disconnectedConnId = peerConn?.connectionId ?? "none"
            frameContinuation.finish()
            frameProcessingTask.cancel()
            Task { @MainActor [weak self, weak peerConn] in
                guard let self else { return }
                if let id = boundBox.deviceId {
                    let wasActiveMatch: Bool
                    if let peerConn {
                        _ = self.removeConnection(peerConn, for: id, from: &self.inFlightConnections)
                        wasActiveMatch = self.removeConnection(peerConn, for: id, from: &self.activeConnections)
                    } else {
                        let hadActive = self.findConnection(for: id, in: self.activeConnections) != nil
                        self.activeConnections.removeValue(forKey: id)
                        self.inFlightConnections.removeValue(forKey: id)
                        if id.count > 8 {
                            let shortId = String(id.prefix(8))
                            self.activeConnections.removeValue(forKey: shortId)
                            self.inFlightConnections.removeValue(forKey: shortId)
                        }
                        wasActiveMatch = hadActive
                    }
                    if wasActiveMatch {
                        await self.fileTransferPipeline.cancelIncomingTransfers(from: id)
                        DiagnosticLogger.shared.info(
                            category: .connection,
                            event: "conn.removed_active",
                            fields: [
                                ("peer", DiagnosticLogger.shortId(id)),
                                ("conn", disconnectedConnId)
                            ]
                        )
                        self.logger.info("设备「\(id)」连接断开，已移除连接池并清理未完成碎片")
                        self.reconcileOnlinePresenceWithCurrentState()
                    }
                }
                if let cid = connectionId {
                    self.pendingConnections.removeValue(forKey: cid)
                }
            }
        }
    }

    internal func registerActiveConnection(
        _ peerConn: PeerConnection,
        for deviceId: String,
        connectionId: UUID? = nil
    ) {
        let previousConn = findConnection(for: deviceId, in: activeConnections)
        storeConnection(peerConn, for: deviceId, in: &activeConnections)
        if let cid = connectionId {
            pendingConnections.removeValue(forKey: cid)
        }
        if peerConn.isReady && peerConn.isViable,
           (previousConn !== peerConn || AuthorizedDeviceManager.shared.device(for: deviceId)?.isOnline == false) {
            reconcileOnlinePresenceWithCurrentState()
        }
    }

    /// 处理必须在 `@MainActor` 执行的控制/协同帧（CRDT、文件预检授权与连接绑定）
    /// - Returns: 若为通过授权校验的 `.fileTransferPreflight` 帧，返回 `true` 以便在后台串行循环继续交给 `FileTransferPipeline`
    private func handleMainActorFrame(
        _ frame: EasyFrame,
        from peerConn: PeerConnection,
        boundBox: BoundDeviceBox,
        connectionId: UUID?
    ) async -> Bool {
        switch frame.type {
        case .crdtSyncDelta:
            guard let delta = try? JSONDecoder().decode(OperationDelta.self, from: frame.payload) else {
                logger.warning("解码 CRDT 增量帧失败")
                return false
            }
            guard delta.peerDeviceId != currentDeviceId else { return false }
            guard AuthorizedDeviceManager.shared.isAuthorized(deviceId: delta.peerDeviceId) else {
                logger.warning("已拦截未授权设备「\(delta.peerDeviceId)」的实时画板协同请求")
                return false
            }
            boundBox.deviceId = delta.peerDeviceId
            registerActiveConnection(peerConn, for: delta.peerDeviceId, connectionId: connectionId)
            let didChangeText = crdtEngine.applyRemote(delta: delta)
            scheduleLiveBoardPersistence()
            if didChangeText {
                NotificationCenter.default.post(name: .liveBoardTextUpdated, object: crdtEngine.currentText)
            }
            return false

        case .crdtSyncState:
            guard let syncPayload = try? JSONDecoder().decode(LiveBoardStateSyncPayload.self, from: frame.payload) else {
                logger.warning("解码 CRDT 全量状态帧失败")
                return false
            }
            guard syncPayload.senderDeviceId != currentDeviceId else { return false }
            guard AuthorizedDeviceManager.shared.isAuthorized(deviceId: syncPayload.senderDeviceId) else {
                logger.warning("已拦截未授权设备「\(syncPayload.senderDeviceId)」的实时画板状态同步")
                return false
            }
            boundBox.deviceId = syncPayload.senderDeviceId
            registerActiveConnection(peerConn, for: syncPayload.senderDeviceId, connectionId: connectionId)
            let mergeResult = crdtEngine.merge(remoteState: syncPayload.state)
            if mergeResult.didChangeText {
                scheduleLiveBoardPersistence(immediate: true)
                NotificationCenter.default.post(name: .liveBoardTextUpdated, object: mergeResult.convergedState.text)
            }

            if syncPayload.requestReply {
                let senderAlreadyMatched = syncPayload.state.text == mergeResult.convergedState.text
                    && syncPayload.state.logicalClock >= mergeResult.convergedState.logicalClock
                if !senderAlreadyMatched {
                    let replyPayload = LiveBoardStateSyncPayload(
                        senderDeviceId: currentDeviceId,
                        state: mergeResult.convergedState,
                        requestReply: false
                    )
                    if let encoded = try? JSONEncoder().encode(replyPayload) {
                        let replyFrame = EasyFrame(type: .crdtSyncState, payload: encoded)
                        try? await peerConn.send(frame: replyFrame)
                    }
                }
            }
            return false

        case .fileTransferPreflight:
            if let payload = try? JSONDecoder().decode(FileTransferDTO.FileStartPayload.self, from: frame.payload) {
                guard AuthorizedDeviceManager.shared.isAuthorized(deviceId: payload.senderDeviceId) else {
                    logger.warning("已拦截未授权设备「\(payload.senderDeviceId)」的文件发送请求")
                    DiagnosticLogger.shared.warning(
                        category: .transfer,
                        event: "transfer.recv_blocked_unauth",
                        fields: [("peer", DiagnosticLogger.shortId(payload.senderDeviceId))]
                    )
                    return false
                }
                let snap = peerConn.currentLinkSnapshot
                var recvInitFields: [(String, String)] = [
                    ("sid", DiagnosticLogger.shortId(payload.sessionId.uuidString)),
                    ("peer", DiagnosticLogger.shortId(payload.senderDeviceId)),
                    ("file", payload.fileName),
                    ("sizeBytes", "\(payload.fileSize)"),
                    ("chunks", "\(payload.totalChunks)"),
                    ("conn", peerConn.connectionId)
                ]
                recvInitFields.append(contentsOf: snap.toLogFields())
                DiagnosticLogger.shared.info(
                    category: .transfer,
                    event: "transfer.recv_init",
                    fields: recvInitFields
                )
                boundBox.deviceId = payload.senderDeviceId
                registerActiveConnection(peerConn, for: payload.senderDeviceId, connectionId: connectionId)
                return true
            }
            return false

        default:
            return true
        }
    }

    private func handleReceivedMessage(
        _ message: EasyMessage,
        from peerConn: PeerConnection,
        boundBox: BoundDeviceBox
    ) async {
        switch message {
        case .pairingRequest(let id, let senderDeviceId, let senderName, let senderType):
            boundBox.deviceId = senderDeviceId
            activeConnections[senderDeviceId] = peerConn
            if senderDeviceId.count > 8 {
                activeConnections[String(senderDeviceId.prefix(8))] = peerConn
            }

            // 检查接收方频控防护
            if await PairingRateLimiter.shared.isLocked(deviceId: senderDeviceId) {
                let remaining = await PairingRateLimiter.shared.getRemainingLockoutSeconds(for: senderDeviceId)
                let rejectResult = EasyMessage.pairingResult(
                    id: id,
                    success: false,
                    message: "验证码错误次数超限，请 \(remaining) 秒后再试",
                    deviceId: currentDeviceId,
                    deviceName: currentDeviceName,
                    deviceType: currentDeviceType
                )
                try? await peerConn.send(message: rejectResult)
                return
            }

            // 生成真随机 6 位授权码
            let randomCode = String(format: "%06d", Int.random(in: 100000...999999))
            incomingPairingSession = IncomingPairingSession(
                requestId: id,
                senderDeviceId: senderDeviceId,
                senderName: senderName,
                senderType: senderType,
                authCode: randomCode
            )
            // 严禁记录 6 位配对验证码明文
            DiagnosticLogger.shared.info(
                category: .pairing,
                event: "pairing.incoming_request",
                fields: [
                    ("peer", DiagnosticLogger.shortId(senderDeviceId)),
                    ("type", senderType.rawValue),
                    ("conn", peerConn.connectionId)
                ]
            )
            logger.info("收到来自「\(senderName)」的配对请求，已生成 6 位授权码")

        case .pairingVerify(let id, let senderDeviceId, _, let code):
            guard let session = incomingPairingSession,
                  (session.senderDeviceId == senderDeviceId ||
                   (!senderDeviceId.isEmpty && (session.senderDeviceId.hasPrefix(senderDeviceId) || senderDeviceId.hasPrefix(session.senderDeviceId)))) else {
                let failMsg = EasyMessage.pairingResult(
                    id: id,
                    success: false,
                    message: "配对会话已失效或不存在",
                    deviceId: currentDeviceId,
                    deviceName: currentDeviceName,
                    deviceType: currentDeviceType
                )
                try? await peerConn.send(message: failMsg)
                return
            }

            do {
                let isCodeValid = try await PairingRateLimiter.shared.verifyPairingCode(
                    senderDeviceId: senderDeviceId,
                    providedCode: code,
                    expectedCode: session.authCode
                )
                guard isCodeValid else {
                    let failedCount = await PairingRateLimiter.shared.getFailedAttempts(for: senderDeviceId)
                    let remaining = max(0, 3 - failedCount)
                    let failMsg = EasyMessage.pairingResult(
                        id: id,
                        success: false,
                        message: "授权码错误，剩余尝试次数: \(remaining)",
                        deviceId: currentDeviceId,
                        deviceName: currentDeviceName,
                        deviceType: currentDeviceType
                    )
                    try? await peerConn.send(message: failMsg)
                    DiagnosticLogger.shared.warning(
                        category: .pairing,
                        event: "pairing.verify_mismatch",
                        fields: [
                            ("peer", DiagnosticLogger.shortId(senderDeviceId)),
                            ("remaining", "\(remaining)")
                        ]
                    )
                    logger.warning("对端「\(session.senderName)」输入授权码错误")
                    return
                }

                // 验证通过！互信建立成功
                let senderIP = nearbyDevices.first(where: {
                    $0.id == senderDeviceId || (!senderDeviceId.isEmpty && ($0.id.hasPrefix(senderDeviceId) || senderDeviceId.hasPrefix($0.id)))
                })?.ipAddress

                AuthorizedDeviceManager.shared.authorize(
                    id: session.senderDeviceId,
                    name: session.senderName,
                    deviceType: session.senderType,
                    lastKnownIP: senderIP
                )

                // 关键修复：将已验证的活跃连接双向注册入连接池 (完整 UUID + 短 ID)
                activeConnections[session.senderDeviceId] = peerConn
                if session.senderDeviceId.count > 8 {
                    activeConnections[String(session.senderDeviceId.prefix(8))] = peerConn
                }
                boundBox.deviceId = session.senderDeviceId

                let successMsg = EasyMessage.pairingResult(
                    id: id,
                    success: true,
                    message: "配对成功，互信已建立",
                    deviceId: currentDeviceId,
                    deviceName: currentDeviceName,
                    deviceType: currentDeviceType
                )
                try? await peerConn.send(message: successMsg)
                incomingPairingSession = nil
                HapticFeedbackService.shared.triggerSuccessFeedback()
                logger.info("对端「\(session.senderName)」授权码验证成功，已写入互信设备并加入连接池")
                syncLiveBoardState(to: [session.senderDeviceId])
            } catch {
                let errorMsg = error.localizedDescription
                let failMsg = EasyMessage.pairingResult(
                    id: id,
                    success: false,
                    message: errorMsg,
                    deviceId: currentDeviceId,
                    deviceName: currentDeviceName,
                    deviceType: currentDeviceType
                )
                try? await peerConn.send(message: failMsg)
                logger.warning("对端「\(session.senderName)」授权码核验未通过: \(errorMsg)")
            }

        case .pairingResult(_, let success, let message, let deviceId, let deviceName, let deviceType):
            if success {
                let lastIp = nearbyDevices.first(where: {
                    $0.id == deviceId || (!deviceId.isEmpty && ($0.id.hasPrefix(deviceId) || deviceId.hasPrefix($0.id)))
                })?.ipAddress

                AuthorizedDeviceManager.shared.authorize(
                    id: deviceId,
                    name: deviceName,
                    deviceType: deviceType,
                    lastKnownIP: lastIp
                )

                // 关键修复：发起端也将 peerConn 双向注册进连接池 (完整 UUID + 短 ID)
                activeConnections[deviceId] = peerConn
                if deviceId.count > 8 {
                    activeConnections[String(deviceId.prefix(8))] = peerConn
                }
                boundBox.deviceId = deviceId

                pairingTarget = nil
                HapticFeedbackService.shared.triggerSuccessFeedback()
                logger.info("配对成功，已将「\(deviceName)」存为已授权设备并绑定连接池")
                syncLiveBoardState(to: [deviceId])
            } else {
                pairingTarget?.isVerifying = false
                pairingTarget?.errorMessage = message
                logger.warning("配对失败: \(message)")
            }

        case .text(let id, let text, let senderName, let senderDeviceId, let timestamp):
            // 剪贴板与入库防投毒拦截：未授权设备的消息一律阻断（且不绑定连接池）
            guard AuthorizedDeviceManager.shared.isAuthorized(deviceId: senderDeviceId) else {
                logger.warning("已拦截未授权设备「\(senderName)」(\(senderDeviceId)) 的文本消息")
                DiagnosticLogger.shared.warning(
                    category: .connection,
                    event: "msg.recv_blocked_unauth",
                    fields: [("peer", DiagnosticLogger.shortId(senderDeviceId))]
                )
                return
            }

            boundBox.deviceId = senderDeviceId
            activeConnections[senderDeviceId] = peerConn
            if senderDeviceId.count > 8 {
                activeConnections[String(senderDeviceId.prefix(8))] = peerConn
            }

            let incomingMsg = ChatMessage(
                id: id,
                peerDeviceId: senderDeviceId,
                direction: .incoming,
                payloadType: .text,
                textContent: text,
                transferStatus: .success,
                transferProgress: 1.0,
                senderDeviceId: senderDeviceId,
                senderName: senderName,
                timestamp: timestamp
            )
            try? await ChatStorageService.shared.appendMessage(incomingMsg)
            // 联动设置中心的「接收普通消息自动写入系统剪贴板」开关
            let clipboardWritten = StorageHygieneManager.shared.handleIncomingMessage(incomingMsg)
            NotificationCenter.default.post(name: .chatMessagesUpdated, object: senderDeviceId)
            NotificationCenter.default.post(
                name: .incomingChatMessageReceived,
                object: senderDeviceId,
                userInfo: [
                    EasySendNotificationKey.deviceId: senderDeviceId,
                    EasySendNotificationKey.messageId: id.uuidString,
                    EasySendNotificationKey.payloadType: ChatMessage.PayloadType.text.rawValue
                ]
            )
            HapticFeedbackService.shared.triggerSuccessFeedback()
            let snap = peerConn.currentLinkSnapshot
            // 隐私脱敏：绝不记录聊天正文内容，仅记录字符数
            DiagnosticLogger.shared.info(
                category: .connection,
                event: "msg.recv_ok",
                fields: [
                    ("peer", DiagnosticLogger.shortId(senderDeviceId)),
                    ("chars", "\(text.count)"),
                    ("conn", peerConn.connectionId),
                    ("medium", snap.medium.rawValue),
                    ("iface", snap.primaryInterfaceName),
                    ("clipboard", "\(clipboardWritten)")
                ]
            )
            logger.info("收到来自「\(senderName)」的消息 (chars=\(text.count))")

        default:
            break
        }
    }

    private static func areDeviceListsVisuallyEqual(_ lhs: [PeerDevice], _ rhs: [PeerDevice]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id ||
               a.name != b.name ||
               a.deviceType != b.deviceType ||
               a.isOnline != b.isOnline ||
               a.ipAddress != b.ipAddress ||
               a.port != b.port {
                return false
            }
        }
        return true
    }
}
