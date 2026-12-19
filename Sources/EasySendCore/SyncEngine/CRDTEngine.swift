import Foundation

/// 局域网去中心化实时协同引擎 (基于因果逻辑时钟与 LWW 文本收敛算法)
/// 严格满足 docs/03-arch.md 第 3.1、3.5 节架构宪法与高性能防卡死要求
public final class CRDTEngine: @unchecked Sendable {
    public let clientId: String
    public let docId: String

    private var state: DocumentState
    private let lock = NSLock()

    /// 记录本地未与对端因果确认的增量操作历史，用于并发 OT 偏移调整
    private var pendingLocalOperations: [PendingLocalOp] = []

    private struct PendingLocalOp: Sendable {
        let clock: Int64
        let op: TextOperation
        let baseLength: Int
    }

    public struct MergeResult: Sendable, Equatable {
        public let didChangeText: Bool
        public let convergedState: DocumentState

        public init(didChangeText: Bool, convergedState: DocumentState) {
            self.didChangeText = didChangeText
            self.convergedState = convergedState
        }
    }

    public init(
        clientId: String,
        docId: String = "global_liveboard",
        initialState: DocumentState? = nil
    ) {
        self.clientId = clientId
        self.docId = docId
        if let initialState {
            self.state = DocumentState(
                docId: docId,
                text: initialState.text,
                logicalClock: initialState.logicalClock,
                lastPeerId: initialState.lastPeerId,
                updatedAt: initialState.updatedAt
            )
        } else {
            self.state = DocumentState(
                docId: docId,
                text: "",
                logicalClock: 0,
                lastPeerId: clientId,
                updatedAt: Date()
            )
        }
    }

    /// 当前渲染的可视化完整文本 (线程安全)
    public var currentText: String {
        lock.lock()
        defer { lock.unlock() }
        return state.text
    }

