import Foundation
import Testing
@testable import LightClickCore

// Tap to click (`com.apple.AppleMultitouchTrackpad Clicking`) safety.
// A wrong write lands in the preference at once but reaches the trackpad
// driver only at the next login, so every sequence here ends with
// "after reboot, does a tap click iff the user's own choice says so?".
//
// `AppSim` mirrors the Tap to click call paths of Sources/AppDelegate.swift
// (that target is AppKit and cannot be linked into tests); the line numbers
// in its comments say which code each method copies. Keep them in sync.

// MARK: - Fakes

/// In-memory UserDefaults.
private final class MemoryStore: SettingsStore {
    var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}

/// macOS's Tap to click: the stored preference, plus the driver value that
/// takes the stored value only at login.
private final class FakeMac: TrackpadPreferences {
    /// The preference; nil = key missing (macOS default: off).
    var stored: Bool?
    /// What a tap does right now.
    private(set) var driver: Bool
    /// The user's own choice: their value before the app, or the last one set in System Settings.
    private(set) var userChoice: Bool
    var readFails = false
    /// `defaults write` fails: nothing stored.
    var writeFails = false
    /// `defaults write` exits 0 but the value does not stick, so it reads back wrong.
    var writeIgnored = false
    /// The write lands but reading it back fails.
    var readbackFails = false
    private(set) var appWrites: [Bool] = []
    /// App writes that differed from the user's choice at that moment.
    private(set) var unchosenWrites: [Bool] = []

    init(_ stored: Bool?) {
        self.stored = stored
        driver = stored ?? false
        userChoice = stored ?? false
    }

    func readTapToClick() -> Bool? { readFails ? nil : (stored ?? false) }

    func writeTapToClick(_ enabled: Bool) -> Bool {
        appWrites.append(enabled)
        if enabled != userChoice { unchosenWrites.append(enabled) }
        guard !writeFails else { return false }
        if !writeIgnored { stored = enabled }
        if readbackFails { return false }
        return readTapToClick() == enabled // as SystemTrackpadPreferences does
    }

    /// An older build's `defaults write`: the damage already done, not an app write under test.
    func legacyWrite(_ enabled: Bool) { stored = enabled }

    /// System Settings stores the value and applies it to the driver at once.
    func userSets(_ enabled: Bool) {
        stored = enabled
        driver = enabled
        userChoice = enabled
    }

    func clearFaults() { readFails = false; writeFails = false; writeIgnored = false; readbackFails = false }

    /// Reboots and reports whether a tap clicks at login.
    func reboot() -> Bool {
        driver = stored ?? false
        return driver
    }
}

/// Builds up to 0.5.0 at each start, once the engine started
/// (`temporarilyDisableSystemTapToClick` at git HEAD).
private func runOldBuild(_ store: MemoryStore, _ mac: FakeMac) {
    if store.object(forKey: TapToClickSetting.originalKey) != nil {
        mac.legacyWrite(false)
        return
    }
    guard let original = mac.readTapToClick() else { return }
    if original { mac.legacyWrite(false) }
    store.set(original, forKey: TapToClickSetting.originalKey)
}

/// Sources/AppDelegate.swift, Tap to click paths only.
private final class AppSim {
    let store: MemoryStore
    let mac: FakeMac
    var accessibility = true
    var hapticsOffWorks = true
    private(set) var running = false
    private(set) var engineRunning = false
    private(set) var launchAtLogin = true

    init(_ store: MemoryStore, _ mac: FakeMac) {
        self.store = store
        self.mac = mac
    }

    /// main.swift registers `lightClickEnabled: true`.
    var wantsLightClick: Bool { store.object(forKey: "lightClickEnabled") as? Bool ?? true }
    var isRestorePending: Bool { store.object(forKey: "restorePending") as? Bool ?? false }
    var savedOriginal: Bool? { store.object(forKey: TapToClickSetting.originalKey) as? Bool }

    private func restoreSystemTapToClick() -> Bool {
        TapToClickSetting(store: store, preferences: mac).restore()
    }

    /// applicationDidFinishLaunching (:31-50); a second copy quits in becomeOnlyInstance (:33).
    func launch(anotherCopyRunning: Bool = false) {
        guard !anotherCopyRunning else { return }
        running = true
        engineRunning = false
        _ = restoreSystemTapToClick() // :38, before every other gate
        if !isRestorePending { applyConfiguration() }
    }

