import Foundation
import os

/// 实时协同文案画板本地草稿持久化服务 (并发安全 Actor)
/// 负责将 DocumentState 原子写入沙盒 Application Support/EasySend/LiveBoard/，确保重启与离线编辑不丢失因果时钟与内容
public actor LiveBoardStorage {
    public static let shared = LiveBoardStorage()

    private let logger = Logger(subsystem: "EasySend", category: "LiveBoardStorage")
    public let baseDirectory: URL
    public let storageDirectory: URL
    public let stateFileURL: URL

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(baseDirectory: URL? = nil, docId: String = "global_liveboard") {
        let resolvedBase = Self.resolveBaseDirectory(baseDirectory)
        self.baseDirectory = resolvedBase
        self.storageDirectory = resolvedBase.appendingPathComponent("LiveBoard", isDirectory: true)
        self.stateFileURL = Self.makeStateFileURL(baseDirectory: resolvedBase, docId: docId)
    }

    /// 供冷启动同步读取已保存的 DocumentState（文件不存在或损坏时安全返回 nil）
    public static func loadStateSync(baseDirectory: URL? = nil, docId: String = "global_liveboard") -> DocumentState? {
        let resolvedBase = resolveBaseDirectory(baseDirectory)
        let fileURL = makeStateFileURL(baseDirectory: resolvedBase, docId: docId)

        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(DocumentState.self, from: data)
        } catch {
            return nil
        }
    }

    /// 异步读取已持久化的画板状态
    public func loadState() -> DocumentState? {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: stateFileURL)
            return try decoder.decode(DocumentState.self, from: data)
        } catch {
            logger.error("读取 LiveBoard 本地状态失败: \(error.localizedDescription)")
            return nil
        }
    }

    /// 原子持久化最新画板状态
    public func saveState(_ state: DocumentState) {
        do {
            if !FileManager.default.fileExists(atPath: storageDirectory.path) {
                try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            }
            let data = try encoder.encode(state)
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            logger.error("保存 LiveBoard 本地状态失败: \(error.localizedDescription)")
        }
    }

    /// 清理持久化文件（主要用于测试隔离或重置）
    public func deleteState() {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: stateFileURL)
        } catch {
            logger.error("删除 LiveBoard 本地状态失败: \(error.localizedDescription)")
        }
    }

    private static func resolveBaseDirectory(_ baseDirectory: URL?) -> URL {
        if let baseDirectory {
            return baseDirectory
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("EasySend", isDirectory: true)
    }

    private static func makeStateFileURL(baseDirectory: URL, docId: String) -> URL {
        let safeDocId = docId.replacingOccurrences(of: "/", with: "_")
        return baseDirectory
            .appendingPathComponent("LiveBoard", isDirectory: true)
            .appendingPathComponent("\(safeDocId).json")
    }
}
