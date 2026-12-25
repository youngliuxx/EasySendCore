import Foundation
import Network
import os

/// 单个对端设备的 TCP 网络连接封装
public final class PeerConnection: @unchecked Sendable {
    private let logger = Logger(subsystem: "EasySend", category: "PeerConnection")
    public let connection: NWConnection
    public let connectionId: String
    public let direction: String
    public let createdAt: Date
    private let queue = DispatchQueue(label: "com.easysend.peerconnection.queue")
    private var receiveBuffer = Data()

    /// 单次 socket 接收缓冲上限：256 KB（与默认分块大小对齐，减少拼包回调与拷贝次数）
    public static let receiveBufferLength: Int = 262_144
    /// 接收端背压高水位（未消费帧数，约 4 MB）
    public static let receiveHighWatermark: Int = 16
    /// 接收端背压低水位（未消费帧数，约 2 MB）
    public static let receiveLowWatermark: Int = 8

    private let lock = NSLock()
    private var isDisconnected = false
    private var _isViable = true
    private var hasBeenReady = false
    private var _currentLinkSnapshot: ConnectionLinkSnapshot = .empty
    private var _didSeeBetterPath = false
    private var _maxReceiveBufferBytes = 0
    private var _enableReceiveBackpressure = false
    private var _pendingInboundFrames = 0
    private var _isReceivePaused = false
    private var inFlightSendCount = 0
    private var inFlightSendError: Error?
    private var sendSlotWaiters: [(limit: Int, continuation: CheckedContinuation<Void, Error>)] = []
    private var flushWaiters: [CheckedContinuation<Void, Error>] = []
    private var readyContinuations: [UUID: @Sendable (Result<Void, Error>) -> Void] = [:]

    public var onMessageReceived: ((EasyMessage) -> Void)?
    public var onFrameReceived: (@Sendable (EasyFrame) -> Void)?
    public var onDisconnected: (() -> Void)?
    public var onViabilityChanged: (@Sendable (Bool) -> Void)?

