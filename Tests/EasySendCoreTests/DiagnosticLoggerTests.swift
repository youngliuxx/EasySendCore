import XCTest
import Network
@testable import EasySendCore

final class DiagnosticLoggerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticLoggerTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testDefaultMaxTotalBytesIsFiveMegabytes() {
        XCTAssertEqual(DiagnosticLogger.defaultMaxTotalBytes, 5 * 1024 * 1024)
    }

    func testTwoSegmentRotationEnforcesHardCapAndPreservesLatestEntries() async throws {
        let maxCap: Int64 = 4096 // 2048 per segment
        let logger = DiagnosticLogger(
            logsDirectoryURL: tempDir,
            maxTotalBytes: maxCap,
            mirrorToOSLog: false
        )

        // 写入远超 4KB 的日志（约 20KB+）
        for i in 0..<250 {
            logger.info(
                category: .transfer,
                event: "test.entry",
                fields: [
                    ("seq", "\(i)"),
                    ("payload", String(repeating: "A", count: 40))
                ]
            )
            if i % 25 == 0 {
                await logger.flush()
                let midStats = await logger.stats()
                XCTAssertLessThanOrEqual(midStats.totalBytes, maxCap, "总大小在任意时刻不得超过硬上限")
            }
        }

        await logger.flush()
        let finalStats = await logger.stats()
        XCTAssertLessThanOrEqual(finalStats.totalBytes, maxCap)
        XCTAssertGreaterThan(finalStats.previousBytes, 0, "触发滚动后应保留上一片日志")
        XCTAssertGreaterThan(finalStats.currentBytes, 0, "当前片日志应包含最新内容")

        let recent = await logger.readRecentLines(maxLines: 5)
        XCTAssertTrue(recent.last?.contains("seq=249") == true, "应完整保留最新一条日志")
    }

    func testOversizedSingleEntryIsTruncatedSafely() async throws {
        let logger = DiagnosticLogger(
            logsDirectoryURL: tempDir,
            maxTotalBytes: 64 * 1024,
            mirrorToOSLog: false
        )

        let hugeValue = String(repeating: "测", count: 10_000) // ~30KB UTF-8
        logger.warning(
            category: .connection,
            event: "test.huge",
            fields: [("blob", hugeValue)]
        )
        await logger.flush()

        let curSize = try FileManager.default.attributesOfItem(atPath: logger.currentLogURL.path)[.size] as? Int64 ?? 0
        XCTAssertLessThanOrEqual(curSize, Int64(DiagnosticLogger.maxSingleEntryBytes))

        let lines = await logger.readRecentLines(maxLines: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasSuffix("...[truncated]"))
    }

    func testConcurrentWritesProduceValidLinesWithinCap() async throws {
        let maxCap: Int64 = 16 * 1024
        let logger = DiagnosticLogger(
            logsDirectoryURL: tempDir,
            maxTotalBytes: maxCap,
            mirrorToOSLog: false
        )

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<300 {
                group.addTask {
                    logger.info(
                        category: .interaction,
                        event: "ui.concurrent_tap",
                        fields: [("idx", "\(i)"), ("msg", "hello world=\(i)")]
                    )
                }
            }
        }

        await logger.flush()
        let stats = await logger.stats()
        XCTAssertLessThanOrEqual(stats.totalBytes, maxCap)

        let lines = await logger.readRecentLines(maxLines: 500)
        XCTAssertFalse(lines.isEmpty)
        for line in lines {
            XCTAssertTrue(line.contains("[UI] [ui.concurrent_tap]"), "不应出现撕裂行: \(line)")
        }
    }

    func testExportMergedLogIncludesHeaderAndChronologicalOrder() async throws {
        let maxCap: Int64 = 4096
        let logger = DiagnosticLogger(
            logsDirectoryURL: tempDir,
            maxTotalBytes: maxCap,
            mirrorToOSLog: false
        )

        for i in 0..<80 {
            logger.info(
                category: .network,
                event: "net.seq",
                fields: [("idx", "\(i)"), ("pad", String(repeating: "B", count: 32))]
            )
        }
        await logger.flush()

        let exportURL = try await logger.exportMergedLog(headerInfo: [
            "appVersion": "1.2.3",
            "activeConnections": "peer1->wifi_infra(en0)"
        ])
        defer { try? FileManager.default.removeItem(at: exportURL) }

        let content = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(content.contains("=== EasySend Diagnostic Log ==="))
        XCTAssertTrue(content.contains("appVersion: 1.2.3"))
        XCTAssertTrue(content.contains("activeConnections: peer1->wifi_infra(en0)"))

        let idxLines = content.split(whereSeparator: \.isNewline).filter { $0.contains("[net.seq]") }
        XCTAssertGreaterThan(idxLines.count, 5)
        let parsedIndices: [Int] = idxLines.compactMap { line in
            guard let range = line.range(of: "idx=") else { return nil }
            let rest = line[range.upperBound...].prefix(while: { $0.isNumber })
            return Int(rest)
        }
        XCTAssertEqual(parsedIndices, parsedIndices.sorted(), "导出文件应按时间升序拼接 previous + current")
    }

    func testClearAllResetsUsageToZero() async throws {
        let logger = DiagnosticLogger(
            logsDirectoryURL: tempDir,
            maxTotalBytes: 8192,
            mirrorToOSLog: false
        )
        for i in 0..<20 {
            logger.info(category: .discovery, event: "disc.test", fields: [("i", "\(i)")])
        }
        await logger.flush()
        let before = await logger.stats()
        XCTAssertGreaterThan(before.totalBytes, 0)

        await logger.clearAll()
        let after = await logger.stats()
        XCTAssertEqual(after.totalBytes, 0)
        XCTAssertEqual(after.currentBytes, 0)
        XCTAssertEqual(after.previousBytes, 0)
    }

    func testNetworkMediumClassification() {
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "awdl0", interfaceType: .wifi), .awdlP2P)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "llw0", interfaceType: .wifi), .awdlP2P)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "en0", interfaceType: .wifi), .wifiInfra)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "en5", interfaceType: .wiredEthernet), .wiredEthernet)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "utun4", interfaceType: .other), .vpnTunnel)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "ipsec0", interfaceType: .other), .vpnTunnel)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "bt0", interfaceType: .other), .bluetoothOrOther)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "other0", interfaceType: .other, isConstrained: true), .bluetoothOrOther)
        XCTAssertEqual(NetworkDiagnostics.classify(interfaceName: "lo0", interfaceType: .loopback), .loopback)
    }
}
