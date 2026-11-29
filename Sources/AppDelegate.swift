import AppKit
import ApplicationServices
import ServiceManagement
import LightClickCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let engine = LightClickEngine.shared
    private let haptics = HapticsController.shared

    private var statusItem: NSStatusItem!
    private var pressureItem: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var hapticsItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var thresholdItems: [NSMenuItem] = []
    private var hapticStrengthItems: [NSMenuItem] = []

    private let launchAtLoginConfiguredKey = "launchAtLoginEnabled"
    private let lightClickKey = "lightClickEnabled"
    private let restorePendingKey = "restorePending"

    private var usesChinese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true
    }

    private func localized(_ english: String, _ chinese: String) -> String {
        usesChinese ? chinese : english
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard requireApplicationsInstallation(), becomeOnlyInstance() else { return }
        UserDefaults.standard.removeObject(forKey: "loginRegistrationIdentity") // Migrate from 0.4.
        UserDefaults.standard.removeObject(forKey: "tapOverrideActive")
        // Older builds turned Tap to click off (taps died after the next login). Undo it
        // first, whatever else fails: it needs no engine, haptics or Accessibility.
        restoreSystemTapToClick()
        buildMenu()
        configureCallbacks()

        configureDefaultLaunchAtLoginIfNeeded()
        requestAccessibilityIfNeeded()
        if isRestorePending {
            refreshMenu()
        } else {
            applyConfiguration(showErrors: true)
        }
        installResilienceObservers()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard statusItem != nil else { return }
        guard !isRestorePending else {
            refreshMenu()
            return
        }
        if wantsLightClick, !engine.isRunning, AXIsProcessTrusted() {
            applyConfiguration(showErrors: false)
        } else {
            refreshMenu()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem.button?.performClick(nil)
        return true
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "hand.tap", accessibilityDescription: "Silent Light Trackpad")

        let menu = NSMenu()
        let title = NSMenuItem(title: "Silent Light Trackpad", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)

        enabledItem = NSMenuItem(title: localized("Light-pressure click", "轻压点击"), action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        menu.addItem(enabledItem)

        // HAPTIC FORK CHANGE: this was a disabled status label upstream
        // ("Haptics: fully disabled", isEnabled = false, no action, so its
        // state could never be changed). It is now a real, clickable toggle
        // for the synthetic click haptic, with a persisted on/off state.
        hapticsItem = NSMenuItem(title: localized("Click haptic feedback", "点击触感反馈"), action: #selector(toggleClickHaptic), keyEquivalent: "")
        hapticsItem.target = self
        menu.addItem(hapticsItem)

        pressureItem = NSMenuItem(title: localized("Current pressure: 0 g", "当前压力：0 g"), action: nil, keyEquivalent: "")
        pressureItem.isEnabled = false
        menu.addItem(pressureItem)
        menu.addItem(.separator())

        let sensitivity = NSMenuItem(title: localized("Sensitivity", "灵敏度"), action: nil, keyEquivalent: "")
        sensitivity.isEnabled = false
        menu.addItem(sensitivity)
        let presets = usesChinese
            ? [("极轻 · 30 g", 30), ("轻 · 40 g", 40), ("默认 · 50 g", 50), ("稳妥 · 60 g", 60), ("防误触 · 80 g", 80)]
            : [("Very light · 30 g", 30), ("Light · 40 g", 40), ("Default · 50 g", 50), ("Steady · 60 g", 60), ("Guarded · 80 g", 80)]
        for (title, value) in presets {
            let item = NSMenuItem(title: title, action: #selector(selectThreshold(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.indentationLevel = 1
            thresholdItems.append(item)
            menu.addItem(item)
        }

        // HAPTIC STRENGTH (fork addition): the synthetic click's waveform —
        // Low = actuation 3 (weak), Medium = 4, High = 6 (strong).
        let strength = NSMenuItem(title: localized("Haptic strength", "触感强度"), action: nil, keyEquivalent: "")
        strength.isEnabled = false
        menu.addItem(strength)
        let strengths = usesChinese
            ? [("低", 3), ("中", 4), ("高", 6)]
            : [("Low", 3), ("Medium", 4), ("High", 6)]
        for (title, value) in strengths {
            let item = NSMenuItem(title: title, action: #selector(selectHapticStrength(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.indentationLevel = 1
            hapticStrengthItems.append(item)
            menu.addItem(item)
        }

        loginItem = NSMenuItem(title: localized("Launch at login", "登录时自动启动"), action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        #if FRAME_RECORDING
            // DEBUG BUILD ONLY: the frame recorder is compiled in and
            // always on, writing every frame/event/output to
            // ~/Library/Logs/SilentLightTrackpad/ as JSON Lines for
            // replay through the test suite.
            menu.addItem(.separator())
            let recordingItem = NSMenuItem(title: localized("Frame recording: ON (debug build)", "帧录制：开（调试版）"), action: nil, keyEquivalent: "")
            recordingItem.isEnabled = false
            menu.addItem(recordingItem)
            let openRecordings = NSMenuItem(title: localized("Open Recordings Folder", "打开录制文件夹"), action: #selector(openRecordingsFolder), keyEquivalent: "")
            openRecordings.target = self
            menu.addItem(openRecordings)
        #endif

        menu.addItem(.separator())
        let permission = NSMenuItem(title: localized("Open Accessibility Settings…", "打开辅助功能设置…"), action: #selector(openAccessibility), keyEquivalent: "")
        permission.target = self
        menu.addItem(permission)
        let restore = NSMenuItem(title: localized("Restore everything and quit…", "一切还原并退出…"), action: #selector(restoreEverythingAndQuit), keyEquivalent: "")
        restore.target = self
        menu.addItem(restore)
        let quit = NSMenuItem(title: localized("Quit (keep settings)", "退出（保留当前设置）"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        refreshMenu()
    }

    private var wantsLightClick: Bool {
        UserDefaults.standard.bool(forKey: lightClickKey)
    }

    private var isRestorePending: Bool {
        UserDefaults.standard.bool(forKey: restorePendingKey)
    }

    private func configureDefaultLaunchAtLoginIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: launchAtLoginConfiguredKey) == nil else {
            refreshLoginItem()
            return
        }
        if setLaunchAtLogin(true) {
            defaults.set(true, forKey: launchAtLoginConfiguredKey)
        }
        refreshLoginItem()
    }

    @discardableResult
    private func setLaunchAtLogin(_ enabled: Bool, showErrors: Bool = false) -> Bool {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled, service.status != .requiresApproval {
                    try service.register()
                }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
            }
            return true
        } catch {
            if showErrors {
                showAlert(
                    title: localized("Launch at login needs attention", "登录自启需要处理"),
                    message: localized(
                        "Enable Silent Light Trackpad in System Settings → General → Login Items.",
                        "请在“系统设置 → 通用 → 登录项”中允许 Silent Light Trackpad。"
                    )
                )
            }
            return false
        }
    }

    private func refreshLoginItem() {
        guard loginItem != nil else { return }
        let status = SMAppService.mainApp.status
        loginItem.state = status == .enabled ? .on : (status == .requiresApproval ? .mixed : .off)
        if status == .requiresApproval {
            loginItem.title = localized("Launch at login: approval required", "登录时自动启动：需要批准")
        } else {
            loginItem.title = localized("Launch at login", "登录时自动启动")
        }
    }

    private func applyConfiguration(showErrors: Bool) {
        defer { refreshMenu() }
        guard applyHapticsOff() else {
            if showErrors {
                showAlert(
                    title: localized("Could not disable haptics", "无法关闭触感"),
                    message: localized("No click settings were changed. Try reopening the app.", "点击设置未被更改，请尝试重新打开应用。")
                )
            }
            return
        }
        guard wantsLightClick else { return }
        guard engine.start() else {
            if showErrors { showPermissionHelp() }
            return
        }
    }

    private func installResilienceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            center.addObserver(self, selector: #selector(recoverAfterSystemTransition(_:)), name: name, object: nil)
        }
        // Touch frames stop mid-press with no "all lifted" frame: let go
        // of anything held so apps aren't left with a held button.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self, selector: #selector(releaseForSystemTransition(_:)), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(releaseForSystemTransition(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil
        )
    }

    @objc private func releaseForSystemTransition(_ notification: Notification) {
        engine.core.reset()
    }

    @objc private func recoverAfterSystemTransition(_ notification: Notification) {
        engine.core.reset()
        guard !isRestorePending else {
            refreshMenu()
            return
        }
        if wantsLightClick, !engine.isRunning, AXIsProcessTrusted() {
            applyConfiguration(showErrors: false)
        } else {
            _ = applyHapticsOff()
            refreshMenu()
        }
    }

    private func requireApplicationsInstallation() -> Bool {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        guard bundlePath.hasPrefix("/Applications/") else {
            showAlert(
                title: localized("Move to Applications", "请移到“应用程序”文件夹"),
                message: localized(
                    "Move Silent Light Trackpad to Applications before opening it. This keeps launch at login and Accessibility permission tied to one copy.",
                    "请先把 Silent Light Trackpad 移到“应用程序”文件夹再打开，避免登录项和辅助功能权限指向不同副本。"
                )
            )
            NSApp.terminate(nil)
            return false
        }
        return true
    }

    private func becomeOnlyInstance() -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return true }
        let currentPID = NSRunningApplication.current.processIdentifier
        guard let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: { $0.processIdentifier != currentPID }) else { return true }
        existing.activate()
        NSApp.terminate(nil)
        return false
    }

    private func configureCallbacks() {
        engine.onPressureChange = { [weak self] pressure in
            let format = self?.localized("Current pressure: %.0f g", "当前压力：%.0f g") ?? "%.0f g"
            self?.pressureItem.title = String(format: format, pressure)
        }
        engine.onStateChange = { [weak self] _ in self?.refreshMenu() }
    }

    private func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    private func applyHapticsOff() -> Bool {
        haptics.setEnabled(false)
    }

    @discardableResult
    private func restoreSystemTapToClick() -> Bool {
        TapToClickSetting(store: UserDefaults.standard, preferences: SystemTrackpadPreferences()).restore()
    }

    private func refreshMenu() {
        if wantsLightClick {
            enabledItem?.state = engine.isRunning ? .on : .mixed
            enabledItem?.title = engine.isRunning
                ? localized("Light-pressure click", "轻压点击")
                : localized("Light-pressure click: Accessibility required", "轻压点击：需要辅助功能权限")
        } else {
            enabledItem?.state = .off
            enabledItem?.title = localized("Light-pressure click", "轻压点击")
        }
        hapticsItem?.title = localized("Click haptic feedback", "点击触感反馈")
        hapticsItem?.state = haptics.clickHapticEnabled ? .on : .off
        hapticsItem?.isEnabled = true
        for item in thresholdItems { item.state = item.tag == Int(engine.threshold) ? .on : .off }
        for item in hapticStrengthItems { item.state = item.tag == Int(haptics.clickActuationID) ? .on : .off }
        refreshLoginItem()
    }

    @objc private func toggleEnabled() {
        let shouldEnable = !wantsLightClick
        if !shouldEnable {
            engine.stop()
            UserDefaults.standard.set(false, forKey: lightClickKey)
        } else {
            UserDefaults.standard.removeObject(forKey: restorePendingKey)
            UserDefaults.standard.set(true, forKey: lightClickKey)
            applyConfiguration(showErrors: true)
        }
        refreshMenu()
    }

    /// HAPTIC FORK CHANGE: the haptics menu item can now actually be toggled.
    /// ON = synthetic haptic fires at the light-click threshold (system
    /// actuations stay off, so there is no late/heavy native click).
    /// OFF = upstream behaviour, a fully silent light click.
    @objc private func toggleClickHaptic() {
        haptics.clickHapticEnabled.toggle()
        if haptics.clickHapticEnabled {
            // One sample press-phase pulse so the change can be felt at once.
            haptics.actuateClick(down: true)
        }
        refreshMenu()
    }

    @objc private func selectThreshold(_ sender: NSMenuItem) {
        engine.threshold = Float(sender.tag)
        refreshMenu()
    }

    /// HAPTIC STRENGTH (fork addition): Low = waveform 3 (weak),
    /// Medium = 4, High = 6 (strong). Fires one sample press-phase pulse
    /// at the new strength so the change can be felt immediately
    /// (actuateClick no-ops when the haptic toggle is off).
    @objc private func selectHapticStrength(_ sender: NSMenuItem) {
        haptics.clickActuationID = Int32(sender.tag)
        haptics.actuateClick(down: true)
        refreshMenu()
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        let status = SMAppService.mainApp.status
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        let shouldEnable = status != .enabled
        if setLaunchAtLogin(shouldEnable, showErrors: true) {
            UserDefaults.standard.set(true, forKey: launchAtLoginConfiguredKey)
        }
        refreshLoginItem()
    }

    #if FRAME_RECORDING
        @objc private func openRecordingsFolder() {
            if let url = engine.recordingURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    #endif

    @objc private func openAccessibility() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func restoreEverythingAndQuit() {
        let alert = NSAlert()
        alert.messageText = localized("Restore all system settings?", "还原全部系统设置？")
        alert.informativeText = localized(
            "This restores trackpad haptics and your original Tap to click setting, disables launch at login, resets the pressure preset, and quits the app.",
            "这会恢复触控板触感和原来的“轻点来点按”，关闭登录自启，重置力度选项，然后退出应用。"
        )
        alert.addButton(withTitle: localized("Restore and quit", "还原并退出"))
        alert.addButton(withTitle: localized("Cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        engine.stop()
        UserDefaults.standard.set(true, forKey: restorePendingKey)
        UserDefaults.standard.set(false, forKey: lightClickKey)
        var failures: [String] = []
        if !haptics.setEnabled(true) {
            failures.append(localized("trackpad haptics", "触控板触感"))
        }
        if !restoreSystemTapToClick() {
            failures.append(localized("Tap to click", "轻点来点按"))
        }
        if setLaunchAtLogin(false) {
            UserDefaults.standard.set(true, forKey: launchAtLoginConfiguredKey)
        } else {
            failures.append(localized("launch at login", "登录自启"))
        }
        guard failures.isEmpty else {
            refreshMenu()
            showAlert(
                title: localized("Some settings could not be restored", "部分设置未能还原"),
                message: localized("Not restored: ", "未还原：") + failures.joined(separator: localized(", ", "、"))
                    + localized(". Successful items remain restored; you can retry the failed items.", "。成功项目保持还原状态，可以再次重试失败项目。")
            )
            return
        }
        UserDefaults.standard.removeObject(forKey: "pressureThreshold")
        UserDefaults.standard.removeObject(forKey: lightClickKey)
        UserDefaults.standard.removeObject(forKey: restorePendingKey)
        NSApp.terminate(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func showPermissionHelp() {
        showAlert(
            title: localized("Accessibility permission required", "需要辅助功能权限"),
            message: localized(
                "Allow Silent Light Trackpad to control clicks, then return to the app. It will start automatically.",
                "请允许 Silent Light Trackpad 控制点击，然后返回应用；它会自动开始工作。"
            )
        )
        openAccessibility()
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

/// macOS's Tap to click preference, through /usr/bin/defaults.
private final class SystemTrackpadPreferences: TrackpadPreferences {
    func readTapToClick() -> Bool? {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = ["read", "com.apple.AppleMultitouchTrackpad", "Clicking"]
        task.standardOutput = output
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
            // A missing key means the system default (Tap to click off).
            guard task.terminationStatus == 0 else { return false }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return value == "1" || value.lowercased() == "true"
        } catch {
            return nil
        }
    }

    func writeTapToClick(_ enabled: Bool) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = ["write", "com.apple.AppleMultitouchTrackpad", "Clicking", "-bool", enabled ? "true" : "false"]
        do {
            try task.run()
        } catch {
            return false
        }
        task.waitUntilExit()
        return task.terminationStatus == 0 && readTapToClick() == enabled
    }
}