    /// 当前连接的最新底层链路快照（Wi-Fi / AWDL / 蓝牙受限 / VPN 等）
    public var currentLinkSnapshot: ConnectionLinkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _currentLinkSnapshot
    }

    /// 系统是否曾经通知过存在更优路径（如可切换 AWDL）
    public var didSeeBetterPath: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _didSeeBetterPath
    }

    /// 接收缓冲区峰值字节数
    public var maxReceiveBufferBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxReceiveBufferBytes
    }

    /// 当前网络路径是否可用
    public var isViable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isViable
    }

    /// 连接是否处于活跃或正在连接的状态
    public var isValid: Bool {
        guard isViable else { return false }
        switch connection.state {
        case .setup, .preparing, .ready:
            return true
        default:
            return false
        }
    }

    /// 连接是否已完全就绪
    public var isReady: Bool {
        if case .ready = connection.state {
            return true
        }
        return false
    }

    public init(connection: NWConnection, direction: String = "outbound") {
        self.connection = connection
        self.connectionId = String(UUID().uuidString.prefix(8))
        self.direction = direction
        self.createdAt = Date()
        self._currentLinkSnapshot = ConnectionLinkSnapshot(path: connection.currentPath)
    }

    /// 开始一次内核 TCP 数据传输报告采集
    public func startDataTransferReport() -> NWConnection.PendingDataTransferReport {
        connection.startDataTransferReport()
    }

    /// 收集内核 TCP 传输质量指标（RTT / 重传 / 乱序 / 无线制式）
    public func collectTransferMetrics(
        from pending: NWConnection.PendingDataTransferReport
    ) async -> TransferTCPMetrics? {
        await withCheckedContinuation { continuation in
            pending.collect(queue: queue) { report in
                continuation.resume(returning: TransferTCPMetrics(report: report))
            }
        }
    }

    /// 启动连接并开始接收数据流
    public func start() {
        let diag = DiagnosticLogger.shared
        diag.info(
            category: .connection,
            event: "conn.start",
            fields: [
                ("conn", connectionId),
                ("dir", direction),
                ("target", NetworkDiagnostics.describeEndpoint(connection.endpoint))
            ]
        )

        connection.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let snapshot = ConnectionLinkSnapshot(path: path)
            self.lock.lock()
            let changed = self._currentLinkSnapshot != snapshot
            self._currentLinkSnapshot = snapshot
            self.lock.unlock()
            if changed {
                var fields: [(String, String)] = [
                    ("conn", self.connectionId),
                    ("dir", self.direction)
                ]
                fields.append(contentsOf: snapshot.toLogFields())
                DiagnosticLogger.shared.info(
                    category: .connection,
                    event: "conn.path_changed",
                    fields: fields
                )
            }
        }

        connection.betterPathUpdateHandler = { [weak self] available in
            guard let self else { return }
            self.lock.lock()
            if available {
                self._didSeeBetterPath = true
            }
            let snapshot = self._currentLinkSnapshot
            self.lock.unlock()

            DiagnosticLogger.shared.info(
                category: .connection,
                event: "conn.better_path",
                fields: [
                    ("conn", self.connectionId),
                    ("dir", self.direction),
                    ("available", "\(available)"),
                    ("medium", snapshot.medium.rawValue),
                    ("iface", "\(snapshot.primaryInterfaceName)(\(snapshot.primaryInterfaceType))")
                ]
            )
        }

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .preparing:
                DiagnosticLogger.shared.debug(
                    category: .connection,
                    event: "conn.preparing",
                    fields: [("conn", self.connectionId), ("dir", self.direction)]
                )
            case .waiting(let error):
                DiagnosticLogger.shared.warning(
                    category: .connection,
                    event: "conn.waiting",
                    fields: [
                        ("conn", self.connectionId),
                        ("dir", self.direction),
                        ("err", error.localizedDescription)
                    ]
                )
            case .ready:
                let snapshot = ConnectionLinkSnapshot(path: self.connection.currentPath)
                self.lock.lock()
                self.hasBeenReady = true
                self._currentLinkSnapshot = snapshot
                self.lock.unlock()

                var readyFields: [(String, String)] = [
                    ("conn", self.connectionId),
                    ("dir", self.direction),
                    ("ageMs", String(format: "%.1f", Date().timeIntervalSince(self.createdAt) * 1000.0))
                ]
                readyFields.append(contentsOf: snapshot.toLogFields())
                DiagnosticLogger.shared.info(
                    category: .connection,
                    event: "conn.ready",
                    fields: readyFields
                )
                self.logger.info("TCP 连接成功建立，开始监听数据流")

                // 采集建连报告（DNS/mDNS 解析耗时、候选端点、代理状态、TCP 握手 RTT）
                self.connection.requestEstablishmentReport(queue: self.queue) { [weak self] report in
                    guard let self, let report else { return }
                    let summary = EstablishmentSummary(report: report)
                    var fields: [(String, String)] = [
                        ("conn", self.connectionId),
                        ("dir", self.direction)
                    ]
                    fields.append(contentsOf: summary.toLogFields())
                    DiagnosticLogger.shared.info(
                        category: .connection,
                        event: "conn.establish",
                        fields: fields
                    )
                }

                self.resumeReadyContinuations(success: true)
                self.startReceiving()
            case .failed(let error):
                let snapshot = self.currentLinkSnapshot
                DiagnosticLogger.shared.error(
                    category: .connection,
                    event: "conn.failed",
                    fields: [
                        ("conn", self.connectionId),
                        ("dir", self.direction),
                        ("medium", snapshot.medium.rawValue),
                        ("iface", snapshot.primaryInterfaceName),
                        ("ageSec", String(format: "%.1f", Date().timeIntervalSince(self.createdAt))),
                        ("err", error.localizedDescription)
                    ]
                )
                self.logger.error("TCP 连接异常断开: \(error.localizedDescription)")
                self.resumeReadyContinuations(success: false, error: error)
                self.handleDisconnection()
            case .cancelled:
                DiagnosticLogger.shared.info(
                    category: .connection,
                    event: "conn.cancelled",
                    fields: [
                        ("conn", self.connectionId),
                        ("dir", self.direction),
                        ("ageSec", String(format: "%.1f", Date().timeIntervalSince(self.createdAt))),
                        ("maxRecvBuf", "\(self.maxReceiveBufferBytes)")
                    ]
                )
                self.logger.info("TCP 连接正常关闭")
                self.resumeReadyContinuations(
                    success: false,
                    error: NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已关闭"])
                )
                self.handleDisconnection()
            default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            guard let self else { return }
            self.lock.lock()
            self._isViable = viable
            let shouldDisconnect = !viable && self.hasBeenReady
            let snapshot = self._currentLinkSnapshot
            self.lock.unlock()

            DiagnosticLogger.shared.info(
                category: .connection,
                event: "conn.viability",
                fields: [
                    ("conn", self.connectionId),
                    ("dir", self.direction),
                    ("viable", "\(viable)"),
                    ("willDisconnect", "\(shouldDisconnect)"),
                    ("medium", snapshot.medium.rawValue),
                    ("iface", snapshot.primaryInterfaceName)
                ]
            )

            self.onViabilityChanged?(viable)
            if shouldDisconnect {
                self.logger.warning("TCP 连接路径变为不可用，清理失效链路以触发重建")
                self.handleDisconnection()
            }
        }
        connection.start(queue: queue)
    }

    /// 异步等待连接进入 .ready 状态（带超时保护，避免网络不可达时无限挂起）
    public func waitUntilReady(timeout: TimeInterval = 5.0) async throws {
        if isReady { return }

        switch connection.state {
        case .failed(let error):
            throw error
        case .cancelled:
            throw NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已被取消"])
        default:
            break
        }

        let continuationId = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let alreadyCompleted = self.registerContinuation(id: continuationId, continuation: continuation)
            if !alreadyCompleted {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    self?.triggerTimeout(for: continuationId)
                }
            }
        }
    }

    private func registerContinuation(
        id: UUID,
        continuation: CheckedContinuation<Void, Error>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if isReady {
            continuation.resume()
            return true
        }

        switch connection.state {
        case .failed(let error):
            continuation.resume(throwing: error)
            return true
        case .cancelled:
            continuation.resume(throwing: NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已被取消"]))
            return true
        default:
            readyContinuations[id] = { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let err):
                    continuation.resume(throwing: err)
                }
            }
            return false
        }
    }

    private func triggerTimeout(for id: UUID) {
        lock.lock()
        let handler = readyContinuations.removeValue(forKey: id)
        lock.unlock()

        handler?(.failure(NSError(domain: "EasySend", code: 408, userInfo: [NSLocalizedDescriptionKey: "网络连接超时，请确认目标设备处于前台且开启了蓝牙与 Wi-Fi"])))
    }

    private func resumeReadyContinuations(success: Bool, error: Error? = nil) {
        lock.lock()
        let handlers = Array(readyContinuations.values)
        readyContinuations.removeAll()
        lock.unlock()

        for handler in handlers {
            if success {
                handler(.success(()))
            } else {
                handler(.failure(error ?? NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "连接未就绪"])))
            }
        }
    }

    /// 发送强类型消息
    public func send(message: EasyMessage) async throws {
        let frame = try message.toFrame()
        try await send(frame: frame)
    }

    /// 发送底层二进制协议帧数据
    public func send(frame: EasyFrame) async throws {
        let encodedData = frame.encode()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: encodedData, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.logger.error("数据发送失败: \(error.localizedDescription)")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// 开启或关闭接收端水位背压（默认关闭，保持独立调用方兼容）
    public func setReceiveBackpressureEnabled(_ enabled: Bool) {
        lock.lock()
        _enableReceiveBackpressure = enabled
        let shouldResume = !enabled && _isReceivePaused && !isDisconnected
        if shouldResume {
            _isReceivePaused = false
        }
        lock.unlock()

        if shouldResume {
            queue.async { [weak self] in
                self?.startReceiving()
            }
        }
    }

    /// 通知连接层已消费一个入站帧，低于低水位时恢复底层 TCP 接收
    public func markFrameConsumed() {
        lock.lock()
        if _pendingInboundFrames > 0 {
            _pendingInboundFrames -= 1
        }
        let shouldResume = _isReceivePaused && !isDisconnected && _pendingInboundFrames <= Self.receiveLowWatermark
        if shouldResume {
            _isReceivePaused = false
        }
        lock.unlock()

        if shouldResume {
            queue.async { [weak self] in
                self?.startReceiving()
            }
        }
    }

    /// 发送底层二进制协议帧数据（严格 FIFO 滑动窗口流水线，不阻塞等待前序帧逐块完成）
    public func sendPipelined(frame: EasyFrame, maxInFlight: Int = 4) async throws {
        let limit = max(1, maxInFlight)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let existingError = inFlightSendError {
                lock.unlock()
                continuation.resume(throwing: existingError)
                return
            }
            if isDisconnected {
                lock.unlock()
                continuation.resume(throwing: NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已关闭"]))
                return
            }
            if inFlightSendCount < limit {
                inFlightSendCount += 1
                lock.unlock()
                continuation.resume()
            } else {
                sendSlotWaiters.append((limit: limit, continuation: continuation))
                lock.unlock()
            }
        }

        let encodedData = frame.encode()
        connection.send(content: encodedData, completion: .contentProcessed { [weak self] error in
            self?.completePipelinedSend(error: error)
        })
    }

    /// 等待所有流水线在途发送帧完成 `contentProcessed` 确认
    public func flushPipelinedSends() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let existingError = inFlightSendError {
                lock.unlock()
                continuation.resume(throwing: existingError)
                return
            }
            if isDisconnected {
                lock.unlock()
                continuation.resume(throwing: NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已关闭"]))
                return
            }
            if inFlightSendCount == 0 {
                lock.unlock()
                continuation.resume()
            } else {
                flushWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func completePipelinedSend(error: Error?) {
        var slotContinuationsToResume: [CheckedContinuation<Void, Error>] = []
        var flushContinuationsToResume: [CheckedContinuation<Void, Error>] = []
        var terminalError: Error?

        lock.lock()
        if inFlightSendCount > 0 {
            inFlightSendCount -= 1
        }
        if let error {
            self.logger.error("流水线数据发送失败: \(error.localizedDescription)")
            if inFlightSendError == nil {
                inFlightSendError = error
            }
            terminalError = inFlightSendError
            slotContinuationsToResume = sendSlotWaiters.map { $0.continuation }
            sendSlotWaiters.removeAll()
            flushContinuationsToResume = flushWaiters
            flushWaiters.removeAll()
        } else if let existingError = inFlightSendError {
            terminalError = existingError
            slotContinuationsToResume = sendSlotWaiters.map { $0.continuation }
            sendSlotWaiters.removeAll()
            flushContinuationsToResume = flushWaiters
            flushWaiters.removeAll()
        } else {
            while let first = sendSlotWaiters.first, inFlightSendCount < first.limit {
                sendSlotWaiters.removeFirst()
                inFlightSendCount += 1
                slotContinuationsToResume.append(first.continuation)
            }
            if inFlightSendCount == 0 && !flushWaiters.isEmpty {
                flushContinuationsToResume = flushWaiters
                flushWaiters.removeAll()
            }
        }
        lock.unlock()

        if let terminalError {
            for cont in slotContinuationsToResume {
                cont.resume(throwing: terminalError)
            }
            for cont in flushContinuationsToResume {
                cont.resume(throwing: terminalError)
            }
        } else {
            for cont in slotContinuationsToResume {
                cont.resume()
            }
            for cont in flushContinuationsToResume {
                cont.resume()
            }
        }
    }

    /// 持续流式接收数据与安全拆包循环 (防粘包与半包，256KB 读取 + 可选背压)
    private func startReceiving() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveBufferLength) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let content, !content.isEmpty {
                self.receiveBuffer.append(content)
                let bufCount = self.receiveBuffer.count
                self.lock.lock()
                if bufCount > self._maxReceiveBufferBytes {
                    self._maxReceiveBufferBytes = bufCount
                }
                self.lock.unlock()

                // 持续拆解缓冲区中可能积攒的多个完整帧（粘包处理）
                do {
                    while let frame = try EasyFrame.decode(from: &self.receiveBuffer) {
                        if let message = EasyMessage.from(frame: frame) {
                            self.onMessageReceived?(message)
                        } else {
                            self.lock.lock()
                            if self._enableReceiveBackpressure {
                                self._pendingInboundFrames += 1
                            }
                            self.lock.unlock()
                            self.onFrameReceived?(frame)
                        }
                    }
                } catch {
                    DiagnosticLogger.shared.warning(
                        category: .connection,
                        event: "conn.decode_error",
                        fields: [
                            ("conn", self.connectionId),
                            ("dir", self.direction),
                            ("bufBytes", "\(self.receiveBuffer.count)"),
                            ("err", error.localizedDescription)
                        ]
                    )
                }
            }

            if isComplete {
                self.handleDisconnection()
            } else if let error {
                self.logger.error("接收数据出错: \(error.localizedDescription)")
                self.handleDisconnection()
            } else {
                var shouldPause = false
                self.lock.lock()
                if !self.isDisconnected && self._enableReceiveBackpressure && self._pendingInboundFrames >= Self.receiveHighWatermark {
                    self._isReceivePaused = true
                    shouldPause = true
                }
                self.lock.unlock()

                if !shouldPause {
                    // 递归继续监听下一次网络读就绪
                    self.startReceiving()
                }
            }
        }
    }

    private func handleDisconnection() {
        lock.lock()
        guard !isDisconnected else {
            lock.unlock()
            return
        }
        isDisconnected = true
        _isReceivePaused = false
        let disconnectError = inFlightSendError ?? NSError(domain: "EasySend", code: -1, userInfo: [NSLocalizedDescriptionKey: "网络连接已关闭"])
        inFlightSendError = disconnectError
        let slotWaiters = sendSlotWaiters.map { $0.continuation }
        sendSlotWaiters.removeAll()
        let pendingFlushWaiters = flushWaiters
        flushWaiters.removeAll()
        lock.unlock()

        for waiter in slotWaiters {
            waiter.resume(throwing: disconnectError)
        }
        for waiter in pendingFlushWaiters {
            waiter.resume(throwing: disconnectError)
        }

        connection.cancel()
        onDisconnected?()
    }

    public func close() {
        handleDisconnection()
    }

    deinit {
        close()
    }
}
