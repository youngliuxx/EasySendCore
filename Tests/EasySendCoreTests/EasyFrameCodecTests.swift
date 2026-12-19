import XCTest
@testable import EasySendCore

final class EasyFrameCodecTests: XCTestCase {

    // MARK: - 1. 正常流测试 (Normal Streams)

    /// 正常流：完整打包一个 Frame 并解码，字节与 Payload 完全一致
    func testNormalStreamPreflightFrame() throws {
        let sampleJSON = """
        {"fileName":"report_2026.pdf","fileSize":10485760,"sha256":"abcdef1234567890"}
        """
        let payloadData = Data(sampleJSON.utf8)
        let frame = EasyFrame(type: .fileTransferPreflight, payload: payloadData)

        let encodedData = frame.encode()

        // 验证 12 字节二进制头部格式规范
        XCTAssertEqual(encodedData.count, EasyFrame.headerLength + payloadData.count)

        // 校验 Magic 4 字节: 0x45, 0x53, 0x4E, 0x44 ("ESND")
        XCTAssertEqual(Array(encodedData.prefix(4)), [0x45, 0x53, 0x4E, 0x44])
        // 校验 Version 1 字节: 0x02
        XCTAssertEqual(encodedData[encodedData.startIndex + 4], 0x02)
        // 校验 FrameType 1 字节: 0x01 (fileTransferPreflight)
        XCTAssertEqual(encodedData[encodedData.startIndex + 5], EasyFrame.FrameType.fileTransferPreflight.rawValue)

        // 解码验证
        var buffer = encodedData
        let decoded = try EasyFrame.decode(from: &buffer)

        XCTAssertNotNil(decoded, "正常帧应成功解码")
        XCTAssertEqual(decoded?.version, 0x02)
        XCTAssertEqual(decoded?.type, .fileTransferPreflight)
        XCTAssertEqual(decoded?.payload, payloadData)
        XCTAssertEqual(decoded?.reserved, 0)
        XCTAssertTrue(buffer.isEmpty, "解码完成后缓冲区内应无残留字节")
    }

