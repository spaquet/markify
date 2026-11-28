import Foundation
import Testing
import AppKit
@testable import Markify

@MainActor struct ProseFontTests {
    @Test func builtInChoicesKeepTheirDesigns() {
        let newYork = EditorTheme(proseFont: "New York").prose(18)
        let sfPro = EditorTheme(proseFont: "SF Pro").prose(18)
        #expect(sfPro.fontName == NSFont.systemFont(ofSize: 18).fontName)
        #expect(newYork.fontName != sfPro.fontName)
        #expect(newYork.fontDescriptor.object(forKey: .name) != nil)
    }

    @Test func anInstalledFamilyIsUsedWithBoldAndItalicOnTop() throws {
        let family = try #require(EditorTheme.installedFamilies.first { $0 == "Georgia" } ?? EditorTheme.installedFamilies.first)
        let theme = EditorTheme(proseFont: family)
        #expect(theme.prose(18).familyName == family)
        #expect(theme.prose(18, bold: true).fontDescriptor.symbolicTraits.contains(.bold) || theme.prose(18, bold: true).fontName != theme.prose(18).fontName)
        #expect(theme.prose(18, italic: true).familyName == family)
        #expect(theme.prose(36).pointSize == 36)
    }

    @Test func aMissingFamilyFallsBackToNewYorkAndIsNotOffered() {
        #expect(!EditorTheme.isAvailable(proseFont: "No Such Font Family"))
        #expect(EditorTheme(proseFont: "No Such Font Family").prose(18).fontName == EditorTheme(proseFont: "New York").prose(18).fontName)
        #expect(!EditorTheme.installedFamilies.contains("New York") && !EditorTheme.installedFamilies.contains("SF Pro"))
        #expect(EditorTheme.installedFamilies.allSatisfy { !$0.hasPrefix(".") })
    }
}
