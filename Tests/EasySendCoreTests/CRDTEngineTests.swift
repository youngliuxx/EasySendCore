import XCTest
@testable import EasySendCore

final class CRDTEngineTests: XCTestCase {

    // MARK: - 1. 正常流测试 (Normal Flow)

    func testBasicInsertAndRender() {
        let engine = CRDTEngine(clientId: "client-A")
        let delta = engine.localInsert(text: "Hello", at: 0)

        XCTAssertEqual(engine.currentText, "Hello")
        XCTAssertEqual(delta.operations.count, 1)
        XCTAssertEqual(delta.fullText, "Hello")
        XCTAssertEqual(engine.logicalClock, 1)
    }

    func testDeleteOperations() {
        let engine = CRDTEngine(clientId: "client-A")
        _ = engine.localInsert(text: "Hello World", at: 0)
        XCTAssertEqual(engine.currentText, "Hello World")

        // 删除 " World" (index 5..<11)
        let deleteDelta = engine.localDelete(range: 5..<11)
        XCTAssertEqual(engine.currentText, "Hello")
        XCTAssertEqual(deleteDelta.operations.count, 1)
        XCTAssertEqual(deleteDelta.fullText, "Hello")
    }

    func testReplaceOperations() {
        let engine = CRDTEngine(clientId: "client-A")
        _ = engine.localInsert(text: "Hello Swift", at: 0)

        // 替换 "Swift" 为 "World"
        let replaceDelta = engine.localReplace(range: 6..<11, with: "World")
        XCTAssertEqual(engine.currentText, "Hello World")
        XCTAssertEqual(replaceDelta.operations.count, 1)
        XCTAssertEqual(replaceDelta.fullText, "Hello World")
    }

    func testClearOperations() {
        let engine = CRDTEngine(clientId: "client-A")
        _ = engine.localInsert(text: "Some Content", at: 0)
        XCTAssertEqual(engine.currentText, "Some Content")

        let clearDelta = engine.localClear()
        XCTAssertEqual(engine.currentText, "")
        XCTAssertEqual(clearDelta.fullText, "")
    }

    func testConvergenceBetweenTwoPeers_AlternatingTyping() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        // 1. A 初始输入 "Cat"
        let batchA = engineA.localInsert(text: "Cat", at: 0)
        // B 同步 A 的输入
        engineB.applyRemote(delta: batchA)
        XCTAssertEqual(engineB.currentText, "Cat")
        XCTAssertEqual(engineA.currentText, engineB.currentText)

        // 2. A 在末尾追加 "s" (at 3)
        let batchA2 = engineA.localInsert(text: "s", at: 3)
        // 3. B 在开头插入 "Big " (at 0)
        let batchB2 = engineB.localInsert(text: "Big ", at: 0)

        // 4. 交叉同步 Delta
        engineA.applyRemote(delta: batchB2)
        engineB.applyRemote(delta: batchA2)

