import UIKit

/// The app cannot lock the screen or put the device to sleep. This helper does what a
/// sandboxed app can: dims the display to 0, releases the idle timer and sends the app
/// to the background so the system's Auto-Lock timer can lock the device.
enum SleepHelper {
    private static let key = "iw.brightnessBeforeSleep"

    static func prepareSleep() -> String {
        let current = Double(UIScreen.main.brightness)
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(current, forKey: key)
        }
        UIScreen.main.brightness = 0.0
        UIApplication.shared.isIdleTimerDisabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let app = UIApplication.shared
            UIControl().sendAction(Selector(("suspend")), to: app, for: nil)
        }
        return "亮度已调到 0、已放开常亮并退回桌面；「设置 → 显示与亮度 → 自动锁定」不是“永不”时，到时间会自动锁屏进入睡眠"
    }

    static func restoreBrightness() -> String {
        let v = UserDefaults.standard.object(forKey: key) as? Double ?? 0.5
        UIScreen.main.brightness = CGFloat(max(0.05, min(1.0, v)))
        UserDefaults.standard.removeObject(forKey: key)
        return "亮度已恢复"
    }

    static func openDisplaySettings() -> String {
        if let url = URL(string: "App-prefs:root=DISPLAY"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
            return "已打开 显示与亮度"
        }
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
            return "已打开本 App 的设置页（没有直达显示设置）"
        }
        return "无法打开设置"
    }
}
