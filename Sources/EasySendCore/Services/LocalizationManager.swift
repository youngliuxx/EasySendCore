import Combine
import Foundation

/// 应用语言偏好选项
public enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case system = "system"
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    public var id: String { rawValue }

    /// 用于 UI 展示的语言名称
    public var displayName: String {
        switch self {
        case .system:
            return "跟随系统"
        case .simplifiedChinese:
            return "简体中文"
        case .english:
            return "English"
        }
    }

    /// 根据指定生效语言展示的本地化标题
    public func localizedDisplayName(in language: AppLanguage) -> String {
        switch language {
        case .simplifiedChinese, .system:
            switch self {
            case .system: return "跟随系统"
            case .simplifiedChinese: return "简体中文"
            case .english: return "English"
            }
        case .english:
            switch self {
            case .system: return "Follow System"
            case .simplifiedChinese: return "Simplified Chinese"
            case .english: return "English"
            }
        }
    }
}

/// 全局双语国际化管理器 (LocalizationManager)
/// 严格对应 docs/01-prd.md F-P0-09、US-04 与 docs/02-ui-spec.md 3.5 节
/// - 集中管理应用语言偏好 (system / zh-Hans / en)
/// - 默认规则：大中华区 (zh-CN, zh-TW, zh-HK) 默认简体中文，其余地区默认英文
/// - 具备 ObservableObject 与 @MainActor，支持运行时手动切换即刻热重载当前 locale
@MainActor
public final class LocalizationManager: ObservableObject {
    public static let shared = LocalizationManager()

    public static let languageStorageKey = "com.easysend.selected_language"

    private let userDefaults: UserDefaults
    private let storageKey: String

    /// 用户在设置中手动选择的选项 (跟随系统 / 简体中文 / English)
    @Published public var selectedLanguage: AppLanguage {
        didSet {
            guard selectedLanguage != oldValue else { return }
            userDefaults.set(selectedLanguage.rawValue, forKey: storageKey)
            recomputeResolvedLanguage()
        }
    }

    /// 当前最终解析生效的实际语言 (仅 zh-Hans 或 en)
    @Published public private(set) var resolvedLanguage: AppLanguage = .simplifiedChinese

    /// 当前生效语言的标准 BCP-47 代码 (例如 "zh-Hans" 或 "en")
    public var resolvedLanguageCode: String {
        resolvedLanguage.rawValue
    }

    /// 当前热重载生效的 Locale，支持在根视图注入 `.environment(\.locale, manager.currentLocale)`
    public var currentLocale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    /// 首选语言提供者闭包（支持测试动态模拟系统语言环境）
    public var preferredLanguagesProvider: @Sendable () -> [String]

    /// 当前 Locale 提供者闭包（支持测试动态模拟系统地区环境）
    public var currentLocaleProvider: @Sendable () -> Locale

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = LocalizationManager.languageStorageKey,
        preferredLanguagesProvider: (@Sendable () -> [String])? = nil,
        currentLocaleProvider: (@Sendable () -> Locale)? = nil
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.preferredLanguagesProvider = preferredLanguagesProvider ?? { Locale.preferredLanguages }
        self.currentLocaleProvider = currentLocaleProvider ?? { Locale.current }

        if let savedValue = userDefaults.string(forKey: storageKey),
           let option = AppLanguage(rawValue: savedValue) {
            self.selectedLanguage = option
        } else {
            self.selectedLanguage = .system
        }

