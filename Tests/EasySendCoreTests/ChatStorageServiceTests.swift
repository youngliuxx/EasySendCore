import XCTest
@testable import EasySendCore

final class ChatStorageServiceTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        let uniqueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EasySendTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uniqueDir, withIntermediateDirectories: true)
        tempDirectory = uniqueDir
    }

    override func tearDown() async throws {
        if let dir = tempDirectory, FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
        try await super.tearDown()
    }

    func testAppendAndLoadMessages() async throws {
        let storage = ChatStorageService(baseDirectory: tempDirectory)
        let deviceId = "device-alpha"

        let msgTime = Date(timeIntervalSince1970: 1700000000)
        let textMsg = ChatMessage(
            id: UUID(),
            conversationDeviceId: deviceId,
            senderDeviceId: "device-self",
            senderName: "My Mac",
            timestamp: msgTime,
            messageType: .text,
            textContent: "Hello, EasySend!",
            localRelativePath: nil,
            fileName: nil,
            fileSize: 16,
            transferStatus: .success,
            transferProgress: 1.0,
            lastAccessedAt: msgTime
        )

        try await storage.appendMessage(textMsg)

        let loaded = try await storage.loadMessages(deviceId: deviceId)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.id, textMsg.id)
        XCTAssertEqual(loaded.first?.textContent, "Hello, EasySend!")

        let latest = try await storage.loadLatestMessage(deviceId: deviceId)
        XCTAssertEqual(latest?.id, textMsg.id)
    }

    func testClearConversation() async throws {
        let storage = ChatStorageService(baseDirectory: tempDirectory)
        let deviceId = "device-beta"

        let msg = ChatMessage(
            id: UUID(),
            conversationDeviceId: deviceId,
            senderDeviceId: "device-self",
            senderName: "My Mac",
            timestamp: Date(),
            messageType: .text,
            textContent: "To be cleared",
            localRelativePath: nil,
            fileName: nil,
            fileSize: 10,
            transferStatus: .success,
            transferProgress: 1.0,
            lastAccessedAt: Date()
        )

        try await storage.appendMessage(msg)
        let countBefore = try await storage.countMessages(deviceId: deviceId)
        XCTAssertEqual(countBefore, 1)

        try await storage.clearConversation(deviceId: deviceId)
        let countAfter = try await storage.countMessages(deviceId: deviceId)
        XCTAssertEqual(countAfter, 0)
    }
}
