import Foundation

// 引闪触发接口（第一版仅占位）
// 以后接 ESP32 蓝牙中转时，实现这个协议即可，相机流程不用改。
protocol FlashTriggering: AnyObject {
    /// 是否已连接引闪设备
    var isConnected: Bool { get }
    /// 界面显示用的状态文字
    var statusText: String { get }
    /// 曝光开始时刻调用，负责发出引闪指令
    func triggerFlash()
}

/// 第一版的空实现：不连任何设备，只打日志，不冒充已实现
final class PlaceholderFlashTrigger: FlashTriggering {
    var isConnected: Bool { false }
    var statusText: String { "引闪未连接" }

    func triggerFlash() {
        // TODO: 以后在这里通过蓝牙给 ESP32 发引闪指令
        print("[FlashTrigger] triggerFlash() 被调用（第一版为空实现）")
    }
}
