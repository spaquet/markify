import Foundation
import Testing
@testable import MarkifyMarkdown

@Suite struct SharedSettingsTests {
    @Test func builtInFontsKeepTheirStacksAndAnyOtherNameFallsBackToNewYork() {
        #expect(SharedSettings.proseFontCSS("New York") == "ui-serif,\"New York\",Georgia,serif")
        #expect(SharedSettings.proseFontCSS("SF Pro") == "system-ui,-apple-system,sans-serif")
        #expect(SharedSettings.proseFontCSS("Iowan Old Style") == "\"Iowan Old Style\",ui-serif,\"New York\",Georgia,serif")
    }

    @Test func aFontNameCannotBreakOutOfTheStyleElement() {
        let css = SharedSettings.proseFontCSS("Evil\";}</style><script>alert(1)</script>")
        #expect(!css.contains("<") && !css.contains(">") && !css.contains(";"))
        #expect(css.hasPrefix("\"Evilstylescriptalert(1)script\","))
        #expect(SharedSettings.proseFontCSS("<>;{}") == "ui-serif,\"New York\",Georgia,serif")
    }

    @Test func migrationCopiesTheOldChoiceOnceAndNeverOverwrites() throws {
        let old = try #require(UserDefaults(suiteName: "test.old.\(UUID().uuidString)"))
        let new = try #require(UserDefaults(suiteName: "test.new.\(UUID().uuidString)"))
        old.set("Charter", forKey: SharedSettings.proseFontKey)
        SharedSettings.migrateProseFont(from: old, to: new)
        #expect(new.string(forKey: SharedSettings.proseFontKey) == "Charter")
        old.set("Georgia", forKey: SharedSettings.proseFontKey)
        SharedSettings.migrateProseFont(from: old, to: new)
        #expect(new.string(forKey: SharedSettings.proseFontKey) == "Charter")
    }
}