    /// applyConfiguration (:225-241): no Tap to click any more.
    func applyConfiguration() {
        guard hapticsOffWorks else { return }
        guard wantsLightClick else { return }
        guard accessibility else { return } // engine.start()
        engineRunning = true
    }

    /// applicationDidBecomeActive (:52-62); recoverAfterSystemTransition (:250-260) has the same gate.
    func becomeActive() {
        guard running, !isRestorePending else { return }
        if wantsLightClick, !engineRunning, accessibility { applyConfiguration() }
    }

    func wake() { becomeActive() }

    /// toggleEnabled (:331-342): no Tap to click any more.
    func toggleLightClick() {
        if wantsLightClick {
            engineRunning = false
            store.set(false, forKey: "lightClickEnabled")
        } else {
            store.removeObject(forKey: "restorePending")
            store.set(true, forKey: "lightClickEnabled")
            applyConfiguration()
        }
    }

    /// restoreEverythingAndQuit (:398-437), haptics and launch at login succeeding.
    @discardableResult
    func restoreEverythingAndQuit() -> Bool {
        engineRunning = false
        store.set(true, forKey: "restorePending")
        store.set(false, forKey: "lightClickEnabled")
        launchAtLogin = false
        guard restoreSystemTapToClick() else { return false } // "Some settings could not be restored"
        store.removeObject(forKey: "pressureThreshold")
        store.removeObject(forKey: "lightClickEnabled")
        store.removeObject(forKey: "restorePending")
        quit()
        return true
    }

    func quit() {
        running = false
        engineRunning = false
    }

    /// Quit, reboot, report whether a tap clicks at login, then launch at login.
    func rebootAndLogin() -> Bool {
        quit()
        let taps = mac.reboot()
        if launchAtLogin { launch() }
        return taps
    }
}

private enum Pref: String, CaseIterable, Sendable {
    case on, off, missing
    var stored: Bool? {
        switch self {
        case .on: true
        case .off: false
        case .missing: nil
        }
    }
}

/// A Mac where an older build ran once (and the user rebooted under it if asked).
private func upgradedMac(original: Bool, rebootedUnderOldBuild: Bool = true) -> (MemoryStore, FakeMac) {
    let store = MemoryStore()
    let mac = FakeMac(original)
    runOldBuild(store, mac)
    if rebootedUnderOldBuild {
        _ = mac.reboot()
        runOldBuild(store, mac) // launched at login again
    }
    return (store, mac)
}

// MARK: - TapToClickSetting.restore

struct SettingsTapToClickRestoreTests {
    @Test(arguments: Pref.allCases)
    fileprivate func nothingSavedNeverTouchesPreference(_ pref: Pref) {
        let store = MemoryStore()
        let mac = FakeMac(pref.stored)
        #expect(TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites.isEmpty)
        #expect(mac.stored == pref.stored)
    }

    @Test func savedOnThatReadsOffIsWrittenBackOnceAndForgotten() {
        let (store, mac) = upgradedMac(original: true)
        #expect(mac.stored == false)
        #expect(TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites == [true])
        #expect(mac.stored == true)
        #expect(store.object(forKey: TapToClickSetting.originalKey) == nil)
    }

    @Test func savedOnWithTapToClickAlreadyOnIsForgottenWithoutWrite() {
        let (store, mac) = upgradedMac(original: true)
        mac.userSets(true)
        #expect(TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites.isEmpty)
        #expect(store.object(forKey: TapToClickSetting.originalKey) == nil)
    }

    /// Older builds never wrote when the user had it off, so whatever it reads now is the user's.
    @Test(arguments: [true, false])
    func savedOffIsForgottenWithoutWrite(_ current: Bool) {
        let (store, mac) = upgradedMac(original: false)
        if current { mac.userSets(true) }
        #expect(TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites.isEmpty)
        #expect(mac.stored == current)
        #expect(store.object(forKey: TapToClickSetting.originalKey) == nil)
    }

    @Test func failedWriteKeepsSavedValueForRetry() {
        let (store, mac) = upgradedMac(original: true)
        mac.writeFails = true
        #expect(!TapToClickSetting(store: store, preferences: mac).restore())
        #expect(store.object(forKey: TapToClickSetting.originalKey) as? Bool == true)
        #expect(mac.stored == false)
    }

