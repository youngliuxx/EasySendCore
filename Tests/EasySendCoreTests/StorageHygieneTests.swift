import XCTest
@testable import EasySendCore

@MainActor
final class StorageHygieneTests: XCTestCase {

    private var tempDirectory: URL!
    private var mockUserDefaults: UserDefaults!
    private var mockClipboard: InMemoryClipboardProvider!
    private var hygieneManager: StorageHygieneManager!

    override func setUp() async throws {
        try await super.setUp()

        // 为每个用例创建隔离的临时测试目录
        let uniqueName = "EasySendTest_\(UUID().uuidString)"
        tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(uniqueName, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let suiteName = "com.easysend.tests.\(UUID().uuidString)"
        mockUserDefaults = UserDefaults(suiteName: suiteName)!
        mockClipboard = InMemoryClipboardProvider()

        hygieneManager = StorageHygieneManager(
            baseDirectory: tempDirectory,
            softLimitBytes: StorageHygieneManager.softLimitBytes, // 2,147,483,648 字节 (2.0GB)
            targetWatermarkBytes: StorageHygieneManager.targetWatermarkBytes, // 1,932,735,283 字节 (1.8GB)
            userDefaults: mockUserDefaults,
            clipboardProvider: mockClipboard,
            fileManager: .default
        )
    }

    override func tearDown() async throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        mockUserDefaults = nil
        mockClipboard = nil
        hygieneManager = nil
        try await super.tearDown()
    }

    // MARK: - 1. 正常流：清空媒体缓存，沙盒缓存体积归零，历史消息记录仍完好可查且标记为 .evicted