    /// 当前文档状态快照 (线程安全)
    public var currentState: DocumentState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// 当前因果逻辑时钟 (线程安全)
    public var logicalClock: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return state.logicalClock
    }

    // MARK: - 本地编辑操作 (Local Editing)

    /// 本地插入一段文本，返回需向局域网广播的增量 OperationDelta
    @discardableResult
    public func localInsert(text: String, at visibleIndex: Int) -> OperationDelta {
        lock.lock()
        defer { lock.unlock() }

        let oldText = state.text
        let safeIndex = max(0, min(visibleIndex, oldText.count))
        let strIndex = oldText.index(oldText.startIndex, offsetBy: safeIndex)
        var newText = oldText
        newText.insert(contentsOf: text, at: strIndex)

        let baseClock = state.logicalClock
        state.logicalClock += 1
        state.updatedAt = Date()
        state.lastPeerId = clientId
        state.text = newText

        let op = TextOperation.insert(location: safeIndex, text: text)
        pendingLocalOperations.append(PendingLocalOp(clock: state.logicalClock, op: op, baseLength: oldText.count))

        return OperationDelta(
            docId: docId,
            logicalClock: state.logicalClock,
            peerDeviceId: clientId,
            fullText: newText,
            timestamp: state.updatedAt,
            operations: [op],
            baseTextLength: oldText.count,
            baseLogicalClock: baseClock
        )
    }

    /// 本地删除一段范围的文本，返回需向局域网广播的增量 OperationDelta
    @discardableResult
    public func localDelete(range: Range<Int>) -> OperationDelta {
        lock.lock()
        defer { lock.unlock() }

        let oldText = state.text
        let safeStart = max(0, min(range.lowerBound, oldText.count))
        let safeEnd = max(safeStart, min(range.upperBound, oldText.count))
        let length = safeEnd - safeStart

        let baseClock = state.logicalClock
        guard length > 0 else {
            return OperationDelta(
                docId: docId,
                logicalClock: state.logicalClock,
                peerDeviceId: clientId,
                fullText: oldText,
                timestamp: state.updatedAt,
                operations: [],
                baseTextLength: oldText.count,
                baseLogicalClock: baseClock
            )
        }

        let startIndex = oldText.index(oldText.startIndex, offsetBy: safeStart)
        let endIndex = oldText.index(oldText.startIndex, offsetBy: safeEnd)
        var newText = oldText
        newText.removeSubrange(startIndex..<endIndex)

        state.logicalClock += 1
        state.updatedAt = Date()
        state.lastPeerId = clientId
        state.text = newText

        let op = TextOperation.delete(location: safeStart, length: length)
        pendingLocalOperations.append(PendingLocalOp(clock: state.logicalClock, op: op, baseLength: oldText.count))

        return OperationDelta(
            docId: docId,
            logicalClock: state.logicalClock,
            peerDeviceId: clientId,
            fullText: newText,
            timestamp: state.updatedAt,
            operations: [op],
            baseTextLength: oldText.count,
            baseLogicalClock: baseClock
        )
    }

    /// 本地替换一段范围的文本，返回需向局域网广播的增量 OperationDelta
    @discardableResult
    public func localReplace(range: Range<Int>, with text: String) -> OperationDelta {
        lock.lock()
        defer { lock.unlock() }

        let oldText = state.text
        let safeStart = max(0, min(range.lowerBound, oldText.count))
        let safeEnd = max(safeStart, min(range.upperBound, oldText.count))
        let length = safeEnd - safeStart

        let startIndex = oldText.index(oldText.startIndex, offsetBy: safeStart)
        let endIndex = oldText.index(oldText.startIndex, offsetBy: safeEnd)
        var newText = oldText
        newText.replaceSubrange(startIndex..<endIndex, with: text)

        let baseClock = state.logicalClock
        state.logicalClock += 1
        state.updatedAt = Date()
        state.lastPeerId = clientId
        state.text = newText

        let op = TextOperation.replace(location: safeStart, length: length, text: text)
        pendingLocalOperations.append(PendingLocalOp(clock: state.logicalClock, op: op, baseLength: oldText.count))

        return OperationDelta(
            docId: docId,
            logicalClock: state.logicalClock,
            peerDeviceId: clientId,
            fullText: newText,
            timestamp: state.updatedAt,
            operations: [op],
            baseTextLength: oldText.count,
            baseLogicalClock: baseClock
        )
    }

    /// 清空画板
    @discardableResult
    public func localClear() -> OperationDelta {
        lock.lock()
        defer { lock.unlock() }

        let oldText = state.text
        let baseClock = state.logicalClock
        guard !oldText.isEmpty else {
            return OperationDelta(
                docId: docId,
                logicalClock: state.logicalClock,
                peerDeviceId: clientId,
                fullText: "",
                timestamp: state.updatedAt,
                operations: [],
                baseTextLength: 0,
                baseLogicalClock: baseClock
            )
        }

        state.logicalClock += 1
        state.updatedAt = Date()
        state.lastPeerId = clientId
        state.text = ""

        let op = TextOperation.delete(location: 0, length: oldText.count)
        pendingLocalOperations.append(PendingLocalOp(clock: state.logicalClock, op: op, baseLength: oldText.count))

        return OperationDelta(
            docId: docId,
            logicalClock: state.logicalClock,
            peerDeviceId: clientId,
            fullText: "",
            timestamp: state.updatedAt,
            operations: [op],
            baseTextLength: oldText.count,
            baseLogicalClock: baseClock
        )
    }

    /// 高性能线性单次差分（支持 50,000 字符长文本快速提取增量 Delta，耗时 <= 50ms）
    @discardableResult
    public func updateText(_ newText: String) -> OperationDelta {
        lock.lock()
        defer { lock.unlock() }

        let oldText = state.text
        let baseClock = state.logicalClock
        if newText == oldText {
            return OperationDelta(
                docId: docId,
                logicalClock: state.logicalClock,
                peerDeviceId: clientId,
                fullText: oldText,
                timestamp: state.updatedAt,
                operations: [],
                baseTextLength: oldText.count,
                baseLogicalClock: baseClock
            )
        }

        // 基于最长公共前缀和后缀的 O(N) 极速线性差分
        let oldChars = Array(oldText)
        let newChars = Array(newText)
        let oldLen = oldChars.count
        let newLen = newChars.count

        var prefixLen = 0
        while prefixLen < oldLen && prefixLen < newLen && oldChars[prefixLen] == newChars[prefixLen] {
            prefixLen += 1
        }

        var suffixLen = 0
        let maxSuffix = min(oldLen - prefixLen, newLen - prefixLen)
        while suffixLen < maxSuffix && oldChars[oldLen - 1 - suffixLen] == newChars[newLen - 1 - suffixLen] {
            suffixLen += 1
        }

        let deleteLen = oldLen - prefixLen - suffixLen
        let insertSlice = newChars[prefixLen..<(newLen - suffixLen)]
        let insertStr = String(insertSlice)

        var ops: [TextOperation] = []
        if deleteLen > 0 && !insertStr.isEmpty {
            ops.append(.replace(location: prefixLen, length: deleteLen, text: insertStr))
        } else if deleteLen > 0 {
            ops.append(.delete(location: prefixLen, length: deleteLen))
        } else if !insertStr.isEmpty {
            ops.append(.insert(location: prefixLen, text: insertStr))
        }

        state.logicalClock += 1
        state.updatedAt = Date()
        state.lastPeerId = clientId
        state.text = newText

        for op in ops {
            pendingLocalOperations.append(PendingLocalOp(clock: state.logicalClock, op: op, baseLength: oldLen))
        }

        return OperationDelta(
            docId: docId,
            logicalClock: state.logicalClock,
            peerDeviceId: clientId,
            fullText: newText,
            timestamp: state.updatedAt,
            operations: ops,
            baseTextLength: oldLen,
            baseLogicalClock: baseClock
        )
    }

    // MARK: - 远端增量应用与 LWW 收敛 (Remote Delta & Convergence)

    /// 接收并应用来自远端对等设备的增量 Delta
    /// - Returns: 本地展示文本是否发生变化
    @discardableResult
    public func applyRemote(delta: OperationDelta) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        // 1. 过滤本机自身发出的 Delta
        guard delta.peerDeviceId != self.clientId else { return false }

        let previousText = state.text

        // 2. 更新因果逻辑时钟 (Lamport 时钟推进)
        let localClock = state.logicalClock
        let remoteClock = delta.logicalClock
        let nextClock = max(localClock, remoteClock) + 1

        // 3. 文本已完全一致时仅推进时钟
        if state.text == delta.fullText {
            state.logicalClock = max(localClock, remoteClock) == localClock ? localClock : nextClock
            pendingLocalOperations.removeAll()
            return false
        }

        // 4. 清理已被该 Delta 因果基准所覆盖的旧本地操作
        pendingLocalOperations.removeAll(where: { $0.clock <= delta.baseLogicalClock })

        // 5. 若本地没有未同步的真正并发修改：校验基准并应用或按 LWW 自愈
        if pendingLocalOperations.isEmpty {
            let requiresFullTextHeal = canNotApplyOperationsCleanly(delta.operations, on: state.text, baseTextLength: delta.baseTextLength)

            if remoteClock < localClock && requiresFullTextHeal {
                // 过期或分叉的旧增量帧：仅当远端依 LWW 胜出时才采纳 fullText
                let remoteIsDominant = isRemoteDominant(
                    remoteClock: remoteClock,
                    remoteTime: delta.timestamp,
                    remotePeer: delta.peerDeviceId,
                    localClock: localClock,
                    localTime: state.updatedAt,
                    localPeer: state.lastPeerId.isEmpty ? clientId : state.lastPeerId
                )
                if remoteIsDominant {
                    state.text = delta.fullText
                    state.updatedAt = delta.timestamp
                    state.lastPeerId = delta.peerDeviceId
                }
                state.logicalClock = nextClock
                return state.text != previousText
            }

            if requiresFullTextHeal {
                // 接收端此前漏帧导致偏移越界或本地仍为空白，直接采纳远端 fullText 自愈，避免切片错位
                state.text = delta.fullText
            } else {
                applyOperationsDirectly(delta.operations, fallbackFullText: delta.fullText)
            }
            state.logicalClock = nextClock
            state.updatedAt = delta.timestamp
            state.lastPeerId = delta.peerDeviceId
            return state.text != previousText
        }

        // 6. 存在并发本地修改：判断是否存在冲突 (Conflict)
        let activeLocalOps = pendingLocalOperations.map { $0.op }
        let hasConflict = detectConflict(remoteOps: delta.operations, localOps: activeLocalOps)

        if !hasConflict && tryApplyOTOperations(remoteOps: delta.operations, activeLocalOps: activeLocalOps) {
            // 无冲突场景下成功完成增量 OT 偏移合并
            state.logicalClock = nextClock
            state.updatedAt = max(state.updatedAt, delta.timestamp)
            pendingLocalOperations.removeAll()
            return state.text != previousText
        }

        // 7. 发生冲突（网络分区离线并发修改/重叠区域修改）：基于因果时钟与时间戳的 LWW 全序收敛
        let remoteIsDominant = isRemoteDominant(
            remoteClock: remoteClock,
            remoteTime: delta.timestamp,
            remotePeer: delta.peerDeviceId,
            localClock: localClock,
            localTime: state.updatedAt,
            localPeer: state.lastPeerId.isEmpty ? clientId : state.lastPeerId
        )

        if remoteIsDominant {
            state.text = delta.fullText
            state.updatedAt = delta.timestamp
            state.lastPeerId = delta.peerDeviceId
        }
        state.logicalClock = nextClock
        pendingLocalOperations.removeAll()
        return state.text != previousText
    }

    /// 兼容调用方法 (重载)
    @discardableResult
    public func applyRemote(batch: OperationDelta) -> Bool {
        applyRemote(delta: batch)
    }

    /// 兼容旧版 CRDTDeltaBatch
    public func applyRemote(batch: CRDTDeltaBatch) {
        if let delta = batch.delta {
            applyRemote(delta: delta)
            return
        }
        // 如果是由旧版 CRDTOperation 组成的批次，进行平滑适配
        lock.lock()
        defer { lock.unlock() }

        guard batch.clientId != self.clientId else { return }
        for op in batch.operations {
            switch op {
            case .insert(_, let char, _, let clock, let client):
                state.logicalClock = max(state.logicalClock, Int64(clock)) + 1
                state.text.append(char)
                state.lastPeerId = client
                state.updatedAt = Date()
            case .delete(_, let clock, let client):
                state.logicalClock = max(state.logicalClock, Int64(clock)) + 1
                if !state.text.isEmpty {
                    state.text.removeLast()
                }
                state.lastPeerId = client
                state.updatedAt = Date()
            }
        }
    }

    /// 全量文档状态合并 (用于设备上线、配对建立与断网重连的幂等 LWW 收敛)
    @discardableResult
    public func merge(remoteState: DocumentState) -> MergeResult {
        lock.lock()
        defer { lock.unlock() }

        if state == remoteState {
            return MergeResult(didChangeText: false, convergedState: state)
        }

        let previousText = state.text

        if state.text == remoteState.text {
            if remoteState.isMoreRecent(than: state) {
                state.logicalClock = max(state.logicalClock, remoteState.logicalClock)
                state.updatedAt = remoteState.updatedAt
                state.lastPeerId = remoteState.lastPeerId
                pendingLocalOperations.removeAll()
            } else if state.logicalClock < remoteState.logicalClock {
                state.logicalClock = remoteState.logicalClock
            }
            return MergeResult(didChangeText: false, convergedState: state)
        }

        if remoteState.isMoreRecent(than: state) {
            state.text = remoteState.text
            state.logicalClock = max(state.logicalClock, remoteState.logicalClock)
            state.updatedAt = remoteState.updatedAt
            state.lastPeerId = remoteState.lastPeerId
            pendingLocalOperations.removeAll()
        }

        return MergeResult(
            didChangeText: state.text != previousText,
            convergedState: state
        )
    }

    // MARK: - 内部私有合并与收敛算法 (Private Convergence Helpers)

    /// 检测远端操作集与本地操作集之间是否存在互斥冲突
    private func detectConflict(remoteOps: [TextOperation], localOps: [TextOperation]) -> Bool {
        guard !remoteOps.isEmpty, !localOps.isEmpty else { return false }

        for rOp in remoteOps {
            for lOp in localOps {
                switch (rOp, lOp) {
                case (.insert(let rLoc, _), .insert(let lLoc, _)):
                    // 若在相同位置并发插入，判定为冲突，交由 LWW 裁决
                    if rLoc == lLoc { return true }
                case (.replace, _), (_, .replace):
                    // 替换操作涉及整体范围变动，直接判定为冲突
                    return true
                case (.delete(let rLoc, let rLen), .delete(let lLoc, let lLen)):
                    // 删除范围发生重叠，判定为冲突
                    let rRange = rLoc..<(rLoc + rLen)
                    let lRange = lLoc..<(lLoc + lLen)
                    if rRange.overlaps(lRange) { return true }
                case (.insert(let rLoc, _), .delete(let lLoc, let lLen)):
                    if (lLoc..<(lLoc + lLen)).contains(rLoc) { return true }
                case (.delete(let rLoc, let rLen), .insert(let lLoc, _)):
                    if (rLoc..<(rLoc + rLen)).contains(lLoc) { return true }
                }
            }
        }
        return false
    }

    /// 检测当前本地文本是否缺少前置历史（如本地为空但增量基准非空，或操作偏移越界），需要直接以 fullText 自愈
    private func canNotApplyOperationsCleanly(
        _ ops: [TextOperation],
        on text: String,
        baseTextLength: Int
    ) -> Bool {
        if text.isEmpty && baseTextLength > 0 {
            return true
        }
        var simulatedCount = text.count
        for op in ops {
            switch op {
            case .insert(let location, let inserted):
                if location < 0 || location > simulatedCount {
                    return true
                }
                simulatedCount += inserted.count
            case .delete(let location, let length):
                if location < 0 || location + length > simulatedCount {
                    return true
                }
                simulatedCount -= length
            case .replace(let location, let length, let replaced):
                if location < 0 || location + length > simulatedCount {
                    return true
                }
                simulatedCount = simulatedCount - length + replaced.count
            }
        }
        return false
    }

    /// 直接将一组 TextOperation 施加到当前文本
    private func applyOperationsDirectly(_ ops: [TextOperation], fallbackFullText: String) {
        guard !ops.isEmpty else {
            state.text = fallbackFullText
            return
        }

        var text = state.text
        for op in ops {
            switch op {
            case .insert(let location, let insertedText):
                let safeLoc = max(0, min(location, text.count))
                let idx = text.index(text.startIndex, offsetBy: safeLoc)
                text.insert(contentsOf: insertedText, at: idx)

            case .delete(let location, let length):
                let safeStart = max(0, min(location, text.count))
                let safeEnd = max(safeStart, min(safeStart + length, text.count))
                let startIdx = text.index(text.startIndex, offsetBy: safeStart)
                let endIdx = text.index(text.startIndex, offsetBy: safeEnd)
                text.removeSubrange(startIdx..<endIdx)

            case .replace(let location, let length, let replacedText):
                let safeStart = max(0, min(location, text.count))
                let safeEnd = max(safeStart, min(safeStart + length, text.count))
                let startIdx = text.index(text.startIndex, offsetBy: safeStart)
                let endIdx = text.index(text.startIndex, offsetBy: safeEnd)
                text.replaceSubrange(startIdx..<endIdx, with: replacedText)
            }
        }
        state.text = text
    }

    /// 针对非冲突的并发编辑执行基于偏移量的操作转换 (OT)
    private func tryApplyOTOperations(remoteOps: [TextOperation], activeLocalOps: [TextOperation]) -> Bool {
        guard !remoteOps.isEmpty, !activeLocalOps.isEmpty else { return false }

        var currentText = state.text
        var canTransform = true

        for remoteOp in remoteOps {
            switch remoteOp {
            case .insert(let remoteLoc, let remoteStr):
                var adjustedLoc = remoteLoc

                for localOp in activeLocalOps {
                    switch localOp {
                    case .insert(let localLoc, let localStr):
                        if localLoc <= remoteLoc {
                            adjustedLoc += localStr.count
                        }
                    case .delete(let localLoc, let localLen):
                        if localLoc + localLen <= remoteLoc {
                            adjustedLoc -= localLen
                        } else if localLoc < remoteLoc {
                            canTransform = false
                        }
                    case .replace:
                        canTransform = false
                    }
                }

                if canTransform {
                    let safeLoc = max(0, min(adjustedLoc, currentText.count))
                    let idx = currentText.index(currentText.startIndex, offsetBy: safeLoc)
                    currentText.insert(contentsOf: remoteStr, at: idx)
                }

            default:
                canTransform = false
            }

            if !canTransform { break }
        }

        if canTransform {
            state.text = currentText
            return true
        }

        return false
    }

    /// LWW 全序比较函数 (基于因果逻辑时钟、物理时间戳与客户端 ID 字典序打破平局)
    private func isRemoteDominant(
        remoteClock: Int64,
        remoteTime: Date,
        remotePeer: String,
        localClock: Int64,
        localTime: Date,
        localPeer: String
    ) -> Bool {
        if remoteClock != localClock {
            return remoteClock > localClock
        }
        let timeRemote = remoteTime.timeIntervalSince1970
        let timeLocal = localTime.timeIntervalSince1970
        if abs(timeRemote - timeLocal) > 0.000001 {
            return timeRemote > timeLocal
        }
        return remotePeer > localPeer
    }
}