    @Test func writeThatReadsBackWrongKeepsSavedValue() {
        let (store, mac) = upgradedMac(original: true)
        mac.writeIgnored = true
        #expect(!TapToClickSetting(store: store, preferences: mac).restore())
        #expect(store.object(forKey: TapToClickSetting.originalKey) as? Bool == true)
    }

    @Test func unreadablePreferenceWritesNothingAndKeepsSavedValue() {
        let (store, mac) = upgradedMac(original: true)
        mac.readFails = true
        #expect(!TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites.isEmpty)
        #expect(store.object(forKey: TapToClickSetting.originalKey) as? Bool == true)
    }

    @Test func writeThatLandsButCannotBeReadBackKeepsSavedValue() {
        let (store, mac) = upgradedMac(original: true)
        mac.readbackFails = true
        #expect(!TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.stored == true)
        #expect(store.object(forKey: TapToClickSetting.originalKey) as? Bool == true)
    }

    @Test func retryAfterFailureRestoresAndForgets() {
        let (store, mac) = upgradedMac(original: true)
        let setting = TapToClickSetting(store: store, preferences: mac)
        mac.writeFails = true
        #expect(!setting.restore())
        mac.writeFails = false
        #expect(setting.restore())
        #expect(mac.stored == true)
        #expect(store.object(forKey: TapToClickSetting.originalKey) == nil)
    }

    @Test func secondRestoreAfterSuccessWritesNothing() {
        let (store, mac) = upgradedMac(original: true)
        let setting = TapToClickSetting(store: store, preferences: mac)
        #expect(setting.restore())
        #expect(setting.restore())
        #expect(mac.appWrites == [true])
    }

    @Test func nonBoolSavedValueWritesNothing() {
        let store = MemoryStore()
        store.set("true", forKey: TapToClickSetting.originalKey)
        let mac = FakeMac(false)
        #expect(TapToClickSetting(store: store, preferences: mac).restore())
        #expect(mac.appWrites.isEmpty)
    }

    @Test func originalKeyMatchesOlderBuilds() {
        #expect(TapToClickSetting.originalKey == "originalTapToClick")
    }

    @Test func restoreLeavesOtherSettingsAlone() {
        let (store, mac) = upgradedMac(original: true)
        store.set(false, forKey: "lightClickEnabled")
        store.set(true, forKey: "restorePending")
        store.set(40, forKey: "pressureThreshold")
        TapToClickSetting(store: store, preferences: mac).restore()
        #expect(store.values.count == 3)
        #expect(store.object(forKey: "lightClickEnabled") as? Bool == false)
        #expect(store.object(forKey: "restorePending") as? Bool == true)
        #expect(store.object(forKey: "pressureThreshold") as? Int == 40)
    }
}

// MARK: - Real UserDefaults

struct SettingsTapToClickUserDefaultsTests {
    @Test(arguments: [true, false])
    func boolSavedByOlderBuildIsRestoredAndRemoved(_ original: Bool) throws {
        let suite = "SettingsTapToClickTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(original, forKey: "originalTapToClick") // what builds up to 0.5.0 did
        let mac = FakeMac(false)
        #expect(TapToClickSetting(store: defaults, preferences: mac).restore())
        #expect(mac.appWrites == (original ? [true] : []))
        #expect(defaults.object(forKey: "originalTapToClick") == nil)
    }
}

// MARK: - Sequences ending in a reboot

struct SettingsTapToClickRebootTests {
    @Test(arguments: Pref.allCases)
    fileprivate func freshInstallNeverChangesTapToClick(_ pref: Pref) {
        let mac = FakeMac(pref.stored)
        let app = AppSim(MemoryStore(), mac)
        app.launch()
        #expect(app.rebootAndLogin() == (pref.stored ?? false))
        #expect(app.rebootAndLogin() == (pref.stored ?? false))
        #expect(mac.appWrites.isEmpty)
        #expect(mac.stored == pref.stored)
    }

    @Test(arguments: [true, false], [true, false])
    func upgradeRestoresTheUsersOriginal(original: Bool, rebootedUnderOldBuild: Bool) {
        let (store, mac) = upgradedMac(original: original, rebootedUnderOldBuild: rebootedUnderOldBuild)
        if original, rebootedUnderOldBuild { #expect(mac.driver == false) } // the reported bug
        let app = AppSim(store, mac)
        app.launch()
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == original)
    }