    /// 正常流：256KB 大分块二进制载荷无损封包与解包 (遵循 ADR-05 传输规范)
    func testNormalStreamFileChunk256KB() throws {
        let chunkSize = 256 * 1024 // 256 KB
        var randomBytes = [UInt8](repeating: 0, count: chunkSize)
        for i in 0..<chunkSize {
            randomBytes[i] = UInt8(i & 0xFF)
        }
        let chunkPayload = Data(randomBytes)
        let frame = EasyFrame(type: .fileChunk, payload: chunkPayload)

        let encoded = EasyFrameCodec.encode(frame)
        XCTAssertEqual(encoded.count, EasyFrame.headerLength + chunkSize)

        var streamBuffer = encoded
        let decoded = try EasyFrameCodec.decode(from: &streamBuffer)

        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.type, .fileChunk)
        XCTAssertEqual(decoded?.payload.count, chunkSize)
        XCTAssertEqual(decoded?.payload, chunkPayload)
        XCTAssertTrue(streamBuffer.isEmpty)
    }

    /// 正常流：心跳与空负载帧编码长度严格为 12 字节且解码成功
    func testNormalStreamEmptyPayloadHeartbeat() throws {
        let heartbeatFrame = EasyFrame(type: .heartbeat)
        let encoded = heartbeatFrame.encode()

        XCTAssertEqual(encoded.count, EasyFrame.headerLength, "零载荷帧总长度应严格等于帧头长度 12 字节")

        var buffer = encoded
        let decoded = try EasyFrame.decode(from: &buffer)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.type, .heartbeat)
        XCTAssertTrue(decoded?.payload.isEmpty ?? false)
        XCTAssertTrue(buffer.isEmpty)
    }

    /// 正常流：遍历所有 FrameType 枚举值，往返编解码均保持准确无误
    func testNormalStreamAllFrameTypesRoundTrip() throws {
        for frameType in EasyFrame.FrameType.allCases {
            let testPayload = Data("TestPayload_\(frameType.rawValue)".utf8)
            let frame = EasyFrame(type: frameType, payload: testPayload)

            let encoded = EasyFrameCodec.encode(frame)
            var buffer = encoded
            let decoded = try EasyFrameCodec.decode(from: &buffer)

            XCTAssertNotNil(decoded, "FrameType \(frameType) 编解码往返失败")
            XCTAssertEqual(decoded?.type, frameType)
            XCTAssertEqual(decoded?.payload, testPayload)
            XCTAssertTrue(buffer.isEmpty)
        }
    }

    // MARK: - 2. 异常边界 1 测试 (Abnormal Boundary 1: Illegal Packets)

    /// 异常边界 1：非 ESND 开头的非法报文直接抛出错误并丢弃
    func testAbnormalBoundary1_NonESNDThrowsAndDiscards() {
        // 构造非 ESND 开头的非法二进制报文
        var illegalBuffer = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])

        XCTAssertThrowsError(try EasyFrameCodec.decode(from: &illegalBuffer)) { error in
            guard let frameError = error as? EasyFrameError else {
                XCTFail("应抛出 EasyFrameError 类型错误，实际为: \(error)")
                return
            }
            if case .invalidMagicHeader(let actual) = frameError {
                XCTAssertEqual(actual, [0x00, 0x01, 0x02, 0x03], "抛出的错误应携带实际非法前缀字节")
            } else {
                XCTFail("应抛出 invalidMagicHeader，实际为: \(frameError)")
            }
        }

        // 验证非法报文字节已被直接丢弃
        XCTAssertTrue(illegalBuffer.isEmpty, "非 ESND 非法报文必须直接被丢弃并清空缓冲区")
    }

    /// 异常边界 1：流式状态机在收到非法数据后抛错并丢弃，且能够成功自愈解码后续的合法帧
    func testAbnormalBoundary1_CodecStateMachineDiscardAndRecovery() throws {
        let codec = EasyFrameCodec()

        // 1. 喂入非法报文
        let badData = Data("INVALID_MAGIC_HEADER_STREAM_DATA".utf8)
        codec.feed(badData)

        XCTAssertThrowsError(try codec.nextFrame()) { error in
            guard let frameError = error as? EasyFrameError else {
                XCTFail("应为 EasyFrameError")
                return
            }
            if case .invalidMagicHeader = frameError {
                // 预期通过
            } else {
                XCTFail("预期抛出 invalidMagicHeader")
            }
        }
        XCTAssertEqual(codec.bufferedBytesCount, 0, "状态机在非法报文抛错后应完全丢弃该脏数据")
        XCTAssertEqual(codec.state, .waitingForHeader)

        // 2. 随后喂入合法帧，验证解码器未死锁且成功恢复工作
        let validPayload = Data("Recovered Valid Payload".utf8)
        let validFrame = EasyFrame(type: .crdtSyncDelta, payload: validPayload)
        codec.feed(validFrame.encode())

        let recoveredFrame = try codec.nextFrame()
        XCTAssertNotNil(recoveredFrame, "流式解码器在抛错丢弃后应具备自愈能力，能成功解析下一合法帧")
        XCTAssertEqual(recoveredFrame?.type, .crdtSyncDelta)
        XCTAssertEqual(recoveredFrame?.payload, validPayload)
        XCTAssertEqual(codec.bufferedBytesCount, 0)
    }

    /// 异常边界 1：协议版本号不匹配时抛出 unsupportedVersion 错误并丢弃对应帧头
    func testAbnormalBoundary1_UnsupportedVersionThrows() {
        var invalidVersionData = Data()
        invalidVersionData.append(contentsOf: EasyFrame.magicHeader) // ESND
        invalidVersionData.append(0x99) // 错误的 Version (0x99 != 0x02)
        invalidVersionData.append(EasyFrame.FrameType.heartbeat.rawValue)
        invalidVersionData.append(contentsOf: [0x00, 0x00]) // Reserved
        invalidVersionData.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // PayloadLength 0

        XCTAssertThrowsError(try EasyFrameCodec.decode(from: &invalidVersionData)) { error in
            guard let frameError = error as? EasyFrameError else {
                XCTFail("预期 EasyFrameError")
                return
            }
            if case .unsupportedVersion(let actual, let expected) = frameError {
                XCTAssertEqual(actual, 0x99)
                XCTAssertEqual(expected, 0x02)
            } else {
                XCTFail("预期 unsupportedVersion 错误")
            }
        }
        XCTAssertTrue(invalidVersionData.isEmpty, "异常帧头应被消费丢弃")
    }

    /// 异常边界 1：Payload 声明尺寸超过 maxPayloadSize 时抛出 payloadTooLarge 防御 OOM
    func testAbnormalBoundary1_PayloadTooLargeDefense() {
        var oversizedData = Data()
        oversizedData.append(contentsOf: EasyFrame.magicHeader)
        oversizedData.append(EasyFrame.currentVersion)
        oversizedData.append(EasyFrame.FrameType.fileChunk.rawValue)
        oversizedData.append(contentsOf: [0x00, 0x00])
        // 声明 PayloadLength = 100 MB (超过限制 64 MB)
        var oversizedLength: UInt32 = (100 * 1024 * 1024).bigEndian
        withUnsafeBytes(of: &oversizedLength) { oversizedData.append(contentsOf: $0) }

        XCTAssertThrowsError(try EasyFrameCodec.decode(from: &oversizedData, maxPayloadSize: 64 * 1024 * 1024)) { error in
            guard let frameError = error as? EasyFrameError else {
                XCTFail("预期 EasyFrameError")
                return
            }
            if case .payloadTooLarge(let size, let max) = frameError {
                XCTAssertEqual(size, 100 * 1024 * 1024)
                XCTAssertEqual(max, 64 * 1024 * 1024)
            } else {
                XCTFail("预期 payloadTooLarge 错误")
            }
        }
    }

    // MARK: - 3. 异常边界 2 测试 (Abnormal Boundary 2: 3-Slice Partial Packet Stream)

    /// 异常边界 2：切片为 3 段的半包流连续送入，解码器准确在最后一个字节送达时完成拼装
    func testAbnormalBoundary2_ThreeSlicePartialPacketStream() throws {
        let payloadString = "A crucial CRDT operation delta chunk with exact payload bytes!"
        let originalPayload = Data(payloadString.utf8)
        let originalFrame = EasyFrame(type: .crdtSyncDelta, payload: originalPayload)
        let fullEncodedData = EasyFrameCodec.encode(originalFrame)

        // 确保总长度大于 12 字节帧头
        XCTAssertTrue(fullEncodedData.count > EasyFrame.headerLength)
        let totalCount = fullEncodedData.count

        // 将完整帧切分为 3 段流式数据:
        // slice1: 前 6 字节 (不足 12 字节帧头，处于 waitingForHeader)
        // slice2: 第 6 到第 24 字节 (已包含完整帧头，但 Payload 尚未完整到达，处于 waitingForPayload)
        // slice3: 第 24 字节到最后 1 字节 (剩余全部 Payload)
        let slice1 = fullEncodedData.subdata(in: 0..<6)
        let slice2 = fullEncodedData.subdata(in: 6..<24)
        let slice3 = fullEncodedData.subdata(in: 24..<totalCount)

        let codec = EasyFrameCodec()

        // --- 第 1 段送入 (半包：不足帧头) ---
        codec.feed(slice1)
        let result1 = try codec.nextFrame()
        XCTAssertNil(result1, "不足 12 字节帧头时，解码器必须返回 nil 等待后续数据")
        XCTAssertEqual(codec.state, .waitingForHeader, "当前状态应维持 waitingForHeader")
        XCTAssertEqual(codec.bufferedBytesCount, 6)

        // --- 第 2 段送入 (半包：帧头已满足，但载荷未到齐) ---
        codec.feed(slice2)
        let result2 = try codec.nextFrame()
        XCTAssertNil(result2, "载荷未完整接收时，解码器必须返回 nil")
        if case .waitingForPayload(let expectedType, let expectedLength, let ver, _) = codec.state {
            XCTAssertEqual(expectedType, .crdtSyncDelta)
            XCTAssertEqual(expectedLength, originalPayload.count)
            XCTAssertEqual(ver, 0x02)
        } else {
            XCTFail("解码器状态机应迁移至 waitingForPayload，当前为: \(codec.state)")
        }

        // --- 第 3 段细化切分：送入除最后 1 个字节外的所有数据 ---
        let allExceptLastByte = slice3.dropLast()
        let lastSingleByte = slice3.suffix(1)

        codec.feed(allExceptLastByte)
        let resultBeforeLastByte = try codec.nextFrame()
        XCTAssertNil(resultBeforeLastByte, "差 1 个字节未到达时依然不能拼装完成，必须返回 nil")

        // --- 送入最后 1 个字节 ---
        codec.feed(lastSingleByte)
        let finalDecodedFrame = try codec.nextFrame()

        // 准确在最后一个字节送达时完成拼装！
        XCTAssertNotNil(finalDecodedFrame, "准确在最后一个字节送达时完成拼装并成功解码")
        XCTAssertEqual(finalDecodedFrame?.type, .crdtSyncDelta)
        XCTAssertEqual(finalDecodedFrame?.version, 0x02)
        XCTAssertEqual(finalDecodedFrame?.payload, originalPayload)

        // 校验拼装消费后状态机重置
        XCTAssertEqual(codec.bufferedBytesCount, 0, "成功拼装解码后内部缓冲区应归零")
        XCTAssertEqual(codec.state, .waitingForHeader, "成功拼装解码后状态机应重置为 waitingForHeader")
    }

    /// 异常边界 2 (极限单字节流)：每次仅喂入 1 字节，精确在最后一个字节送达时完成解码
    func testAbnormalBoundary2_ByteByByteStreamDecoding() throws {
        let payload = Data("Precision Byte By Byte Streaming Verification".utf8)
        let frame = EasyFrame(type: .fileTransferAck, payload: payload)
        let encoded = frame.encode()

        let codec = EasyFrameCodec()
        let totalBytes = encoded.count

        for (index, byte) in encoded.enumerated() {
            codec.feed(Data([byte]))
            let result = try codec.nextFrame()

            if index < totalBytes - 1 {
                XCTAssertNil(result, "在第 \(index + 1)/\(totalBytes) 字节送达时不能返回帧，应继续等待")
            } else {
                XCTAssertNotNil(result, "在最后一个字节 (第 \(totalBytes) 字节) 送达时必须立即完成解码")
                XCTAssertEqual(result?.type, .fileTransferAck)
                XCTAssertEqual(result?.payload, payload)
            }
        }

        XCTAssertEqual(codec.bufferedBytesCount, 0)
        XCTAssertEqual(codec.state, .waitingForHeader)
    }

    /// 异常边界综合：脏数据混在合法帧前缀时，自动丢弃脏数据并精准对齐解码
    func testAbnormalBoundary_JunkPrefixResyncStream() throws {
        let validPayload = Data("Valid payload after junk".utf8)
        let validFrame = EasyFrame(type: .pairingResponse, payload: validPayload)
        let validData = validFrame.encode()

        var mixedData = Data("RANDOM_CORRUPTED_GARBAGE_NOISE".utf8)
        mixedData.append(validData)

        let codec = EasyFrameCodec()
        codec.feed(mixedData)

        // 首次调用触发 invalidMagicHeader，丢弃垃圾数据并对齐到 ESND
        XCTAssertThrowsError(try codec.nextFrame()) { error in
            guard let frameError = error as? EasyFrameError else {
                XCTFail("预期 EasyFrameError")
                return
            }
            if case .invalidMagicHeader = frameError {
                // 预期命中
            } else {
                XCTFail("预期 invalidMagicHeader")
            }
        }

        // 再次调用，此时流已自动对齐到合法帧
        let recovered = try codec.nextFrame()
        XCTAssertNotNil(recovered, "对齐后应成功解码出合法帧")
        XCTAssertEqual(recovered?.type, .pairingResponse)
        XCTAssertEqual(recovered?.payload, validPayload)
        XCTAssertEqual(codec.bufferedBytesCount, 0)
    }

    // MARK: - 4. 粘包流测试 (Sticky Packets)

    /// 粘包流：多个连续帧拼在一个缓冲区内连续送入，解码器能逐帧精准提取
    func testStickyPacketsStreamDecoding() throws {
        let frame1 = EasyFrame(type: .pairingRequest, payload: Data("DevicePairingSecret_123".utf8))
        let frame2 = EasyFrame(type: .fileChunk, payload: Data("FileChunkBytes_Segment_42".utf8))
        let frame3 = EasyFrame(type: .heartbeat)

        var stickyBuffer = Data()
        stickyBuffer.append(frame1.encode())
        stickyBuffer.append(frame2.encode())
        stickyBuffer.append(frame3.encode())

        let codec = EasyFrameCodec()
        codec.feed(stickyBuffer)

        // 第 1 帧
        let decoded1 = try codec.nextFrame()
        XCTAssertNotNil(decoded1)
        XCTAssertEqual(decoded1?.type, .pairingRequest)
        XCTAssertEqual(decoded1?.payload, frame1.payload)

        // 第 2 帧
        let decoded2 = try codec.nextFrame()
        XCTAssertNotNil(decoded2)
        XCTAssertEqual(decoded2?.type, .fileChunk)
        XCTAssertEqual(decoded2?.payload, frame2.payload)

        // 第 3 帧
        let decoded3 = try codec.nextFrame()
        XCTAssertNotNil(decoded3)
        XCTAssertEqual(decoded3?.type, .heartbeat)
        XCTAssertTrue(decoded3?.payload.isEmpty ?? false)

        // 第 4 次尝试：缓冲区已无剩余帧
        let decoded4 = try codec.nextFrame()
        XCTAssertNil(decoded4)
        XCTAssertEqual(codec.bufferedBytesCount, 0)
    }

    /// decodeAll 便捷方法批量提取粘包
    func testDecodeAllConvenience() throws {
        let frameA = EasyFrame(type: .ping, payload: Data([0x01, 0x02]))
        let frameB = EasyFrame(type: .pong, payload: Data([0x03, 0x04]))

        var sticky = Data()
        sticky.append(frameA.encode())
        sticky.append(frameB.encode())

        let frames = try EasyFrameCodec.decodeAll(from: &sticky)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].type, .ping)
        XCTAssertEqual(frames[1].type, .pong)
        XCTAssertTrue(sticky.isEmpty)
    }
}