        // 最终收敛断言：两端渲染出来的文案必须 100% 相同且收敛为 "Big Cats"
        XCTAssertEqual(engineA.currentText, engineB.currentText)
        XCTAssertEqual(engineA.currentText, "Big Cats")
    }

    func testMultiRoundBidirectionalTypingConvergence() {
        let engineA = CRDTEngine(clientId: "device-A")
        let engineB = CRDTEngine(clientId: "device-B")

        // Round 1: A 键入
        let delta1 = engineA.localInsert(text: "Apple ", at: 0)
        engineB.applyRemote(delta: delta1)
        XCTAssertEqual(engineB.currentText, "Apple ")

        // Round 2: B 追加
        let delta2 = engineB.localInsert(text: "Ecosystem", at: 6)
        engineA.applyRemote(delta: delta2)
        XCTAssertEqual(engineA.currentText, "Apple Ecosystem")

        // Round 3: A 在末尾追加
        let delta3 = engineA.localInsert(text: " Rocks!", at: 15)
        engineB.applyRemote(delta: delta3)
        XCTAssertEqual(engineB.currentText, "Apple Ecosystem Rocks!")

        // 验证因果时钟递增
        XCTAssertGreaterThan(engineA.logicalClock, delta1.logicalClock)
        XCTAssertEqual(engineA.currentText, engineB.currentText)
    }

    // MARK: - 2. 异常边界 1: 网络分区并发编辑与 LWW 收敛 (Partition & Deterministic Merge)

    func testNetworkPartition_ConcurrentEditsDeterministicLWWConvergence() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        // 1. 同步初始公共基准文本
        let initDelta = engineA.localInsert(text: "Shared Document", at: 0)
        engineB.applyRemote(delta: initDelta)
        XCTAssertEqual(engineA.currentText, "Shared Document")
        XCTAssertEqual(engineB.currentText, "Shared Document")

        // 2. 模拟网络分区 (断网)：两端在离线状态下各自产生互斥并发修改
        // 设置确定的时间戳：B 的时间戳稍晚于 A
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_010) // 10秒后

        let deltaA = engineA.updateText("Shared Document [Edited by Mac Offline]")
        // 人为模拟 A 的时间戳
        let deltaAWithTime = OperationDelta(
            docId: deltaA.docId,
            logicalClock: deltaA.logicalClock,
            peerDeviceId: deltaA.peerDeviceId,
            fullText: deltaA.fullText,
            timestamp: t1,
            operations: deltaA.operations,
            baseTextLength: deltaA.baseTextLength
        )

        let deltaB = engineB.updateText("Shared Document [Edited by iPhone Offline]")
        // 人为模拟 B 的时间戳晚于 A
        let deltaBWithTime = OperationDelta(
            docId: deltaB.docId,
            logicalClock: deltaB.logicalClock,
            peerDeviceId: deltaB.peerDeviceId,
            fullText: deltaB.fullText,
            timestamp: t2,
            operations: deltaB.operations,
            baseTextLength: deltaB.baseTextLength
        )

        // 3. 网络自愈重连：双端交换离线期间的 Delta
        // A 接收 B 的修改
        engineA.applyRemote(delta: deltaBWithTime)
        // B 接收 A 的修改
        engineB.applyRemote(delta: deltaAWithTime)

        // 4. 验证 LWW 确定性收敛：由于 B 的时间戳更新，B 胜出
        XCTAssertEqual(engineA.currentText, engineB.currentText)
        XCTAssertEqual(engineA.currentText, "Shared Document [Edited by iPhone Offline]")
        XCTAssertEqual(engineB.currentText, "Shared Document [Edited by iPhone Offline]")
        XCTAssertFalse(engineA.currentText.isEmpty)
    }

    func testNetworkPartition_ReverseArrivalOrderConvergence() {
        // 验证不论接收顺序如何颠倒，收敛结果严格确定唯一
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        let initDelta = engineA.localInsert(text: "Base", at: 0)
        engineB.applyRemote(delta: initDelta)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_020)

        let deltaA = engineA.updateText("Base Edit Mac")
        let deltaAWithTime = OperationDelta(
            docId: deltaA.docId,
            logicalClock: deltaA.logicalClock,
            peerDeviceId: deltaA.peerDeviceId,
            fullText: deltaA.fullText,
            timestamp: t1,
            operations: deltaA.operations,
            baseTextLength: deltaA.baseTextLength
        )

        let deltaB = engineB.updateText("Base Edit iPhone")
        let deltaBWithTime = OperationDelta(
            docId: deltaB.docId,
            logicalClock: deltaB.logicalClock,
            peerDeviceId: deltaB.peerDeviceId,
            fullText: deltaB.fullText,
            timestamp: t2,
            operations: deltaB.operations,
            baseTextLength: deltaB.baseTextLength
        )

        // 反转同步顺序：B 先收 A，A 再收 B
        engineB.applyRemote(delta: deltaAWithTime)
        engineA.applyRemote(delta: deltaBWithTime)

        XCTAssertEqual(engineA.currentText, engineB.currentText)
        XCTAssertEqual(engineA.currentText, "Base Edit iPhone")
    }

    // MARK: - 3. 异常边界 2: 50,000 字符长文本差分性能与防卡死 (50k Performance & Anti-Freeze)

    func testLargeText50000Characters_DiffAndConvergencePerformance() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        // 构造恰好 50,000 字符的长文本 (5000 行，每行 10 字符)
        let pattern = "123456789\n" // 恰好 10 字符
        let repeatCount = 5000
        let longText50k = String(repeating: pattern, count: repeatCount)
        XCTAssertEqual(longText50k.count, 50_000)

        // 1. 验证单次送入 50,000 字符快速差分 (要求 <= 50ms)
        let startTime = CFAbsoluteTimeGetCurrent()
        let delta = engineA.updateText(longText50k)
        let diffDuration = CFAbsoluteTimeGetCurrent() - startTime

        // 断言耗时远低于 50ms (0.05s)
        XCTAssertLessThan(diffDuration, 0.05, "50,000 字符差分耗时 (\(diffDuration * 1000) ms) 超出 50ms 门禁要求")
        XCTAssertEqual(engineA.currentText.count, 50_000)
        XCTAssertEqual(delta.fullText.count, 50_000)

        // 2. 远端应用 50,000 字符 Delta 收敛性能
        let applyStartTime = CFAbsoluteTimeGetCurrent()
        engineB.applyRemote(delta: delta)
        let applyDuration = CFAbsoluteTimeGetCurrent() - applyStartTime

        XCTAssertLessThan(applyDuration, 0.05, "50,000 字符对端收敛耗时 (\(applyDuration * 1000) ms) 超出 50ms 门禁要求")
        XCTAssertEqual(engineB.currentText.count, 50_000)
        XCTAssertEqual(engineA.currentText, engineB.currentText)

        // 3. 在 50,000 字符长文本中间局部替换 100 字符，测试差分精准度与极速局部提取
        var modifiedText = longText50k
        let replaceRange = modifiedText.index(modifiedText.startIndex, offsetBy: 25000)..<modifiedText.index(modifiedText.startIndex, offsetBy: 25100)
        let replacement = String(repeating: "X", count: 100)
        modifiedText.replaceSubrange(replaceRange, with: replacement)

        let patchStartTime = CFAbsoluteTimeGetCurrent()
        let patchDelta = engineA.updateText(modifiedText)
        let patchDuration = CFAbsoluteTimeGetCurrent() - patchStartTime

        XCTAssertLessThan(patchDuration, 0.03, "长文本局部差分耗时 (\(patchDuration * 1000) ms) 应在 30ms 极速以内")
        XCTAssertEqual(patchDelta.operations.count, 1) // 提取为单个 replace 操作
        XCTAssertEqual(patchDelta.operations.first, .replace(location: 25000, length: 100, text: replacement))

        // 对端应用局部补丁
        engineB.applyRemote(delta: patchDelta)
        XCTAssertEqual(engineB.currentText, engineA.currentText)
        XCTAssertEqual(engineB.currentText.count, 50_000)
    }

    // MARK: - 4. 并发安全性与内存防御 (Concurrency Safety)

    func testConcurrentMultithreadedAccess_NoDataRaceOrCrash() {
        let engine = CRDTEngine(clientId: "concurrent-client")
        let expectation = expectation(description: "Concurrent edits finish safely")
        let iterations = 200

        DispatchQueue.concurrentPerform(iterations: iterations) { i in
            if i % 2 == 0 {
                _ = engine.localInsert(text: "A", at: 0)
            } else {
                _ = engine.currentText
            }
        }

        expectation.fulfill()
        wait(for: [expectation], timeout: 5.0)

        XCTAssertGreaterThan(engine.currentText.count, 0)
        XCTAssertGreaterThan(engine.logicalClock, 0)
    }

    // MARK: - 5. 离线重连与新上线设备全量状态收敛 (Offline-to-Online State Convergence)

    func testMerge_OfflinePeerReceivesOnlineContent() {
        let onlineEngine = CRDTEngine(clientId: "device-mac")
        _ = onlineEngine.updateText("Meeting notes: launch at 10:00")

        // 模拟后上线设备：全新空白状态，updatedAt 物理时间晚于在线端也必须被在线端逻辑时钟覆盖
        let newlyOnlineEngine = CRDTEngine(clientId: "device-iphone")
        let result = newlyOnlineEngine.merge(remoteState: onlineEngine.currentState)

        XCTAssertTrue(result.didChangeText)
        XCTAssertEqual(newlyOnlineEngine.currentText, "Meeting notes: launch at 10:00")
        XCTAssertEqual(newlyOnlineEngine.currentState, onlineEngine.currentState)
    }

    func testMerge_RejoinedAuthorReceivesOwnPreviousContentAfterRestart() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineBInitial = CRDTEngine(clientId: "device-iphone")

        // B 先输入内容并同步给 A（此时 A 的 lastPeerId 为 device-iphone）
        let deltaFromB = engineBInitial.updateText("Draft written by iPhone")
        engineA.applyRemote(delta: deltaFromB)
        XCTAssertEqual(engineA.currentState.lastPeerId, "device-iphone")

        // 模拟 B 离线重启（状态归零，lastPeerId 也是 device-iphone）
        let engineBRestarted = CRDTEngine(clientId: "device-iphone")
        let result = engineBRestarted.merge(remoteState: engineA.currentState)

        XCTAssertTrue(result.didChangeText)
        XCTAssertEqual(engineBRestarted.currentText, "Draft written by iPhone")
        XCTAssertEqual(engineBRestarted.currentState, engineA.currentState)
    }

    func testMerge_OnlineClearOverridesStaleOfflineDraft() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        // 双端先同步一份初始内容
        let initDelta = engineA.updateText("Temporary secret")
        engineB.applyRemote(delta: initDelta)
        XCTAssertEqual(engineB.currentText, "Temporary secret")

        // B 离线后，A 执行清空操作
        _ = engineA.localClear()
        XCTAssertEqual(engineA.currentText, "")

        // B 重新上线并合并 A 的最新状态，应同步清空
        let result = engineB.merge(remoteState: engineA.currentState)
        XCTAssertTrue(result.didChangeText)
        XCTAssertEqual(engineB.currentText, "")
        XCTAssertEqual(engineB.currentState, engineA.currentState)
    }

    func testMerge_IdempotentNoInfinitePong() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        _ = engineA.updateText("Converged text")
        let firstMerge = engineB.merge(remoteState: engineA.currentState)
        XCTAssertTrue(firstMerge.didChangeText)

        // 再次互相同步不会触发文本变更或时钟自增震荡
        let secondMergeA = engineA.merge(remoteState: engineB.currentState)
        let secondMergeB = engineB.merge(remoteState: engineA.currentState)
        XCTAssertFalse(secondMergeA.didChangeText)
        XCTAssertFalse(secondMergeB.didChangeText)
        XCTAssertEqual(engineA.currentState, engineB.currentState)
    }

    func testApplyRemoteDelta_HealsWhenBaseLengthMismatched() {
        let engineA = CRDTEngine(clientId: "device-mac")
        let engineB = CRDTEngine(clientId: "device-iphone")

        // A 输入第一段（假设 B 离线漏掉了该帧）
        _ = engineA.updateText("Hello")
        // A 继续在末尾追加，此时 baseTextLength == 5
        let secondDelta = engineA.updateText("Hello World")

        // B 仍为空字符串（长度 0 != 5），应用 secondDelta 应自动采纳 fullText 自愈，而非切片错位
        let didChange = engineB.applyRemote(delta: secondDelta)
        XCTAssertTrue(didChange)
        XCTAssertEqual(engineB.currentText, "Hello World")
    }
}