    @Test(arguments: [true, false])
    func upgradeThenStartRebootStartWritesOnce(_ original: Bool) {
        let (store, mac) = upgradedMac(original: original)
        let app = AppSim(store, mac)
        app.launch()
        #expect(app.rebootAndLogin() == original)
        #expect(app.rebootAndLogin() == original)
        #expect(mac.appWrites == (original ? [true] : []))
    }

    @Test(arguments: [true, false])
    func togglingLightClickOffAndOnOnFreshInstallWritesNothing(_ choice: Bool) {
        let mac = FakeMac(choice)
        let app = AppSim(MemoryStore(), mac)
        app.launch()
        app.toggleLightClick()
        #expect(!app.wantsLightClick)
        #expect(app.rebootAndLogin() == choice)
        app.toggleLightClick()
        #expect(app.wantsLightClick)
        #expect(app.rebootAndLogin() == choice)
        #expect(mac.appWrites.isEmpty)
    }

    @Test(arguments: [true, false])
    func togglingLightClickAfterUpgradeKeepsRestoredValue(_ original: Bool) {
        let (store, mac) = upgradedMac(original: original)
        let app = AppSim(store, mac)
        app.launch()
        app.toggleLightClick()
        #expect(app.rebootAndLogin() == original)
        app.toggleLightClick()
        #expect(app.rebootAndLogin() == original)
        #expect(mac.appWrites == (original ? [true] : []))
    }

