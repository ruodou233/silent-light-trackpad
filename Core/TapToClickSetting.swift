import Foundation

/// Reads and writes macOS's Tap to click for the built-in trackpad
/// (`com.apple.AppleMultitouchTrackpad Clicking`). A write lands in
/// the preference at once but reaches the driver only at the next
/// login, so a wrong write shows up as a bug after a reboot.
public protocol TrackpadPreferences: AnyObject {
    /// nil when the preference cannot be read.
    func readTapToClick() -> Bool?
    /// True when the write succeeded and reads back as `enabled`.
    func writeTapToClick(_ enabled: Bool) -> Bool
}

/// The app's own key-value store (UserDefaults in the app).
public protocol SettingsStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension UserDefaults: SettingsStore {}

/// The app never turns Tap to click off: the engine leaves light taps
/// to macOS. Builds up to 0.5.0 did turn it off at start and saved the
/// user's value under `originalKey`; `restore()` puts that value back.
public struct TapToClickSetting {
    public static let originalKey = "originalTapToClick"

    let store: SettingsStore
    let preferences: TrackpadPreferences

    public init(store: SettingsStore, preferences: TrackpadPreferences) {
        self.store = store
        self.preferences = preferences
    }

    /// Undoes an older build's write. Those builds wrote Tap to click
    /// off only when the user had it on, so the only thing to undo is
    /// an original `true` that still reads off; any other state is the
    /// user's own choice and is left alone. Returns false when the
    /// preference can't be read or written; the saved value is kept so
    /// the next call retries.
    @discardableResult
    public func restore() -> Bool {
        guard let original = store.object(forKey: Self.originalKey) as? Bool else { return true }
        if original {
            guard let current = preferences.readTapToClick() else { return false }
            if !current, !preferences.writeTapToClick(true) { return false }
        }
        store.removeObject(forKey: Self.originalKey)
        return true
    }
}
