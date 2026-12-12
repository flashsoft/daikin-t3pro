import AppKit

// 纯 AppKit 菜单栏应用入口：不使用 SwiftUI App 生命周期，
// 避免系统自动创建空白的 Settings 窗口（Cmd + ,）。
let app = NSApplication.shared
MainActor.assumeIsolated {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
