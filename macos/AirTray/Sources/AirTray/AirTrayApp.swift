import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var historyWindow: NSWindow?
    private let store = SensorStore()
    private let ota = OTAManager()
    private let historySync = HistorySyncManager()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        store.otaManager = ota
        historySync.attach(store: store)
        ota.busyCheck = { [weak store] in store?.isBLEBusy ?? false }

        NotificationCenter.default.addObserver(
            self, selector: #selector(showHistoryWindow),
            name: .showHistoryWindow, object: nil
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.title = "● --"
            btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.action = #selector(togglePopover(_:))
            btn.target = self
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingController(
            rootView: ContentView()
                .environmentObject(store)
                .environmentObject(ota)
                .environmentObject(historySync)
        )
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        popover.contentViewController = hosting

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateStatusTitle() }
        }
    }

    private func updateStatusTitle() {
        guard let btn = statusItem.button else { return }
        if store.isCO2Settling(at: Date()) {
            let str = NSMutableAttributedString()
            str.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: NSColor.systemBlue]))
            str.append(NSAttributedString(string: "校准中", attributes: [.foregroundColor: NSColor.labelColor]))
            btn.attributedTitle = str
            return
        }
        if let r = store.latest {
            let level = AQLevel.co2(r.co2)
            let nsColor: NSColor
            switch level {
            case .fresh: nsColor = .systemGreen
            case .good:  nsColor = .systemYellow
            case .fair:  nsColor = .systemOrange
            case .poor:  nsColor = .systemRed
            }
            let str = NSMutableAttributedString()
            str.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: nsColor]))
            str.append(NSAttributedString(string: "\(r.co2)", attributes: [.foregroundColor: NSColor.labelColor]))
            btn.attributedTitle = str
        } else {
            btn.title = store.btState == .poweredOn ? "● 搜索中" : "● 无蓝牙"
        }
    }

    @objc private func showHistoryWindow(_ note: Notification) {
        if let metric = note.userInfo?["metric"] as? HistoryMetric {
            store.historyMetric = metric
        }
        popover.performClose(nil)
        if historyWindow == nil {
            let hosting = NSHostingController(
                rootView: HistoryWindowView()
                    .environmentObject(store)
                    .environmentObject(ota)
                    .environmentObject(historySync)
            )
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 660),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            win.title = "室内空气"
            win.contentViewController = hosting
            win.isReleasedWhenClosed = false
            win.center()
            NotificationCenter.default.addObserver(
                self, selector: #selector(historyWindowWillClose),
                name: NSWindow.willCloseNotification, object: win
            )
            historyWindow = win
        }
        // 主窗口打开期间显示 Dock 图标，支持 Cmd+Tab 切换
        NSApp.setActivationPolicy(.regular)
        historyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func historyWindowWillClose() {
        // 主窗口关闭后恢复纯菜单栏模式，隐藏 Dock 图标
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// 点击 Dock 图标时若无可见窗口，重新唤起主窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showHistoryWindow(Notification(name: .showHistoryWindow))
        }
        return true
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}
