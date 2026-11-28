import Foundation
import Testing
import AppKit
@testable import Markify

@MainActor struct LinkEditingTests {
    @Test func addingALinkWrapsTheSelectionAndEncodesSpaces() {
        let (window, editor) = LayoutFragmentTests.makeEditor("Read the docs now\n")
        _ = window
        editor.addLink(destination: "my notes/a b.md", text: "", selection: NSRange(location: 9, length: 4))
        #expect(editor.string == "Read the [docs](my%20notes/a%20b.md) now\n")
    }

    @Test func addingALinkWithNoSelectionUsesTheTypedTextOrTheDestination() {
        let (window, editor) = LayoutFragmentTests.makeEditor("\n")
        _ = window
        editor.addLink(destination: "https://example.com", text: "Example [1]", selection: NSRange(location: 0, length: 0))
        #expect(editor.string == "[Example \\[1\\]](https://example.com)\n")
        editor.addLink(destination: "notes.md", text: "", selection: NSRange(location: editor.string.utf16.count - 1, length: 0))
        #expect(editor.string.contains("[notes.md](notes.md)"))
    }

    @Test func anExistingLinkIsFoundFromTheCaretOrASelectionAndCanBeChangedOrRemoved() throws {
        let source = "Go [home](old.md) now\n"
        let (window, editor) = LayoutFragmentTests.makeEditor(source)
        _ = window
        #expect(editor.linkSpan(touching: NSRange(location: 0, length: 0)) == nil)
        let link = try #require(editor.linkSpan(touching: NSRange(location: 5, length: 0)))
        #expect(link.destination == "old.md")
        #expect(editor.linkSpan(touching: NSRange(location: 0, length: 8))?.range == link.range)
        #expect(editor.replaceLinkDestination(link.destination, with: "new%20file.md", in: [link.range], actionName: "Edit Link") == 1)
        #expect(editor.string == "Go [home](new%20file.md) now\n")
        let changed = try #require(editor.linkSpan(touching: NSRange(location: 5, length: 0)))
        editor.removeLink(range: changed.range, content: changed.content)
        #expect(editor.string == "Go home now\n")
    }
}
