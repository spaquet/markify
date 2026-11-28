import Foundation

/// Settings the app shares with its Quick Look extension. The extension is sandboxed and cannot read the app's own
/// preferences, so values it needs live in an App Group both targets declare (team-ID prefixed, which macOS accepts
/// outside the App Store without a registered group).
public enum SharedSettings {
    public static let groupIdentifier = "342L82G5GB.com.stephanepaquet.Markify"
    public static let proseFontKey = "proseFont"
    public static let newYork = "New York"
    public static let sfPro = "SF Pro"

    /// The shared defaults; the app's own defaults if the group is unavailable (tests, unsigned builds).
    nonisolated(unsafe) public static let store: UserDefaults = UserDefaults(suiteName: groupIdentifier) ?? .standard

    /// Copies the prose font chosen before the shared store existed, once.
    public static func migrateProseFont(from old: UserDefaults = .standard, to new: UserDefaults = store) {
        guard old !== new, new.object(forKey: proseFontKey) == nil, let value = old.string(forKey: proseFontKey) else { return }
        new.set(value, forKey: proseFontKey)
    }

    /// The prose font for a preview's CSS `font-family`. A family name is quoted and stripped of anything that could
    /// end the string, the declaration or the `<style>` element, and always falls back to New York's serif stack.
    public static func proseFontCSS(_ name: String) -> String {
        let serif = "ui-serif,\"New York\",Georgia,serif"
        switch name {
        case sfPro: return "system-ui,-apple-system,sans-serif"
        case newYork, "": return serif
        default:
            let safe = String(name.unicodeScalars.filter { scalar in
                !CharacterSet.controlCharacters.contains(scalar) && !"\"'\\<>{};&/@".unicodeScalars.contains(scalar)
            }).trimmingCharacters(in: .whitespaces)
            return safe.isEmpty ? serif : "\"\(safe)\",\(serif)"
        }
    }
}