        self.recomputeResolvedLanguage()
    }

    /// 重新计算当前生效的语言
    public func recomputeResolvedLanguage() {
        self.resolvedLanguage = Self.resolveLanguage(
            for: selectedLanguage,
            preferredLanguages: preferredLanguagesProvider(),
            currentLocale: currentLocaleProvider()
        )
    }

    /// 解析目标语言
    /// 默认规则：大中华区（zh-CN, zh-TW, zh-HK, zh-Hans, zh-Hant）默认简体中文；其余所有国家/地区默认英文。
    public static func resolveLanguage(
        for option: AppLanguage,
        preferredLanguages: [String] = Locale.preferredLanguages,
        currentLocale: Locale = .current
    ) -> AppLanguage {
        switch option {
        case .simplifiedChinese:
            return .simplifiedChinese
        case .english:
            return .english
        case .system:
            return resolveSystemLanguage(
                preferredLanguages: preferredLanguages,
                currentLocale: currentLocale
            )
        }
    }

    /// 解析系统语言偏好
    /// 边界 1：模拟系统语言为日文（或任何非大中华区语言），应用默认降级渲染为英文（en）。
    public static func resolveSystemLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages,
        currentLocale: Locale = .current
    ) -> AppLanguage {
        // 1. 优先根据系统首选语言列表判定（用户在系统语言中设置的首选列表）
        if let primaryLang = preferredLanguages.first {
            let lower = primaryLang.lowercased()
            if isChineseLanguage(lower) {
                return .simplifiedChinese
            } else {
                // 首选语言明确为非中文（如 ja-JP, en-US, de-DE, fr-FR 等），依据规则一律默认英文
                return .english
            }
        }

        // 2. 首选列表为空时，回退检查当前 Locale 的语言标识与地区标识
        if #available(macOS 13.0, iOS 16.0, *) {
            if let langCode = currentLocale.language.languageCode?.identifier.lowercased(),
               isChineseLanguage(langCode) {
                return .simplifiedChinese
            }

            if let regionCode = currentLocale.region?.identifier.uppercased(),
               ["CN", "TW", "HK", "MO"].contains(regionCode) {
                return .simplifiedChinese
            }
        } else {
            if let langCode = currentLocale.languageCode?.lowercased(),
               isChineseLanguage(langCode) {
                return .simplifiedChinese
            }

            if let regionCode = currentLocale.regionCode?.uppercased(),
               ["CN", "TW", "HK", "MO"].contains(regionCode) {
                return .simplifiedChinese
            }
        }

        // 其余所有海外地区默认英文
        return .english
    }

    /// 判定是否属于大中华区/中文代码
    public static func isChineseLanguage(_ languageCode: String) -> Bool {
        let code = languageCode.lowercased()
        if code.hasPrefix("zh") { return true }
        if code.contains("hans") || code.contains("hant") { return true }
        if code.hasPrefix("cmn") || code.hasPrefix("yue") { return true }
        return false
    }

    /// 获取指定 key 的本地化文本
    /// 优先从指定 Bundle 加载，若无法定位则从内置核心词条表中回退
    public func localizedString(
        forKey key: String,
        bundle: Bundle = .main,
        comment: String = ""
    ) -> String {
        let targetCode = resolvedLanguageCode
        if let path = bundle.path(forResource: targetCode, ofType: "lproj"),
           let langBundle = Bundle(path: path) {
            let result = langBundle.localizedString(forKey: key, value: key, table: nil)
            if result != key {
                return result
            }
        }

        // 内置核心词条字典回退 (确保无 bundle 环境或单元测试下 100% 正确命中)
        if let table = Self.fallbackCatalog[key],
           let translated = table[targetCode] {
            return translated
        }

        return key
    }

    /// 格式化本地化字符串
    public func localizedFormat(
        _ key: String,
        bundle: Bundle = .main,
        _ args: CVarArg...
    ) -> String {
        let format = localizedString(forKey: key, bundle: bundle)
        return String(format: format, locale: currentLocale, arguments: args)
    }

    // MARK: - 内置核心词条回退字典 (100% 覆盖核心词汇)

    public static let fallbackCatalog: [String: [String: String]] = [
        // Tab 导航与通用
        "EasySend": [
            "zh-Hans": "EasySend",
            "en": "EasySend"
        ],
        "会话": [
            "zh-Hans": "会话",
            "en": "Conversations"
        ],
        "画板": [
            "zh-Hans": "画板",
            "en": "Live Board"
        ],
        "设置": [
            "zh-Hans": "设置",
            "en": "Settings"
        ],
        "互信设备": [
            "zh-Hans": "互信设备",
            "en": "Trusted Devices"
        ],
        "返回": [
            "zh-Hans": "返回",
            "en": "Back"
        ],
        "完成": [
            "zh-Hans": "完成",
            "en": "Done"
        ],
        "取消": [
            "zh-Hans": "取消",
            "en": "Cancel"
        ],
        "保存": [
            "zh-Hans": "保存",
            "en": "Save"
        ],
        "关闭": [
            "zh-Hans": "关闭",
            "en": "Close"
        ],
        "好的": [
            "zh-Hans": "好的",
            "en": "OK"
        ],
        "操作失败，请稍后重试": [
            "zh-Hans": "操作失败，请稍后重试",
            "en": "Operation failed, please try again later"
        ],
        "更新失败，请重试": [
            "zh-Hans": "更新失败，请重试",
            "en": "Update failed, please try again"
        ],

        // 设备列表状态 (在线/离线/扫描中/空态/警告)
        "在线": [
            "zh-Hans": "在线",
            "en": "Online"
        ],
        "离线": [
            "zh-Hans": "离线",
            "en": "Offline"
        ],
        "离线未连接": [
            "zh-Hans": "离线未连接",
            "en": "Offline · Not Connected"
        ],
        "局域网在线": [
            "zh-Hans": "局域网在线",
            "en": "Online on LAN"
        ],
        "局域网在线 · 轻触开始传输": [
            "zh-Hans": "局域网在线 · 轻触开始传输",
            "en": "Online on LAN · Tap to Start Transfer"
        ],
        "未发现周边设备": [
            "zh-Hans": "未发现周边设备",
            "en": "No Nearby Devices Found"
        ],
        "请将其他 Apple 设备接入同一 Wi-Fi": [
            "zh-Hans": "请将其他 Apple 设备接入同一 Wi-Fi",
            "en": "Please connect other Apple devices to the same Wi-Fi"
        ],
        "确保其他 Apple 设备已打开 EasySend 并在同一 Wi-Fi 下": [
            "zh-Hans": "确保其他 Apple 设备已打开 EasySend 并在同一 Wi-Fi 下",
            "en": "Ensure other Apple devices have EasySend open on the same Wi-Fi"
        ],
        "重新扫描": [
            "zh-Hans": "重新扫描",
            "en": "Rescan"
        ],
        "重新扫描周边设备 (⌘R)": [
            "zh-Hans": "重新扫描周边设备 (⌘R)",
            "en": "Rescan Nearby Devices (⌘R)"
        ],
        "正在扫描周边设备...": [
            "zh-Hans": "正在扫描周边设备...",
            "en": "Scanning for nearby devices..."
        ],
        "扫描与配对设备": [
            "zh-Hans": "扫描与配对设备",
            "en": "Scan & Pair Devices"
        ],
        "Wi-Fi 断开或局域网受限": [
            "zh-Hans": "Wi-Fi 断开或局域网受限",
            "en": "Wi-Fi Disconnected or LAN Restricted"
        ],
        "本地网络权限受限或 Wi-Fi 未连接": [
            "zh-Hans": "本地网络权限受限或 Wi-Fi 未连接",
            "en": "Local Network Permission Restricted or Wi-Fi Disconnected"
        ],
        "前往设置": [
            "zh-Hans": "前往设置",
            "en": "Go to Settings"
        ],
        "关闭警告": [
            "zh-Hans": "关闭警告",
            "en": "Dismiss Warning"
        ],
        "已互信设备": [
            "zh-Hans": "已互信设备",
            "en": "Trusted Devices"
        ],
        "周边发现设备": [
            "zh-Hans": "周边发现设备",
            "en": "Discovered Devices"
        ],
        "周边待配对设备": [
            "zh-Hans": "周边待配对设备",
            "en": "Nearby Devices to Pair"
        ],
        "新发现设备 · 点击发起配对": [
            "zh-Hans": "新发现设备 · 点击发起配对",
            "en": "New Device Found · Tap to Pair"
        ],
        "轻触以完成互信": [
            "zh-Hans": "轻触以完成互信",
            "en": "Tap to complete pairing"
        ],
        "%lld 台互信设备": [
            "zh-Hans": "%lld 台互信设备",
            "en": "%lld Trusted Devices"
        ],
        "未知设备": [
            "zh-Hans": "未知设备",
            "en": "Unknown Device"
        ],

        // 设备详情与修改备注
        "设备信息": [
            "zh-Hans": "设备信息",
            "en": "Device Details"
        ],
        "设备类型": [
            "zh-Hans": "设备类型",
            "en": "Device Type"
        ],
        "局域网 IP": [
            "zh-Hans": "局域网 IP",
            "en": "LAN IP"
        ],
        "安全设备 UUID": [
            "zh-Hans": "安全设备 UUID",
            "en": "Secure Device UUID"
        ],
        "首次配对": [
            "zh-Hans": "首次配对",
            "en": "First Paired"
        ],
        "修改设备备注名": [
            "zh-Hans": "修改设备备注名",
            "en": "Edit Device Alias"
        ],
        "备注名仅在本地显示，不会向网络广播": [
            "zh-Hans": "备注名仅在本地显示，不会向网络广播",
            "en": "Alias is only displayed locally and will not be broadcast"
        ],
        "请输入设备备注名": [
            "zh-Hans": "请输入设备备注名",
            "en": "Enter device alias"
        ],
        "备注名不能为空": [
            "zh-Hans": "备注名不能为空",
            "en": "Alias cannot be empty"
        ],
        "备注名长度不能超过 30 个字符": [
            "zh-Hans": "备注名长度不能超过 30 个字符",
            "en": "Alias length cannot exceed 30 characters"
        ],
        "备注名长度不能超过 %lld 个字符": [
            "zh-Hans": "备注名长度不能超过 %lld 个字符",
            "en": "Alias length cannot exceed %lld characters"
        ],
        "复制完整 UUID": [
            "zh-Hans": "复制完整 UUID",
            "en": "Copy Full UUID"
        ],
        "已复制 UUID": [
            "zh-Hans": "已复制 UUID",
            "en": "UUID Copied"
        ],
        "复制安全设备 UUID": [
            "zh-Hans": "复制安全设备 UUID",
            "en": "Copy Secure Device UUID"
        ],
        "吊销授权": [
            "zh-Hans": "吊销授权",
            "en": "Revoke Authorization"
        ],
        "吊销互信授权": [
            "zh-Hans": "吊销互信授权",
            "en": "Revoke Trust Authorization"
        ],
        "确认吊销授权？": [
            "zh-Hans": "确认吊销授权？",
            "en": "Confirm Revocation?"
        ],
        "吊销后将删除该设备的配对互信记录，且无法再与该设备互传文件。": [
            "zh-Hans": "吊销后将删除该设备的配对互信记录，且无法再与该设备互传文件。",
            "en": "Revoking will remove pairing records and you will no longer be able to transfer files with this device."
        ],
        "吊销": [
            "zh-Hans": "吊销",
            "en": "Revoke"
        ],
        "删除会话记录": [
            "zh-Hans": "删除会话记录",
            "en": "Delete Conversation History"
        ],
        "删除记录": [
            "zh-Hans": "删除记录",
            "en": "Delete Records"
        ],

        // 单聊工作台与气泡
        "打个招呼 👋": [
            "zh-Hans": "打个招呼 👋",
            "en": "Say hello 👋"
        ],
        "你好！": [
            "zh-Hans": "你好！",
            "en": "Hello!"
        ],
        "已与 %@ 建立端到端安全连接": [
            "zh-Hans": "已与 %@ 建立端到端安全连接",
            "en": "End-to-end secure connection established with %@"
        ],
        "输入消息...": [
            "zh-Hans": "输入消息...",
            "en": "Type a message..."
        ],
        "发送消息": [
            "zh-Hans": "发送消息",
            "en": "Send message"
        ],
        "发送相册照片": [
            "zh-Hans": "发送相册照片",
            "en": "Send Photo"
        ],
        "添加附件": [
            "zh-Hans": "添加附件",
            "en": "Add Attachment"
        ],
        "清空输入": [
            "zh-Hans": "清空输入",
            "en": "Clear Input"
        ],
        "对端设备已离线，无法投递新消息": [
            "zh-Hans": "对端设备已离线，无法投递新消息",
            "en": "Peer device is offline. Cannot deliver new messages"
        ],
        "对端设备已离线，无法投递新文件": [
            "zh-Hans": "对端设备已离线，无法投递新文件",
            "en": "Peer device is offline. Cannot deliver new files"
        ],
        "正在同步会话记录...": [
            "zh-Hans": "正在同步会话记录...",
            "en": "Syncing conversation history..."
        ],
        "更多操作": [
            "zh-Hans": "更多操作",
            "en": "More Actions"
        ],
        "文件": [
            "zh-Hans": "文件",
            "en": "File"
        ],
        "文件不存在或无权访问": [
            "zh-Hans": "文件不存在或无权访问",
            "en": "File does not exist or access is denied"
        ],
        "原件已依存储策略清理": [
            "zh-Hans": "原件已依存储策略清理",
            "en": "Original file cleaned up per storage policy"
        ],
        "该文件原件已在本地清理以释放空间，文本记录与元数据仍保留": [
            "zh-Hans": "该文件原件已在本地清理以释放空间，文本记录与元数据仍保留",
            "en": "The original file was cleaned locally to free space; text history and metadata are retained."
        ],
        "已清理": [
            "zh-Hans": "已清理",
            "en": "Cleaned Up"
        ],
        "%@ · 等待中": [
            "zh-Hans": "%@ · 等待中",
            "en": "%@ · Waiting"
        ],
        "%@ · 传输失败": [
            "zh-Hans": "%@ · 传输失败",
            "en": "%@ · Transfer Failed"
        ],
        "%@ / %@ · 18.5 MB/s": [
            "zh-Hans": "%@ / %@ · 18.5 MB/s",
            "en": "%@ / %@ · 18.5 MB/s"
        ],
        "昨天": [
            "zh-Hans": "昨天",
            "en": "Yesterday"
        ],
        "拖入文件以快速发送": [
            "zh-Hans": "拖入文件以快速发送",
            "en": "Drop files here to quickly send"
        ],
        "松开以发送文件至 %@": [
            "zh-Hans": "松开以发送文件至 %@",
            "en": "Release to send files to %@"
        ],

        // 文案画板
        "在此输入或粘贴任何文本，周边设备将通过局域网实时同步...": [
            "zh-Hans": "在此输入或粘贴任何文本，周边设备将通过局域网实时同步...",
            "en": "Type or paste any text here; nearby devices will sync in real-time over LAN..."
        ],
        "清空": [
            "zh-Hans": "清空",
            "en": "Clear"
        ],
        "清空画板文案": [
            "zh-Hans": "清空画板文案",
            "en": "Clear Live Board Text"
        ],
        "确定要清空画板上的所有文案吗？此操作将同步至所有在线设备且无法撤销。": [
            "zh-Hans": "确定要清空画板上的所有文案吗？此操作将同步至所有在线设备且无法撤销。",
            "en": "Are you sure you want to clear all text on the board? This syncs to all online devices and cannot be undone."
        ],
        "复制全部": [
            "zh-Hans": "复制全部",
            "en": "Copy All"
        ],
        "已复制全部画板文案": [
            "zh-Hans": "已复制全部画板文案",
            "en": "Copied all text to clipboard"
        ],
        "%lld 字符": [
            "zh-Hans": "%lld 字符",
            "en": "%lld Characters"
        ],
        "1,280 字符": [
            "zh-Hans": "1,280 字符",
            "en": "1,280 Characters"
        ],
        "当前文案共有 %lld 个字符": [
            "zh-Hans": "当前文案共有 %lld 个字符",
            "en": "Currently %lld characters"
        ],
        "等待周边设备接入...": [
            "zh-Hans": "等待周边设备接入...",
            "en": "Waiting for nearby devices to join..."
        ],
        "同局域网设备打开 EasySend 即可协同": [
            "zh-Hans": "同局域网设备打开 EasySend 即可协同",
            "en": "Open EasySend on the same Wi-Fi to collaborate"
        ],
        "局域网实时协同 (%lld 台设备在线)": [
            "zh-Hans": "局域网实时协同 (%lld 台设备在线)",
            "en": "Live LAN Collaboration (%lld devices online)"
        ],
        "本地草稿 (无在线对端)": [
            "zh-Hans": "本地草稿 (无在线对端)",
            "en": "Local Draft (No online peers)"
        ],
        "正在收敛...": [
            "zh-Hans": "正在收敛...",
            "en": "Converging..."
        ],

        // 付费墙与商业专区
        "升级 EasySend Pro 终身版": [
            "zh-Hans": "升级 EasySend Pro 终身版",
            "en": "Upgrade to EasySend Pro Lifetime"
        ],
        "解锁超大文件极速流式互传": [
            "zh-Hans": "解锁超大文件极速流式互传",
            "en": "Unlock Ultra-Large File Streaming"
        ],
        "免费 500MB → Pro会员解锁至 10GB": [
            "zh-Hans": "免费 500MB → Pro会员解锁至 10GB",
            "en": "Free 500MB → Pro unlocks up to 10GB"
        ],
        "免费 500MB → Pro会员解锁至 10GB · 一次买断": [
            "zh-Hans": "免费 500MB → Pro会员解锁至 10GB · 一次买断",
            "en": "Free 500MB → Pro unlocks up to 10GB · One-time purchase"
        ],
        "已解锁至 10GB 超大文件流式互传 · 永久买断": [
            "zh-Hans": "已解锁至 10GB 超大文件流式互传 · 永久买断",
            "en": "Unlocked up to 10GB ultra-large file streaming · Lifetime"
        ],
        "¥68.00 / $9.99 永久买断": [
            "zh-Hans": "¥68.00 / $9.99 永久买断",
            "en": "¥68.00 / $9.99 Lifetime Purchase"
        ],
        "¥68.00 / $9.99": [
            "zh-Hans": "¥68.00 / $9.99",
            "en": "¥68.00 / $9.99"
        ],
        "恢复购买 (Restore Purchases)": [
            "zh-Hans": "恢复购买 (Restore Purchases)",
            "en": "Restore Purchases"
        ],
        "恢复购买": [
            "zh-Hans": "恢复购买",
            "en": "Restore Purchases"
        ],
        "已激活 Pro 终身版 (全家共享中)": [
            "zh-Hans": "已激活 Pro 终身版 (全家共享中)",
            "en": "Pro Lifetime Activated (Family Sharing)"
        ],
        "已激活 Pro 终身版 (家庭共享中)": [
            "zh-Hans": "已激活 Pro 终身版 (家庭共享中)",
            "en": "Pro Lifetime Activated (Family Sharing)"
        ],
        "一次买断，全家共享": [
            "zh-Hans": "一次买断，全家共享",
            "en": "One-Time Purchase, Family Sharing"
        ],
        "支持 Apple Family Sharing，跨端同账号自动激活": [
            "zh-Hans": "支持 Apple Family Sharing，跨端同账号自动激活",
            "en": "Supports Apple Family Sharing; activates automatically across family devices"
        ],
        "支持 4K 原画、大压缩包、工程源文件流式互传": [
            "zh-Hans": "支持 4K 原画、大压缩包、工程源文件流式互传",
            "en": "Stream 4K original videos, large archives, and project files"
        ],
        "单向付费原则": [
            "zh-Hans": "单向付费原则",
            "en": "One-Way Payment Policy"
        ],
        "仅发送端需购买，任意接收端无论是免费版均可正常全量接收": [
            "zh-Hans": "仅发送端需购买，任意接收端无论是免费版均可正常全量接收",
            "en": "Only sender needs Pro; receivers can receive large files for free"
        ],
        "当前文件已超过免费版 500 MB 上限，升级 Pro 会员解锁至 10GB 极速流式互传": [
            "zh-Hans": "当前文件已超过免费版 500 MB 上限，升级 Pro 会员解锁至 10GB 极速流式互传",
            "en": "Current file exceeds 500 MB free limit. Upgrade to Pro to unlock up to 10GB high-speed streaming"
        ],
        "当前文件体积为 %@，免费版单文件上限为 500 MB": [
            "zh-Hans": "当前文件体积为 %@，免费版单文件上限为 500 MB",
            "en": "Current file size is %@. Free tier limit is 500 MB"
        ],
        "单文件传输上限为 10GB，超限文件无法通过局域网流式发送 (%@)": [
            "zh-Hans": "单文件传输上限为 10GB，超限文件无法通过局域网流式发送 (%@)",
            "en": "Single file limit is 10GB. Oversized file cannot be streamed over LAN (%@)"
        ],
        "单文件传输上限为 10GB，超限文件无法发送 (%@)": [
            "zh-Hans": "单文件传输上限为 10GB，超限文件无法发送 (%@)",
            "en": "Single file limit is 10GB. Cannot send oversized file (%@)."
        ],
        "已成功验证您的购买记录，EasySend Pro 终身权益已激活！": [
            "zh-Hans": "已成功验证您的购买记录，EasySend Pro 终身权益已激活！",
            "en": "Purchase verified successfully. EasySend Pro lifetime benefits are active!"
        ],
        "恢复成功": [
            "zh-Hans": "恢复成功",
            "en": "Restore Successful"
        ],
        "未在当前 Apple ID 下找到已购买的 EasySend Pro 凭据": [
            "zh-Hans": "未在当前 Apple ID 下找到已购买的 EasySend Pro 凭据",
            "en": "No purchased EasySend Pro receipt found for this Apple ID"
        ],
        "Pro 尊享特权已解锁！请重新拖入文件发送": [
            "zh-Hans": "Pro 尊享特权已解锁！请重新拖入文件发送",
            "en": "Pro privileges unlocked! Please drop the file again to send"
        ],
        "开源许可声明": [
            "zh-Hans": "开源许可声明",
            "en": "Open Source License"
        ],
        "开源许可与服务条款": [
            "zh-Hans": "开源许可与服务条款",
            "en": "Open Source License & Terms"
        ],
        "商业赞助与 Pro 买断条款": [
            "zh-Hans": "商业赞助与 Pro 买断条款",
            "en": "Commercial Sponsorship & Pro Terms"
        ],
        "商业买断与 Pro 权益条款": [
            "zh-Hans": "商业买断与 Pro 权益条款",
            "en": "Commercial Purchase & Pro Terms"
        ],
        "1. 购买 EasySend Pro 终身版是对独立开发者的商业赞助，用于解锁大文件流式互传（免费 500MB → Pro会员解锁至 10GB）。\n2. 该购买绝不限制本软件基础功能的开源自由与分发权利。\n3. 买断凭据由 Apple StoreKit 2 权威签名并在全家设备间自动激活共享。": [
            "zh-Hans": "1. 购买 EasySend Pro 终身版是对独立开发者的商业赞助，用于解锁大文件流式互传（免费 500MB → Pro会员解锁至 10GB）。\n2. 该购买绝不限制本软件基础功能的开源自由与分发权利。\n3. 买断凭据由 Apple StoreKit 2 权威签名并在全家设备间自动激活共享。",
            "en": "1. Purchasing EasySend Pro Lifetime is a commercial sponsorship to unlock large file streaming (Free 500MB → Pro unlocks up to 10GB).\n2. This purchase does not restrict the open source freedom or distribution rights of the software.\n3. The purchase receipt is signed by Apple StoreKit 2 and shared across family devices."
        ],
        "1. 购买 EasySend Pro 终身版是对独立开发者的商业赞助，用于解锁大文件极速流式互传（免费 500MB → Pro会员解锁至 10GB）。\n2. 该购买不限制任何基础功能的开源自由与分发权利。\n3. 买断凭据由 Apple StoreKit 2 权威签名并在全家共享设备间自动同步激活。": [
            "zh-Hans": "1. 购买 EasySend Pro 终身版是对独立开发者的商业赞助，用于解锁大文件极速流式互传（免费 500MB → Pro会员解锁至 10GB）。\n2. 该购买不限制任何基础功能的开源自由与分发权利。\n3. 买断凭据由 Apple StoreKit 2 权威签名并在全家共享设备间自动同步激活。",
            "en": "1. Purchasing EasySend Pro Lifetime is a commercial sponsorship to unlock large file streaming (Free 500MB → Pro unlocks up to 10GB).\n2. This purchase does not restrict the open source freedom or distribution rights of the software.\n3. The purchase receipt is signed by Apple StoreKit 2 and synced across family devices."
        ],
        "EasySend 严格基于 GNU General Public License v3.0 (GPL-3.0) 协议开源。在遵守开源协议的前提下，所有用户享有自由使用、修改和分发软件的权利。": [
            "zh-Hans": "EasySend 严格基于 GNU General Public License v3.0 (GPL-3.0) 协议开源。在遵守开源协议的前提下，所有用户享有自由使用、修改和分发软件的权利。",
            "en": "EasySend is strictly open-sourced under GNU General Public License v3.0 (GPL-3.0). Subject to the license, all users enjoy the rights to freely use, modify, and distribute the software."
        ],
        "EasySend 是一款遵循 GNU 通用公共许可证第三版 (GPL-3.0) 的自由开源软件。在遵守开源协议的前提下，所有用户享有自由使用、修改和分发软件的权利。": [
            "zh-Hans": "EasySend 是一款遵循 GNU 通用公共许可证第三版 (GPL-3.0) 的自由开源软件。在遵守开源协议的前提下，所有用户享有自由使用、修改和分发软件的权利。",
            "en": "EasySend is free and open-source software under the GNU General Public License v3.0 (GPL-3.0). Subject to the license, all users enjoy the rights to freely use, modify, and distribute the software."
        ],
        "GNU General Public License v3.0 (GPL-3.0)": [
            "zh-Hans": "GNU General Public License v3.0 (GPL-3.0)",
            "en": "GNU General Public License v3.0 (GPL-3.0)"
        ],
        "GNU General Public License v3.0": [
            "zh-Hans": "GNU General Public License v3.0",
            "en": "GNU General Public License v3.0"
        ],
        "购买提示": [
            "zh-Hans": "购买提示",
            "en": "Purchase Notice"
        ],

        // 设置中心
        "EasySend Pro 商业专区": [
            "zh-Hans": "EasySend Pro 商业专区",
            "en": "EasySend Pro Hub"
        ],
        "自动化与流转体验": [
            "zh-Hans": "自动化与流转体验",
            "en": "Automation & Experience"
        ],
        "接收普通会话消息自动写入系统剪贴板": [
            "zh-Hans": "接收普通会话消息自动写入系统剪贴板",
            "en": "Automatically copy incoming conversation messages to clipboard"
        ],
        "存储与缓存管理": [
            "zh-Hans": "存储与缓存管理",
            "en": "Storage & Cache Management"
        ],
        "媒体缓存占用": [
            "zh-Hans": "媒体缓存占用",
            "en": "Media Cache Storage"
        ],
        "一键清空媒体缓存": [
            "zh-Hans": "一键清空媒体缓存",
            "en": "Clear Media Cache"
        ],
        "通用与多语言": [
            "zh-Hans": "通用与多语言",
            "en": "General & Languages"
        ],
        "语言": [
            "zh-Hans": "语言",
            "en": "Language"
        ],
        "语言 / Language": [
            "zh-Hans": "语言 / Language",
            "en": "Language"
        ],
        "跟随系统": [
            "zh-Hans": "跟随系统",
            "en": "Follow System"
        ],
        "简体中文": [
            "zh-Hans": "简体中文",
            "en": "Simplified Chinese"
        ],
        "English": [
            "zh-Hans": "English",
            "en": "English"
        ],
        "关于与开源支持": [
            "zh-Hans": "关于与开源支持",
            "en": "About & Open Source"
        ],
        "EasySend 版本": [
            "zh-Hans": "EasySend 版本",
            "en": "EasySend Version"
        ],
        "意见与建议反馈": [
            "zh-Hans": "意见与建议反馈",
            "en": "Feedback & Suggestions"
        ],
        "开源许可 (GPL-3.0)": [
            "zh-Hans": "开源许可 (GPL-3.0)",
            "en": "Open Source License (GPL-3.0)"
        ],
        "GitHub 源码仓库": [
            "zh-Hans": "GitHub 源码仓库",
            "en": "GitHub Repository"
        ],
        "调用系统邮件": [
            "zh-Hans": "调用系统邮件",
            "en": "Open Mail App"
        ],
        "复制邮箱": [
            "zh-Hans": "复制邮箱",
            "en": "Copy Email"
        ]
    ]
}
