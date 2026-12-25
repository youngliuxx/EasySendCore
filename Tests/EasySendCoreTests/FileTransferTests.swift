import XCTest
import CryptoKit
@testable import EasySendCore

private actor TestFrameRecorder {
    private(set) var frames: [(messageId: UUID, type: EasyFrame.FrameType)] = []

    func record(messageId: UUID, type: EasyFrame.FrameType) {
        frames.append((messageId: messageId, type: type))
    }
}

private actor TestChunkCounter {
    private(set) var count: Int = 0

    func increment() {
        count += 1
    }
}

final class FileTransferTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("EasySendTransferTest_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        super.tearDown()
    }

    // MARK: - 辅助方法

    /// 辅助方法：生成指定字节大小的测试文件并写入磁盘
    private func createTestFile(named name: String, size: Int) throws -> URL {
        let fileURL = tempDir.appendingPathComponent(name)
        var data = Data(count: size)
        for i in 0..<size {
            data[i] = UInt8(i & 0xFF)
        }
        try data.write(to: fileURL)
        return fileURL
    }

    /// 辅助方法：创建大体积稀疏文件 (APFS Sparse File，不实际占用磁盘空间)
    private func createSparseTestFile(named name: String, logicalSize: Int64) throws -> URL {
        let fileURL = tempDir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.truncate(atOffset: UInt64(logicalSize))
        try handle.close()
        return fileURL
    }

    /// 辅助方法：流式计算本地文件 SHA-256
    private func computeSHA256(for fileURL: URL) throws -> String {
        try ChunkReader.computeSHA256(for: fileURL)
    }

    // MARK: - 1. 正常流测试 (Normal Streams)

    /// 正常流 1：流式传输 5MB 临时文件（20 个 256KB 分块），接收端落盘哈希与发送端完全一致
    func testNormalStream_5MBFileTransfer_HashMatchesExactly() async throws {
        let senderBase = tempDir.appendingPathComponent("Sender5MB")
        let receiverBase = tempDir.appendingPathComponent("Receiver5MB")

        let sender = FileTransferPipeline(
            baseDirectory: senderBase,
            currentDeviceId: "sender-device-5mb",
            currentDeviceName: "Sender Mac"
        )
        let receiver = FileTransferPipeline(
            baseDirectory: receiverBase,
            currentDeviceId: "receiver-device-5mb",
            currentDeviceName: "Receiver iPhone"
        )

        // 5MB 文件 = 5 * 1024 * 1024 = 5,242,880 字节 (恰好 20 个 256KB 分块)
        let fileSize = 5 * 1024 * 1024
        let testFile = try createTestFile(named: "archive_5mb.zip", size: fileSize)
        let originalHash = try computeSHA256(for: testFile)
        let messageId = UUID()

        let chunkCounter = TestChunkCounter()
        let recorder = TestFrameRecorder()

        let sessionId = try await sender.enqueueSend(
            fileURL: testFile,
            messageId: messageId,
            to: "receiver-device-5mb",
            frameSender: { frame in
                await recorder.record(messageId: messageId, type: frame.type)
                if frame.type == .fileChunk {
                    await chunkCounter.increment()
                }
                // 模拟网络回路直连投递
                try await receiver.handleIncomingFrame(frame)
            }
        )

        let totalChunksSent = await chunkCounter.count
        XCTAssertEqual(totalChunksSent, 20, "5MB 文件必须严格分切为 20 个 256KB 分块")

        let frames = await recorder.frames
        XCTAssertEqual(frames.count, 22) // 1 preflight + 20 chunks + 1 complete = 22 frames
        XCTAssertEqual(frames.first?.type, .fileTransferPreflight)
        XCTAssertEqual(frames.last?.type, .fileTransferComplete)

        // 验证接收端落盘文件位置 (保留原始文件名) 与 SHA-256
        let expectedRelativePath = "Media/sender-device-5mb/archive_5mb.zip"
        let receivedFileURL = receiverBase.appendingPathComponent(expectedRelativePath)

        XCTAssertTrue(FileManager.default.fileExists(atPath: receivedFileURL.path), "接收端最终落盘文件必须存在")
        let receivedHash = try computeSHA256(for: receivedFileURL)
        XCTAssertEqual(receivedHash, originalHash, "接收端落盘哈希与发送端必须完全一致")

        // 验证中间临时文件被完全清理
        let tempTmpURL = receiverBase.appendingPathComponent("Temp/\(sessionId.uuidString).tmp")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempTmpURL.path), "传输成功后 .tmp 临时文件必须被自动移除")
    }

    /// 正常流 2：跨块传输（700KB，包含 3 个 256KB 分块），端到端重组还原与回调验证
    func testNormalStream_MultiChunk700KB_EndToEndRoundTrip() async throws {
        let senderBase = tempDir.appendingPathComponent("Sender700KB")
        let receiverBase = tempDir.appendingPathComponent("Receiver700KB")

        let sender = FileTransferPipeline(
            baseDirectory: senderBase,
            currentDeviceId: "sender-device-700k",
            currentDeviceName: "Sender Mac"
        )
        let receiver = FileTransferPipeline(
            baseDirectory: receiverBase,
            currentDeviceId: "receiver-device-700k",
            currentDeviceName: "Receiver iPad"
        )

        // 700KB = 256KB + 256KB + 188KB (3 chunks)
        let fileSize = 700 * 1024
        let testFile = try createTestFile(named: "photo.heic", size: fileSize)
        let originalHash = try computeSHA256(for: testFile)
        let messageId = UUID()

        let sessionId = try await sender.enqueueSend(
            fileURL: testFile,
            messageId: messageId,
            to: "receiver-device-700k",
            frameSender: { frame in
                try await receiver.handleIncomingFrame(frame)
            }
        )

        let expectedPath = "Media/sender-device-700k/photo.heic"
        let receivedURL = receiverBase.appendingPathComponent(expectedPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receivedURL.path))

        let receivedHash = try computeSHA256(for: receivedURL)
        XCTAssertEqual(receivedHash, originalHash)

        let tempTmp = receiverBase.appendingPathComponent("Temp/\(sessionId.uuidString).tmp")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempTmp.path))
    }

    // MARK: - 2. 异常边界 1 测试 (Abnormal Boundary 1: Cancellation & Zero Residue)

    /// 异常边界 1：传输完成前中途触发 cancel，断言 .tmp 临时文件已被物理擦除（FileManager.fileExists 返回 false）
    func testAbnormalBoundary1_CancelDuringTransfer_TempFilePhysicallyErased() async throws {
        let senderBase = tempDir.appendingPathComponent("SenderCancel")
        let receiverBase = tempDir.appendingPathComponent("ReceiverCancel")

        let sender = FileTransferPipeline(
            baseDirectory: senderBase,
            currentDeviceId: "sender-cancel",
            currentDeviceName: "Sender Mac"
        )
        let receiver = FileTransferPipeline(
            baseDirectory: receiverBase,
            currentDeviceId: "receiver-cancel",
            currentDeviceName: "Receiver iPhone"
        )

        // 构造 2MB 文件 (8 chunks)
        let fileSize = 2 * 1024 * 1024
        let testFile = try createTestFile(named: "big_video.mp4", size: fileSize)
        let messageId = UUID()
        let explicitSessionId = UUID()

        let tempTmpURL = receiverBase.appendingPathComponent("Temp/\(explicitSessionId.uuidString).tmp")

        let counter = TestChunkCounter()

        do {
            _ = try await sender.enqueueSend(
                fileURL: testFile,
                messageId: messageId,
                sessionId: explicitSessionId,
                to: "receiver-cancel",
                frameSender: { frame in
                    // 接收端解析并处理帧
                    try await receiver.handleIncomingFrame(frame)

                    if frame.type == .fileChunk {
                        await counter.increment()
                        let count = await counter.count
                        // 在传输第 2 块时，中途由接收端或发送端触发 cancelTransfer
                        if count == 2 {
                            // 确认此时临时分片文件已存在且有物理大小
                            XCTAssertTrue(FileManager.default.fileExists(atPath: tempTmpURL.path), "取消前 .tmp 临时文件应存在")
                            let attrs = try FileManager.default.attributesOfItem(atPath: tempTmpURL.path)
                            let currentSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                            XCTAssertGreaterThan(currentSize, 0)

                            // 触发主动取消
                            await receiver.cancelTransfer(sessionId: explicitSessionId)
                            await sender.cancelTransfer(sessionId: explicitSessionId)
                        }
                    }
                }
            )
            XCTFail("在中途取消的传输应该抛出异常，严禁伪造成功完成")
        } catch {
            // 验证抛出异常
            XCTAssertTrue(error is EasySendError || error is LocalizedError)
        }

        // 核心断言：断言 .tmp 临时分片文件已被物理擦除，沙盒零碎片残留 (Zero Residue)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tempTmpURL.path),
            "传输中途触发 cancel 后，沙盒内的 Temp/<sessionId>.tmp 临时文件必须被物理彻底擦除！"
        )

        // 验证接收端未产生任何最终媒体文件
        let expectedDest = receiverBase.appendingPathComponent("Media/sender-cancel/big_video.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedDest.path), "取消的会话严禁生成落盘文件")
    }

    /// 异常边界 1 补充：单测 ChunkWriter 在收到 cancel() 后立即物理抹除 .tmp
    func testAbnormalBoundary1_ChunkWriterCancel_DeletesTempFileImmediately() async throws {
        let tempDirURL = tempDir.appendingPathComponent("CWTemp")
        let destDirURL = tempDir.appendingPathComponent("CWDest")
        let sessionId = UUID()
        let messageId = UUID()

        let writer = try ChunkWriter(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: "test-device",
            senderName: "Tester",
            fileName: "sample.mov",
            expectedFileSize: 1_048_576,
            tempDirectory: tempDirURL,
            destinationDirectory: destDirURL
        )

        let tempFile = tempDirURL.appendingPathComponent("\(sessionId.uuidString).tmp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFile.path))

        // 写入一块数据
        let chunkData = Data(repeating: 0xEE, count: 262_144)
        try await writer.writeChunk(index: 0, data: chunkData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempFile.path))

        // 取消
        await writer.cancel(reason: "用户中断")

        // 验证物理擦除
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: tempFile.path),
            "ChunkWriter 取消后必须物理清除 .tmp 临时文件"
        )
    }

    // MARK: - 3. 异常边界 2 测试 (Abnormal Boundary 2: 10GB Hard Limit Quota)

    /// 异常边界 2：单文件超过 10GB (10,737,418,240 字节) 硬限制时抛出 hardLimitExceeded 错误并阻断 (发送端拦截)
    func testAbnormalBoundary2_SenderOver10GBFile_ThrowsHardLimitExceeded() async throws {
        let senderBase = tempDir.appendingPathComponent("Sender10GB")
        let pipeline = FileTransferPipeline(baseDirectory: senderBase)

        // 构造逻辑大小为 10.5GB 的稀疏大文件
        let oversizedBytes: Int64 = 10_737_418_240 + 512 * 1024 * 1024
        let largeFile = try createSparseTestFile(named: "oversized_movie.mkv", logicalSize: oversizedBytes)
        let messageId = UUID()

        let recorder = TestFrameRecorder()

        do {
            _ = try await pipeline.enqueueSend(
                fileURL: largeFile,
                messageId: messageId,
                to: "target-device",
                frameSender: { frame in
                    await recorder.record(messageId: messageId, type: frame.type)
                }
            )
            XCTFail("超过 10GB 的文件必须被拦截，严禁发起流式传输")
        } catch {
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, oversizedBytes, "抛出的错误参数应等于实际超限文件大小")
        }

        // 确认未向对端发送任何帧
        let frames = await recorder.frames
        XCTAssertTrue(frames.isEmpty, "超限文件在排队初期即被拦截，严禁下发任何协议帧")
    }

    /// 异常边界 2：ChunkReader 构造超 10GB 文件时立即抛出 hardLimitExceeded 错误
    func testAbnormalBoundary2_ChunkReaderOver10GB_ThrowsHardLimitExceeded() throws {
        let oversizedBytes: Int64 = 10_737_418_240 + 512 * 1024 * 1024
        let largeFile = try createSparseTestFile(named: "chunk_reader_10_5gb.bin", logicalSize: oversizedBytes)

        XCTAssertThrowsError(try ChunkReader(fileURL: largeFile)) { error in
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, oversizedBytes)
        }
    }

    /// 异常边界 2：接收端收到超 10GB 大小声明时，handleIncomingStart 即刻抛出 hardLimitExceeded 错误阻断
    func testAbnormalBoundary2_ReceiverOver10GBPayload_ThrowsHardLimitExceeded() async throws {
        let receiverBase = tempDir.appendingPathComponent("Receiver10GB")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let sessionId = UUID()
        let messageId = UUID()
        let oversizedBytes: Int64 = 10_737_418_240 + 512 * 1024 * 1024 // 10.5GB

        let oversizedStartPayload = FileTransferDTO.FileStartPayload(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: "attacker-device",
            senderName: "Attacker",
            fileName: "bomb_10_5gb.iso",
            fileSize: oversizedBytes,
            isImage: false,
            totalChunks: 43008
        )

        do {
            try await pipeline.handleIncomingStart(payload: oversizedStartPayload)
            XCTFail("接收端在收到声明超 10GB 的文件时必须抛错阻断")
        } catch {
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际收到: \(error)")
                return
            }
            XCTAssertEqual(size, oversizedBytes)
        }

        // 验证接收端绝对不创建 .tmp 文件
        let tmpFile = receiverBase.appendingPathComponent("Temp/\(sessionId.uuidString).tmp")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpFile.path), "超限阻断后不得创建任何临时文件")
    }

    /// 异常边界 2：ChunkWriter 传入超过 10GB 的 expectedFileSize 时抛出 hardLimitExceeded
    func testAbnormalBoundary2_ChunkWriterOver10GB_ThrowsHardLimitExceeded() async throws {
        let tempDirURL = tempDir.appendingPathComponent("CW10GBTemp")
        let destDirURL = tempDir.appendingPathComponent("CW10GBDest")
        let oversizedBytes: Int64 = 10_737_418_241 // 10GB + 1 字节

        XCTAssertThrowsError(
            try ChunkWriter(
                sessionId: UUID(),
                messageId: UUID(),
                senderDeviceId: "dev",
                senderName: "Dev",
                fileName: "big.bin",
                expectedFileSize: oversizedBytes,
                tempDirectory: tempDirURL,
                destinationDirectory: destDirURL
            )
        ) { error in
            guard case let EasySendError.hardLimitExceeded(size) = error else {
                XCTFail("预期抛出 EasySendError.hardLimitExceeded，实际为: \(error)")
                return
            }
            XCTAssertEqual(size, oversizedBytes)
        }
    }

    // MARK: - 4. 其它韧性与安全防御测试 (Security & Resilience)

    /// 接收端 DoS 分包累积超限防御：分块累计体积超出声明大小，拦截并物理擦除 .tmp
    func testReceiver_DoSChunkOverflowDefense_CleansUpTempFile() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverDoS")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let sessionId = UUID()
        let messageId = UUID()
        let declaredSize: Int64 = 100

        let startPayload = FileTransferDTO.FileStartPayload(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: "attacker-dos",
            senderName: "Attacker",
            fileName: "attack.bin",
            fileSize: declaredSize,
            isImage: false,
            totalChunks: 1
        )
        try await pipeline.handleIncomingStart(payload: startPayload)

        let tmpFile = receiverBase.appendingPathComponent("Temp/\(sessionId.uuidString).tmp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpFile.path))

        // 发送 200 字节的分块 (超过声明的 100 字节)
        let oversizedData = Data(repeating: 0x99, count: 200)
        let header = FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0)

        do {
            try await pipeline.handleIncomingChunk(header: header, chunkData: oversizedData)
            XCTFail("分块累积体积超出 declared fileSize 时必须抛错拦截")
        } catch {
            guard case EasySendError.fileSizeExceedsLimit = error else {
                XCTFail("预期抛出 fileSizeExceedsLimit，实际为: \(error)")
                return
            }
        }

        // 确认 .tmp 临时文件已被清理
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpFile.path))
    }

    /// 接收端完整性校验防御：未收全字节即收到 complete 帧，必须抛错并物理清理
    func testReceiver_IncompleteBytesOnComplete_CleansUpTempFile() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverIncomplete")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let sessionId = UUID()
        let messageId = UUID()
        let totalBytes: Int64 = 524_288 // 512KB

        let startPayload = FileTransferDTO.FileStartPayload(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: "dev-inc",
            senderName: "Dev",
            fileName: "part.bin",
            fileSize: totalBytes,
            isImage: false,
            totalChunks: 2
        )
        try await pipeline.handleIncomingStart(payload: startPayload)

        let tmpFile = receiverBase.appendingPathComponent("Temp/\(sessionId.uuidString).tmp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpFile.path))

        // 仅写入 256KB
        let chunk1 = Data(repeating: 0x33, count: 262_144)
        try await pipeline.handleIncomingChunk(
            header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0),
            chunkData: chunk1
        )

        // 提前收到完成帧
        do {
            _ = try await pipeline.handleIncomingComplete(
                payload: FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId)
            )
            XCTFail("字节数不足时 handleIncomingComplete 必须抛错拦截")
        } catch {
            guard case EasySendError.networkInterrupted = error else {
                XCTFail("预期抛出 networkInterrupted，实际为: \(error)")
                return
            }
        }

        // 验证清理
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpFile.path))
    }

    /// 接收端目录穿越攻击防御：senderDeviceId 包含 ../ 必须被安全清洗，锁死在 Media 目录之内
    func testReceiver_PathTraversalDefense_ConfinedToMediaDirectory() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverTraversal")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let sessionId = UUID()
        let messageId = UUID()
        let content = Data("safe content".utf8)

        let maliciousDeviceId = "../../var/root"
        let startPayload = FileTransferDTO.FileStartPayload(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: maliciousDeviceId,
            senderName: "Attacker",
            fileName: "exploit.txt",
            fileSize: Int64(content.count),
            isImage: false,
            totalChunks: 1
        )
        try await pipeline.handleIncomingStart(payload: startPayload)

        try await pipeline.handleIncomingChunk(
            header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0),
            chunkData: content
        )

        let relPath = try await pipeline.handleIncomingComplete(
            payload: FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId)
        )

        let mediaBase = receiverBase.appendingPathComponent("Media", isDirectory: true).standardizedFileURL
        let finalPath = receiverBase.appendingPathComponent(relPath).standardizedFileURL

        XCTAssertTrue(finalPath.path.hasPrefix(mediaBase.path), "落盘路径必须严格锁定在 Media 目录之下")
        XCTAssertFalse(finalPath.path.contains(".."))
    }

    /// 传输进度流订阅测试
    func testPipeline_ProgressStreamSubscription() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverStreamEvents")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let stream = await pipeline.makeProgressStream()
        let sessionId = UUID()
        let messageId = UUID()
        let fileSize: Int64 = Int64(FileTransferPipeline.chunkSize * 2)

        let collectorTask = Task<[TransferProgressEvent], Never> {
            var events: [TransferProgressEvent] = []
            for await event in stream {
                events.append(event)
                if case .completed = event {
                    break
                }
            }
            return events
        }

        try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
            sessionId: sessionId,
            messageId: messageId,
            senderDeviceId: "dev-event",
            senderName: "Tester",
            fileName: "test.pdf",
            fileSize: fileSize,
            isImage: false,
            totalChunks: 2
        ))

        let chunk1 = Data(repeating: 0x01, count: FileTransferPipeline.chunkSize)
        try await pipeline.handleIncomingChunk(
            header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0),
            chunkData: chunk1
        )

        let chunk2 = Data(repeating: 0x02, count: FileTransferPipeline.chunkSize)
        try await pipeline.handleIncomingChunk(
            header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 1),
            chunkData: chunk2
        )

        try await pipeline.handleIncomingComplete(
            payload: FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId)
        )

        let collected = await collectorTask.value
        XCTAssertGreaterThanOrEqual(collected.count, 4)

        guard case .started(let sId, let total) = collected[0] else {
            XCTFail("第 1 个事件应当为 started")
            return
        }
        XCTAssertEqual(sId, sessionId)
        XCTAssertEqual(total, fileSize)

        guard case .completed(let cId, let path) = collected.last else {
            XCTFail("最后 1 个事件应当为 completed")
            return
        }
        XCTAssertEqual(cId, sessionId)
        XCTAssertTrue(path.hasPrefix("Media/dev-event/"))
    }

    /// 发送端排队串行发送测试 (FIFO 互斥发送)
    func testPipeline_SerialEnqueueExecution() async throws {
        let senderBase = tempDir.appendingPathComponent("SenderSerialTest")
        let pipeline = FileTransferPipeline(baseDirectory: senderBase)

        let fileA = try createTestFile(named: "fileA.txt", size: FileTransferPipeline.chunkSize * 2)
        let fileB = try createTestFile(named: "fileB.txt", size: FileTransferPipeline.chunkSize * 2)

        let recorder = TestFrameRecorder()
        let msgA = UUID()
        let msgB = UUID()

        let taskA = Task {
            try await pipeline.enqueueSend(
                fileURL: fileA,
                messageId: msgA,
                to: "target",
                frameSender: { frame in
                    await recorder.record(messageId: msgA, type: frame.type)
                    try await Task.sleep(nanoseconds: 10_000_000) // 10ms
                }
            )
        }

        try await Task.sleep(nanoseconds: 2_000_000) // 2ms 确保 A 先排队

        let taskB = Task {
            try await pipeline.enqueueSend(
                fileURL: fileB,
                messageId: msgB,
                to: "target",
                frameSender: { frame in
                    await recorder.record(messageId: msgB, type: frame.type)
                }
            )
        }

        _ = try await (taskA.value, taskB.value)

        let frameLog = await recorder.frames
        let msgAFrames = frameLog.filter { $0.messageId == msgA }
        let msgBFrames = frameLog.filter { $0.messageId == msgB }

        XCTAssertEqual(msgAFrames.count, 4)
        XCTAssertEqual(msgBFrames.count, 4)

        let lastAIndex = frameLog.lastIndex(where: { $0.messageId == msgA })!
        let firstBIndex = frameLog.firstIndex(where: { $0.messageId == msgB })!
        XCTAssertLessThan(lastAIndex, firstBIndex, "A 的全部帧必须排在 B 之前，严禁交错")
    }

    /// 发送端推流网络异常时广播 .failed
    func testPipeline_SendNetworkFailureBroadcastsFailed() async throws {
        let senderBase = tempDir.appendingPathComponent("SenderNetFail")
        let pipeline = FileTransferPipeline(baseDirectory: senderBase)

        let testFile = try createTestFile(named: "net_fail.txt", size: 1024)
        let stream = await pipeline.makeProgressStream()

        struct FakeSocketError: LocalizedError {
            var errorDescription: String? { "Socket Connection Severed" }
        }

        let collectorTask = Task<[TransferProgressEvent], Never> {
            var events: [TransferProgressEvent] = []
            for await event in stream {
                events.append(event)
                if case .failed = event {
                    break
                }
            }
            return events
        }

        do {
            _ = try await pipeline.enqueueSend(
                fileURL: testFile,
                messageId: UUID(),
                to: "target",
                frameSender: { frame in
                    throw FakeSocketError()
                }
            )
            XCTFail("底层网络抛错应向外抛出")
        } catch {
            // 预期抛错
        }

        let events = await collectorTask.value
        let hasFailed = events.contains { event in
            if case .failed(_, let err) = event, err.contains("Socket Connection Severed") {
                return true
            }
            return false
        }
        XCTAssertTrue(hasFailed, "网络推流异常时必须广播 .failed")
    }

    /// 批量取消指定设备的会话
    func testPipeline_CancelIncomingTransfersByDeviceId() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverBatchCancel")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()

        try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
            sessionId: s1, messageId: UUID(), senderDeviceId: "device-X",
            senderName: "X", fileName: "x1.bin", fileSize: 1024, isImage: false, totalChunks: 1
        ))
        try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
            sessionId: s2, messageId: UUID(), senderDeviceId: "device-X",
            senderName: "X", fileName: "x2.bin", fileSize: 1024, isImage: false, totalChunks: 1
        ))
        try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
            sessionId: s3, messageId: UUID(), senderDeviceId: "device-Y",
            senderName: "Y", fileName: "y1.bin", fileSize: 1024, isImage: false, totalChunks: 1
        ))

        let tmp1 = receiverBase.appendingPathComponent("Temp/\(s1.uuidString).tmp")
        let tmp2 = receiverBase.appendingPathComponent("Temp/\(s2.uuidString).tmp")
        let tmp3 = receiverBase.appendingPathComponent("Temp/\(s3.uuidString).tmp")

        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp3.path))

        await pipeline.cancelIncomingTransfers(from: "device-X")

        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp1.path), "device-X 的会话 1 临时文件必须被物理擦除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp2.path), "device-X 的会话 2 临时文件必须被物理擦除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp3.path), "device-Y 的会话 3 临时文件必须完好保留")
    }

    // MARK: - 5. 原始文件名保留、重名自动编号与路径穿越清洗测试

    func testOriginalFileNamePreservation_UnicodeAndSpecialNames() async throws {
        let senderBase = tempDir.appendingPathComponent("SenderUnicode")
        let receiverBase = tempDir.appendingPathComponent("ReceiverUnicode")
        let sender = FileTransferPipeline(baseDirectory: senderBase, currentDeviceId: "sender-unicode", currentDeviceName: "Mac")
        let receiver = FileTransferPipeline(baseDirectory: receiverBase, currentDeviceId: "receiver-unicode", currentDeviceName: "iPhone")

        let names = ["季度报告 2026.pdf", "archive.tar.gz", "README"]
        for name in names {
            let src = try createTestFile(named: name, size: 1024)
            let expectedHash = try computeSHA256(for: src)
            _ = try await sender.enqueueSend(fileURL: src, messageId: UUID(), to: "receiver-unicode") { frame in
                try await receiver.handleIncomingFrame(frame)
            }
            let receivedURL = receiverBase.appendingPathComponent("Media/sender-unicode/\(name)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: receivedURL.path), "应保留原始文件名: \(name)")
            XCTAssertEqual(try computeSHA256(for: receivedURL), expectedHash)
        }
    }

    func testDuplicateFileName_AutoNumbersWithoutOverwriting() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverDup")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)

        let payloads = [
            Data("first-version-content".utf8),
            Data("second-version-content-longer".utf8),
            Data("third-version-payload".utf8)
        ]

        var savedRelPaths: [String] = []
        for data in payloads {
            let sessionId = UUID()
            let messageId = UUID()
            try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
                sessionId: sessionId,
                messageId: messageId,
                senderDeviceId: "dev-dup",
                senderName: "Sender",
                fileName: "report.pdf",
                fileSize: Int64(data.count),
                isImage: false,
                totalChunks: 1
            ))
            try await pipeline.handleIncomingChunk(
                header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0),
                chunkData: data
            )
            let relPath = try await pipeline.handleIncomingComplete(
                payload: FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId)
            )
            savedRelPaths.append(relPath)
        }

        XCTAssertEqual(savedRelPaths, [
            "Media/dev-dup/report.pdf",
            "Media/dev-dup/report (1).pdf",
            "Media/dev-dup/report (2).pdf"
        ])

        for (relPath, expectedData) in zip(savedRelPaths, payloads) {
            let fileURL = receiverBase.appendingPathComponent(relPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
            XCTAssertEqual(try Data(contentsOf: fileURL), expectedData, "重名自动编号后先前文件严禁被覆盖")
        }
    }

    func testMaliciousFileName_PathTraversalSanitized() async throws {
        let receiverBase = tempDir.appendingPathComponent("ReceiverMaliciousName")
        let pipeline = FileTransferPipeline(baseDirectory: receiverBase)
        let mediaBase = receiverBase.appendingPathComponent("Media/dev-mal", isDirectory: true).standardizedFileURL

        let maliciousNames = ["../../etc/passwd", "..\\..\\evil.sh"]
        for badName in maliciousNames {
            let sessionId = UUID()
            let messageId = UUID()
            let data = Data("benign".utf8)
            try await pipeline.handleIncomingStart(payload: FileTransferDTO.FileStartPayload(
                sessionId: sessionId,
                messageId: messageId,
                senderDeviceId: "dev-mal",
                senderName: "Attacker",
                fileName: badName,
                fileSize: Int64(data.count),
                isImage: false,
                totalChunks: 1
            ))
            try await pipeline.handleIncomingChunk(
                header: FileTransferDTO.ChunkHeader(sessionId: sessionId, chunkIndex: 0),
                chunkData: data
            )
            let relPath = try await pipeline.handleIncomingComplete(
                payload: FileTransferDTO.FileCompletePayload(sessionId: sessionId, messageId: messageId)
            )
            let finalURL = receiverBase.appendingPathComponent(relPath).standardizedFileURL
            XCTAssertTrue(finalURL.path.hasPrefix(mediaBase.path + "/"), "恶意文件名必须锁死在设备媒体目录下: \(relPath)")
            XCTAssertFalse(finalURL.path.contains(".."))
        }

        let sanitizedDot = ChunkWriter.sanitizeFileName("..", fallbackId: UUID())
        XCTAssertTrue(sanitizedDot.hasPrefix("file_"))
        let sanitizedEmpty = ChunkWriter.sanitizeFileName("   ", fallbackId: UUID())
        XCTAssertTrue(sanitizedEmpty.hasPrefix("file_"))
        let longName = String(repeating: "中", count: 120) + ".pdf"
        let sanitizedLong = ChunkWriter.sanitizeFileName(longName, fallbackId: UUID())
        XCTAssertTrue(sanitizedLong.hasSuffix(".pdf"))
        XCTAssertLessThanOrEqual(sanitizedLong.utf8.count, 240)
    }

    func testProgressBroadcastIsThrottledWhileDeliveringFinalProgress() async throws {
        let senderBase = tempDir.appendingPathComponent("SenderThrottle")
        let receiverBase = tempDir.appendingPathComponent("ReceiverThrottle")

        let sender = FileTransferPipeline(
            baseDirectory: senderBase,
            currentDeviceId: "sender-throttle",
            currentDeviceName: "Sender Mac"
        )
        let receiver = FileTransferPipeline(
            baseDirectory: receiverBase,
            currentDeviceId: "receiver-throttle",
            currentDeviceName: "Receiver Mac"
        )

        let fileSize = 5 * 1024 * 1024 // 20 chunks of 256KB
        let testFile = try createTestFile(named: "throttle_5mb.bin", size: fileSize)
        let messageId = UUID()

        actor ProgressRecorder {
            var senderProgressBytes: [Int64] = []
            var receiverProgressBytes: [Int64] = []
            var receiverCompleted = false

            func recordSender(_ bytes: Int64) { senderProgressBytes.append(bytes) }
            func recordReceiver(_ bytes: Int64) { receiverProgressBytes.append(bytes) }
            func markReceiverCompleted() { receiverCompleted = true }
        }

        let recorder = ProgressRecorder()
        await sender.addObserver { event in
            if case .progress(_, let bytes, _) = event {
                Task { await recorder.recordSender(bytes) }
            }
        }
        await receiver.addObserver { event in
            switch event {
            case .progress(_, let bytes, _):
                Task { await recorder.recordReceiver(bytes) }
            case .completed:
                Task { await recorder.markReceiverCompleted() }
            default:
                break
            }
        }

        _ = try await sender.enqueueSend(
            fileURL: testFile,
            messageId: messageId,
            to: "receiver-throttle",
            frameSender: { frame in
                try await receiver.handleIncomingFrame(frame)
            }
        )

        try await Task.sleep(nanoseconds: 50_000_000)

        let senderEvents = await recorder.senderProgressBytes
        let receiverEvents = await recorder.receiverProgressBytes
        let receiverDone = await recorder.receiverCompleted

        XCTAssertTrue(receiverDone, "接收端应完成文件落盘并广播 .completed")
        XCTAssertTrue(senderEvents.contains(Int64(fileSize)), "发送端节流后仍必须包含 100% 终态进度")
        XCTAssertTrue(receiverEvents.contains(Int64(fileSize)), "接收端节流后仍必须包含 100% 终态进度")
        XCTAssertLessThan(senderEvents.count, 20, "发送端 20 个分块经 80ms 节流后应远小于 20 次进度广播")
        XCTAssertLessThan(receiverEvents.count, 20, "接收端 20 个分块经 80ms 节流后应远小于 20 次进度广播")
    }
}
