import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// 跨端操作反馈服务（触觉震动与轻柔提示音）
/// 严格遵循 @MainActor 并发安全约束，在后台测试环境下安全静默跳过
@MainActor
public final class HapticFeedbackService {
    public static let shared = HapticFeedbackService()

    private init() {}

    /// 发送/接收成功或配对达成时的轻柔反馈
    public func triggerSuccessFeedback() {
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()
        #elseif os(macOS)
        // macOS 下仅在存在图形会话且非无头测试进程时触发系统提示音
        if NSApp != nil {
            NSSound.beep()
        }
        #endif
    }

    /// 警告或失败时的轻触反馈
    public func triggerWarningFeedback() {
        #if os(iOS)
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(.warning)
        #endif
    }
}