    @Test func toggleOffWhileRestoreIsPendingSwitchesOffAndNextStartRetries() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        mac.writeFails = true
        app.launch()
        app.toggleLightClick()
        #expect(!app.wantsLightClick)
        #expect(mac.appWrites == [true]) // only the failed launch attempt
        #expect(app.savedOriginal == true)
        mac.writeFails = false
        app.quit()
        app.launch() // light click is off now; the restore still runs
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }

    @Test(arguments: [true, false])
    func restoreEverythingOnFreshInstallWritesNothing(_ choice: Bool) {
        let mac = FakeMac(choice)
        let app = AppSim(MemoryStore(), mac)
        app.launch()
        #expect(app.restoreEverythingAndQuit())
        #expect(app.rebootAndLogin() == choice)
        #expect(!app.running) // launch at login is off now
        #expect(mac.appWrites.isEmpty)
    }

    @Test func restoreEverythingRestoresOriginalAfterFailedStart() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        mac.writeFails = true
        app.launch()
        mac.writeFails = false
        #expect(app.restoreEverythingAndQuit())
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }

    @Test func failedRestoreEverythingRetriedFromMenuRestoresOriginal() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        mac.writeFails = true
        app.launch()
        #expect(!app.restoreEverythingAndQuit())
        mac.writeFails = false
        #expect(app.restoreEverythingAndQuit())
        #expect(app.rebootAndLogin() == true)
    }

    @Test func failedRestoreEverythingIsRetriedAtNextLaunch() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        mac.writeFails = true
        app.launch()
        #expect(!app.restoreEverythingAndQuit())
        mac.writeFails = false
        app.quit()
        app.launch()
        #expect(app.isRestorePending)
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }

    @Test func secondCopyQuitsWithoutTouchingTapToClick() {
        let (store, mac) = upgradedMac(original: true)
        let first = AppSim(store, mac)
        mac.writeFails = true
        first.launch() // leaves the saved value pending
        mac.writeFails = false
        AppSim(store, mac).launch(anotherCopyRunning: true)
        #expect(mac.appWrites == [true])
        #expect(first.savedOriginal == true)
    }

    @Test func twoCopiesRacingPastSingleInstanceCheckRestoreOnce() {
        let (store, mac) = upgradedMac(original: true)
        AppSim(store, mac).launch()
        AppSim(store, mac).launch()
        #expect(mac.appWrites == [true])
        #expect(mac.reboot() == true)
    }

    fileprivate enum Fault: String, CaseIterable, Sendable { case writeFails, writeIgnored, unreadable, readbackFails }

    @Test(arguments: Fault.allCases)
    fileprivate func failedWriteAtStartIsRetriedNextStart(_ fault: Fault) {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        switch fault {
        case .writeFails: mac.writeFails = true
        case .writeIgnored: mac.writeIgnored = true
        case .unreadable: mac.readFails = true
        case .readbackFails: mac.readbackFails = true
        }
        app.launch()
        #expect(app.savedOriginal == true)
        #expect(mac.appWrites == (fault == .unreadable ? [] : [true]))
        // A reboot before the retry shows only what reached the preference.
        #expect(app.rebootAndLogin() == (fault == .readbackFails))
        mac.clearFaults()
        app.quit()
        app.launch()
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
        #expect(mac.unchosenWrites.isEmpty)
    }

    @Test func unreadablePreferenceOnFreshInstallChangesNothing() {
        let mac = FakeMac(true)
        mac.readFails = true
        let app = AppSim(MemoryStore(), mac)
        app.launch()
        app.toggleLightClick()
        app.toggleLightClick()
        #expect(app.rebootAndLogin() == true)
        #expect(mac.appWrites.isEmpty)
    }

    fileprivate enum AppPath: String, CaseIterable, Sendable {
        case wake, becomeActive, toggleOff, toggleOffThenOn, restoreEverything, relaunch
    }

    @Test(arguments: AppPath.allCases)
    fileprivate func userTurningTapToClickOnWhileAppRunsIsNotFought(_ path: AppPath) {
        let mac = FakeMac(false)
        let app = AppSim(MemoryStore(), mac)
        app.launch()
        mac.userSets(true)
        switch path {
        case .wake: app.wake()
        case .becomeActive: app.becomeActive()
        case .toggleOff: app.toggleLightClick()
        case .toggleOffThenOn: app.toggleLightClick(); app.toggleLightClick()
        case .restoreEverything: app.restoreEverythingAndQuit()
        case .relaunch: app.quit(); app.launch()
        }
        #expect(mac.appWrites.isEmpty)
        #expect(app.rebootAndLogin() == true)
    }

    @Test(arguments: [true, false])
    func userChangeAfterUpgradeIsNotFought(_ newValue: Bool) {
        let (store, mac) = upgradedMac(original: !newValue)
        let app = AppSim(store, mac)
        app.launch()
        mac.userSets(newValue)
        app.wake()
        app.toggleLightClick()
        app.toggleLightClick()
        #expect(app.rebootAndLogin() == newValue)
        #expect(mac.reboot() == newValue)
        #expect(mac.unchosenWrites.isEmpty)
    }

    /// A restore left pending by a failed write; the user then sets Tap to click in System Settings.
    private func pendingRestore() -> (AppSim, FakeMac) {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        mac.writeFails = true
        app.launch()
        mac.writeFails = false
        return (app, mac)
    }

    @Test func userTurningOnWhileRestoreIsPendingIsKeptWithoutWrite() {
        let (app, mac) = pendingRestore()
        mac.userSets(true)
        app.quit()
        app.launch()
        #expect(app.savedOriginal == nil)
        #expect(mac.appWrites == [true]) // only the failed attempt
        #expect(app.rebootAndLogin() == true)
    }

    @Test func userTurningOnThenOffWhileRestoreIsPendingWins() {
        let (app, mac) = pendingRestore()
        mac.userSets(true)
        mac.userSets(false)
        app.quit()
        app.launch()
        // Saved true + reads off is also exactly what the old build's own write leaves.
        withKnownIssue("BUG: a restore still pending writes Tap to click on over an off the user chose since in System Settings") {
            #expect(mac.unchosenWrites.isEmpty)
            #expect(app.rebootAndLogin() == false)
        }
    }

    @Test func userTurnedOnBetweenOldBuildAndUpgradeKeepsIt() {
        let (store, mac) = upgradedMac(original: false)
        mac.userSets(true) // after quitting the old build, before installing the new one
        let app = AppSim(store, mac)
        app.launch()
        #expect(mac.appWrites.isEmpty)
        #expect(app.rebootAndLogin() == true)
    }

    @Test func missingAccessibilityAfterUpgradeStillRestores() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        app.accessibility = false // a new binary often loses the Accessibility grant
        app.launch()
        #expect(!app.engineRunning)
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }

    @Test func lightClickOffAtLaunchStillRestores() {
        let (store, mac) = upgradedMac(original: true)
        store.set(false, forKey: "lightClickEnabled")
        let app = AppSim(store, mac)
        app.launch()
        #expect(!app.engineRunning)
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }

    @Test func hapticsFailureAtStartStillRestores() {
        let (store, mac) = upgradedMac(original: true)
        let app = AppSim(store, mac)
        app.hapticsOffWorks = false
        app.launch()
        #expect(app.savedOriginal == nil)
        #expect(app.rebootAndLogin() == true)
    }
}