    func testNormalStream_ClearMediaCache_ResetsVolumeToZero_AndEvictsMessageStatus() throws {
        // 1. 准备初始状态：注入若干包含图片与大文件的历史消息
        let file1Size: Int64 = 10 * 1024 * 1024 // 10MB
        let file2Size: Int64 = 25 * 1024 * 1024 // 25MB

        let (url1, msg1) = try hygieneManager.injectSimulatedMediaFile(
            name: "design_draft.sketch",
            sizeBytes: file1Size,
            lastAccessDate: Date().addingTimeInterval(-3600),
            subfolder: "peer-01",
            payloadType: .file
        )

        let (url2, msg2) = try hygieneManager.injectSimulatedMediaFile(
            name: "photo_sample.heic",
            sizeBytes: file2Size,
            lastAccessDate: Date().addingTimeInterval(-1800),
            subfolder: "peer-02",
            payloadType: .image
        )

        // 另外插入一条纯文本消息 (无附件)
        let textMsg = ChatMessage(
            id: UUID(),
            peerDeviceId: "peer-01",
            direction: .incoming,
            payloadType: .text,
            textContent: "请查收以上设计稿与照片",
            fileSize: 0,
            transferStatus: .success
        )
        hygieneManager.registerMessage(textMsg)

        // 确认初始物理文件存在且缓存体积统计正确 (35.0 MB)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path))
        XCTAssertEqual(hygieneManager.currentCacheSizeBytes, file1Size + file2Size)
        XCTAssertEqual(hygieneManager.formattedCacheSize, "35.0 MB")

        // 2. 执行一键清空媒体缓存
        let freedBytes = hygieneManager.clearMediaCache()
        XCTAssertEqual(freedBytes, file1Size + file2Size, "释放字节数应等于清空前的缓存总体积")

        // 3. 断言：物理删除缓存文件原件
        XCTAssertFalse(FileManager.default.fileExists(atPath: url1.path), "清空后文件原件必须从磁盘物理删除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url2.path), "清空后图片原件必须从磁盘物理删除")

        // 4. 断言：沙盒缓存体积精确归零
        XCTAssertEqual(hygieneManager.currentCacheSizeBytes, 0, "清空后缓存总体积必须精确归零")
        XCTAssertEqual(hygieneManager.formattedCacheSize, "0.0 MB", "清空后格式化展示文案必须为 0.0 MB")
        XCTAssertEqual(hygieneManager.formattedCacheUsageWithLimit, "0.0 MB / 软上限 2.0 GB")

        // 5. 断言：历史消息记录元数据仍完好可查，状态标记为 .evicted
        let updatedMsg1 = hygieneManager.message(for: msg1.id)
        XCTAssertNotNil(updatedMsg1, "消息元数据必须永久留存，不可随文件删除")
        XCTAssertEqual(updatedMsg1?.transferStatus, .evicted, "被清理的文件消息状态必须更新为 .evicted")
        XCTAssertEqual(updatedMsg1?.fileName, "design_draft.sketch", "文件名元数据完整保留")
        XCTAssertEqual(updatedMsg1?.fileSize, file1Size, "文件体积元数据完整保留")

        let updatedMsg2 = hygieneManager.message(for: msg2.id)
        XCTAssertNotNil(updatedMsg2)
        XCTAssertEqual(updatedMsg2?.transferStatus, .evicted, "被清理的图片消息状态必须更新为 .evicted")
        XCTAssertEqual(updatedMsg2?.fileName, "photo_sample.heic")

        // 纯文本消息不受清空影响
        let updatedTextMsg = hygieneManager.message(for: textMsg.id)
        XCTAssertNotNil(updatedTextMsg)
        XCTAssertEqual(updatedTextMsg?.transferStatus, .success)
        XCTAssertEqual(updatedTextMsg?.textContent, "请查收以上设计稿与照片")
    }

    // MARK: - 2. LRU 淘汰：模拟注入超出 2.0GB 的文件，触发淘汰至 1.8GB

    func testLRUEviction_Exceeding2GB_EvictsOldestFilesTo1_8GBWatermark() throws {
        // 软上限: 2.0GB = 2,147,483,648 字节
        // 回退水位线: 1.8GB = 1,932,735,283 字节
        // 模拟注入 3 个大文件：
        //   - file1: 500MB (524,288,000 字节), 最早访问 (3天前)
        //   - file2: 800MB (838,860,800 字节), 次早访问 (2天前)
        //   - file3: 900MB (943,718,400 字节), 最近访问 (1小时前)
        // 总计: 500MB + 800MB + 900MB = 2,200MB (2,306,867,200 字节) > 2,147,483,648 字节 (2.0GB)
        let file1Bytes: Int64 = 524_288_000 // 500MB
        let file2Bytes: Int64 = 838_860_800 // 800MB
        let file3Bytes: Int64 = 943_718_400 // 900MB
        let totalBytes = file1Bytes + file2Bytes + file3Bytes

        let now = Date()
        let (url1, msg1) = try hygieneManager.injectSimulatedMediaFile(
            name: "old_archive_500mb.zip",
            sizeBytes: file1Bytes,
            lastAccessDate: now.addingTimeInterval(-86400 * 3), // 3 天前
            subfolder: "device-old"
        )

        let (url2, msg2) = try hygieneManager.injectSimulatedMediaFile(
            name: "video_800mb.mp4",
            sizeBytes: file2Bytes,
            lastAccessDate: now.addingTimeInterval(-86400 * 2), // 2 天前
            subfolder: "device-mid"
        )

        let (url3, msg3) = try hygieneManager.injectSimulatedMediaFile(
            name: "recent_project_900mb.tar",
            sizeBytes: file3Bytes,
            lastAccessDate: now.addingTimeInterval(-3600), // 1 小时前
            subfolder: "device-new"
        )

        // 验证注入后缓存总体积确实超出了 2.0GB
        XCTAssertEqual(hygieneManager.currentCacheSizeBytes, totalBytes)
        XCTAssertTrue(hygieneManager.currentCacheSizeBytes > StorageHygieneManager.softLimitBytes, "缓存必须超出 2.0GB 软上限")

        // 触发 LRU 淘汰
        let freedBytes = hygieneManager.performLRUEvictionIfNeeded()

        // 淘汰后断言：
        // 总体积必须降到 1.8GB (1,932,735,283 字节) 水位线以下
        XCTAssertTrue(hygieneManager.currentCacheSizeBytes <= StorageHygieneManager.targetWatermarkBytes, "LRU 淘汰后总体积必须降至 1.8GB 回退水位线之内")
        XCTAssertEqual(freedBytes, file1Bytes, "由于清理 file1 (500MB) 后剩余 1,700MB <= 1.8GB，应优先且仅淘汰最久未访问的 file1")

        // 最旧的文件 (file1) 原件必须被物理删除
        XCTAssertFalse(FileManager.default.fileExists(atPath: url1.path), "最久未访问的 file1 必须被物理删除")
        let updatedMsg1 = hygieneManager.message(for: msg1.id)
        XCTAssertEqual(updatedMsg1?.transferStatus, .evicted, "file1 对应的消息状态必须转为 .evicted")
        XCTAssertEqual(updatedMsg1?.fileName, "old_archive_500mb.zip", "file1 消息元数据保留")

        // 较新的文件 (file2, file3) 必须仍然完好保存在磁盘上
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path), "file2 未达淘汰边界，原件必须保留")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path), "最近访问的 file3 必须完好保留")
        XCTAssertEqual(hygieneManager.message(for: msg2.id)?.transferStatus, .success)
        XCTAssertEqual(hygieneManager.message(for: msg3.id)?.transferStatus, .success)
    }

    // MARK: - 3. 边界 1：剪贴板自动化开关开启时收到入站文本消息，校验系统剪贴板内容成功写入

    func testClipboardAutomation_SwitchEnabled_IncomingTextMessageWritesToClipboard() {
        // 1. 开启自动化开关
        hygieneManager.isAutoClipboardEnabled = true
        XCTAssertTrue(hygieneManager.isAutoClipboardEnabled)

        // 2. 模拟收到对端发来的普通文本消息
        let incomingTextMessage = ChatMessage(
            id: UUID(),
            peerDeviceId: "remote-mac",
            direction: .incoming,
            payloadType: .text,
            textContent: "验证码: 839201，有效期 5 分钟",
            transferStatus: .success
        )

        // 3. 处理消息
        let handled = hygieneManager.handleIncomingMessage(incomingTextMessage)

        // 4. 断言剪贴板成功写入
        XCTAssertTrue(handled, "入站文本消息在开关开启时必须触发处理")
        XCTAssertEqual(mockClipboard.getString(), "验证码: 839201，有效期 5 分钟", "系统剪贴板内容必须精确写入该文本")
    }

    // MARK: - 4. 边界 2：剪贴板自动化开关关闭时收到文本，系统剪贴板内容保持不变

    func testClipboardAutomation_SwitchDisabled_IncomingTextMessageDoesNotModifyClipboard() {
        // 1. 确保自动化开关处于关闭状态 (默认关闭)
        hygieneManager.isAutoClipboardEnabled = false
        XCTAssertFalse(hygieneManager.isAutoClipboardEnabled)

        // 预设剪贴板已有原内容
        mockClipboard.setString("原有剪贴板保留内容")

        // 2. 模拟收到对端发来的文本消息
        let incomingTextMessage = ChatMessage(
            id: UUID(),
            peerDeviceId: "remote-mac",
            direction: .incoming,
            payloadType: .text,
            textContent: "绝密敏感消息文本",
            transferStatus: .success
        )

        // 3. 处理消息
        let handled = hygieneManager.handleIncomingMessage(incomingTextMessage)

        // 4. 断言剪贴板保持不变
        XCTAssertFalse(handled, "开关关闭时不应处理写入")
        XCTAssertEqual(mockClipboard.getString(), "原有剪贴板保留内容", "开关关闭时系统剪贴板原内容严禁被覆盖修改")
    }

    // MARK: - 5. 边界 3：非入站消息或非文本消息绝不写入剪贴板

    func testClipboardAutomation_OutgoingOrNonTextMessage_DoesNotTriggerClipboard() {
        hygieneManager.isAutoClipboardEnabled = true
        mockClipboard.setString("初始剪贴板")

        // 本机发出的出站文本消息：不应自动同步剪贴板
        let outgoingMsg = ChatMessage(
            id: UUID(),
            peerDeviceId: "remote-mac",
            direction: .outgoing,
            payloadType: .text,
            textContent: "我发出的文本",
            transferStatus: .success
        )
        let outgoingHandled = hygieneManager.handleIncomingMessage(outgoingMsg)
        XCTAssertFalse(outgoingHandled)
        XCTAssertEqual(mockClipboard.getString(), "初始剪贴板")

        // 入站图片消息：不应触发文本剪贴板
        let incomingImageMsg = ChatMessage(
            id: UUID(),
            peerDeviceId: "remote-mac",
            direction: .incoming,
            payloadType: .image,
            textContent: nil,
            fileName: "photo.jpg",
            fileSize: 1024,
            transferStatus: .success
        )
        let imageHandled = hygieneManager.handleIncomingMessage(incomingImageMsg)
        XCTAssertFalse(imageHandled)
        XCTAssertEqual(mockClipboard.getString(), "初始剪贴板")
    }

    // MARK: - 6. 存储体积格式化与精确到 0.1MB 测试

    func testStorageFormattingPrecision() throws {
        // 0 字节测试
        XCTAssertEqual(hygieneManager.formattedCacheSize, "0.0 MB")
        XCTAssertEqual(hygieneManager.formattedCacheUsageWithLimit, "0.0 MB / 软上限 2.0 GB")

        // 注入 440,926,208 字节 (约为 420.5 MB)
        let exact420_5MB: Int64 = Int64(420.5 * 1024 * 1024)
        try hygieneManager.injectSimulatedMediaFile(name: "test_420mb.bin", sizeBytes: exact420_5MB)

        XCTAssertEqual(hygieneManager.formattedCacheSize, "420.5 MB")
        XCTAssertEqual(hygieneManager.formattedCacheUsageWithLimit, "420.5 MB / 软上限 2.0 GB")
    }

    // MARK: - 7. LRU 淘汰：未达 2.0GB 软上限时不执行淘汰

    func testLRUEviction_BelowSoftLimit_DoesNotEvict() throws {
        let size1GB: Int64 = 1_073_741_824 // 1.0GB < 2.0GB
        let (url, msg) = try hygieneManager.injectSimulatedMediaFile(
            name: "1gb_file.iso",
            sizeBytes: size1GB
        )

        let freedBytes = hygieneManager.performLRUEvictionIfNeeded()
        XCTAssertEqual(freedBytes, 0, "未超出 2.0GB 软上限时不应淘汰任何文件")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(hygieneManager.message(for: msg.id)?.transferStatus, .success)
        XCTAssertEqual(hygieneManager.currentCacheSizeBytes, size1GB)
    }

    // MARK: - 8. 跨设备同名文件 LRU 淘汰隔离测试

    func testLRUEviction_SameFileNameAcrossDifferentDevices_OnlyEvictsOldestDevice() throws {
        let now = Date()
        let size1_1GB: Int64 = 1_181_116_006 // ~1.1GB

        let (urlOld, msgOld) = try hygieneManager.injectSimulatedMediaFile(
            name: "photo.jpg",
            sizeBytes: size1_1GB,
            lastAccessDate: now.addingTimeInterval(-86400 * 3),
            subfolder: "device-A",
            peerDeviceId: "device-A"
        )

        let (urlNew, msgNew) = try hygieneManager.injectSimulatedMediaFile(
            name: "photo.jpg",
            sizeBytes: size1_1GB,
            lastAccessDate: now.addingTimeInterval(-60),
            subfolder: "device-B",
            peerDeviceId: "device-B"
        )

        XCTAssertTrue(hygieneManager.currentCacheSizeBytes > StorageHygieneManager.softLimitBytes)

        let freedBytes = hygieneManager.performLRUEvictionIfNeeded()
        XCTAssertEqual(freedBytes, size1_1GB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlOld.path), "较旧设备 A 的 photo.jpg 应被淘汰")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlNew.path), "较新设备 B 的同名 photo.jpg 应完好保留")
        XCTAssertEqual(hygieneManager.message(for: msgOld.id)?.transferStatus, .evicted, "仅设备 A 的消息应标记为 .evicted")
        XCTAssertEqual(hygieneManager.message(for: msgNew.id)?.transferStatus, .success, "设备 B 的同名文件消息严禁被误标为 .evicted")
    }
}