// MARK: - Invariant: no app path writes a value the user did not choose

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private enum Start: String, CaseIterable, Sendable {
    case freshOn, freshOff, freshMissing, upgradedFromOn, upgradedFromOff

    func make() -> (MemoryStore, FakeMac) {
        switch self {
        case .freshOn: (MemoryStore(), FakeMac(true))
        case .freshOff: (MemoryStore(), FakeMac(false))
        case .freshMissing: (MemoryStore(), FakeMac(nil))
        case .upgradedFromOn: upgradedMac(original: true)
        case .upgradedFromOff: upgradedMac(original: false)
        }
    }
}

private enum Event: CaseIterable {
    case launch, quit, reboot, wake, becomeActive, toggle, restoreEverything
    case userOn, userOff
    case writeFails, writeIgnored, readFails, readbackFails, clearFaults
    case accessibilityOff, accessibilityOn, hapticsFail, hapticsOK

    static let app: [Event] = [.launch, .quit, .reboot, .wake, .becomeActive, .toggle, .restoreEverything]
    static let user: [Event] = [.userOn, .userOff]
    static let faults: [Event] = [.writeFails, .writeIgnored, .readFails, .readbackFails, .clearFaults,
                                  .accessibilityOff, .accessibilityOn, .hapticsFail, .hapticsOK]
}

/// Runs random sequences (after one launch with everything working, if asked); returns the seeds whose sequence made an unchosen write
/// or left taps wrong after the user's final launch and reboot.
private func fuzz(_ start: Start, events: [Event], cleanFirstLaunch: Bool = false, sequences: Int = 300) -> [UInt64] {
    var failing: [UInt64] = []
    for seed in 1...UInt64(sequences) {
        var rng = SplitMix64(state: seed &* 7919)
        let (store, mac) = start.make()
        let app = AppSim(store, mac)
        if cleanFirstLaunch { app.launch() }
        for _ in 0..<40 {
            switch events.randomElement(using: &rng)! {
            case .launch: app.launch(anotherCopyRunning: app.running)
            case .quit: app.quit()
            case .reboot: _ = app.rebootAndLogin()
            case .wake: app.wake()
            case .becomeActive: app.becomeActive()
            case .toggle: if app.running { app.toggleLightClick() }
            case .restoreEverything: if app.running { app.restoreEverythingAndQuit() }
            case .userOn: mac.userSets(true)
            case .userOff: mac.userSets(false)
            case .writeFails: mac.writeFails = true
            case .writeIgnored: mac.writeIgnored = true
            case .readFails: mac.readFails = true
            case .readbackFails: mac.readbackFails = true
            case .clearFaults: mac.clearFaults()
            case .accessibilityOff: app.accessibility = false
            case .accessibilityOn: app.accessibility = true
            case .hapticsFail: app.hapticsOffWorks = false
            case .hapticsOK: app.hapticsOffWorks = true
            }
        }
        // The user's way out: everything working, start the app afresh, retry a pending restore as the alert says.
        mac.clearFaults()
        app.accessibility = true
        app.hapticsOffWorks = true
        app.quit()
        app.launch()
        if app.isRestorePending { app.restoreEverythingAndQuit() }
        app.quit()
        if !mac.unchosenWrites.isEmpty || mac.reboot() != mac.userChoice { failing.append(seed) }
    }
    return failing
}

struct SettingsTapToClickInvariantTests {
    @Test(arguments: Start.allCases)
    fileprivate func noUnchosenWriteUnderFaults(_ start: Start) {
        let failing = fuzz(start, events: Event.app + Event.faults)
        #expect(failing.isEmpty, "failing seeds: \(failing.prefix(5))")
    }

    @Test(arguments: Start.allCases)
    fileprivate func noUnchosenWriteWhenUserChangesTapToClick(_ start: Start) {
        let failing = fuzz(start, events: Event.app + Event.user, cleanFirstLaunch: true)
        #expect(failing.isEmpty, "failing seeds: \(failing.prefix(5))")
    }

    @Test(arguments: Start.allCases)
    fileprivate func noUnchosenWriteUnderFaultsAndUserChanges(_ start: Start) {
        let failing = fuzz(start, events: Event.allCases)
        // Only a saved true can be left pending; see userTurningOnThenOffWhileRestoreIsPendingWins.
        withKnownIssue("BUG: a restore still pending writes Tap to click on over an off the user chose since in System Settings") {
            #expect(failing.isEmpty, "failing seeds: \(failing.prefix(5))")
        } when: {
            start == .upgradedFromOn
        }
    }
}
