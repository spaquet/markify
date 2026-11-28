import AppKit
import MarkifyMarkdown
import OKFKit
import os
import SwaTex
import SwaTexRender
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import WebKit

// WebKit's legacy completion lacks actor annotations. Transfer an immutable copy, used only on MainActor.
nonisolated private struct HTMLImportResult: @unchecked Sendable {
    let text: NSAttributedString?
    init(_ text: NSAttributedString?) { self.text = text.map { NSAttributedString(attributedString: $0) } }
}

extension String {
    /// Literal UTF-16 equality. `==` tests canonical equivalence, which normalizes every non-ASCII character when the
    /// two strings don't share storage: on a large document that took longer than a frame, and SwiftUI runs
    /// `updateNSView` on every layout pass and animation frame. Same object or a different length answers at once.
    func isSameText(as other: String) -> Bool {
        let a = self as NSString, b = other as NSString
        return a === b || (a.length == b.length && a.isEqual(to: other))
    }
}

enum SlashKey { case up, down, insert, dismiss }

struct SlashContext {
    let range: NSRange
    let query: String

    static func detect(in text: String, selection: NSRange) -> Self? {
        guard selection.length == 0 else { return nil }
        let source = text as NSString
        guard selection.location <= source.length else { return nil }
        let line = source.lineRange(for: NSRange(location: selection.location, length: 0))
        let prefix = source.substring(with: NSRange(location: line.location, length: selection.location - line.location)) as NSString
        guard let slash = (0..<prefix.length).reversed().first(where: { prefix.character(at: $0) == 47 }) else { return nil }
        if slash > 0, !(UnicodeScalar(prefix.character(at: slash - 1)).map(CharacterSet.whitespaces.contains) ?? false) { return nil }
        let query = prefix.substring(from: slash + 1)
        guard !query.isEmpty || slash + 1 == prefix.length,
              !query.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) else { return nil }
        return Self(range: NSRange(location: line.location + slash, length: prefix.length - slash), query: query)
    }
}

struct NativeEditor: NSViewRepresentable {
    @AppStorage("loadRemoteImages") private var loadRemoteImages = true
    @Binding var text: String
    let fileURL: URL?
    let columnWidth: CGFloat
    let markdownLens: Bool
    let findQuery: String
    let matchCase: Bool
    @Binding var selectedRange: NSRange
    @Binding var textView: NSTextView?
    let onType: () -> Void
    let onSlash: (String?) -> Void
    let onSlashKey: (SlashKey, SlashContext) -> Bool
    let onSelectionRect: (CGRect) -> Void
    var theme = EditorTheme()
    /// The find match the selection sits on, drawn with the stronger highlight.
    var currentMatch: NSRange? = nil
    /// The OKF bundle root that `/…` links resolve against.
    var bundleRoot: URL? = nil
    /// Bundle-absolute paths offered while typing a link destination.
    var linkTargets: [String] = []
    var baseDirectory: URL? = nil
    /// A ⌘ key pressed in this editor's window.
    var onCommandKey: () -> Void = {}
    var onWritingToolsBegin: () -> Void = {}
    var onWritingToolsEnd: (Bool) -> Void = { _ in }
    /// A code block's copy button was clicked; false when the pasteboard write failed.
    var onCodeCopied: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? MarkdownTextView)?.stopObserving()
        scroll.documentView = nil
        coordinator.editor = nil
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let editor = MarkdownTextView(usingTextLayoutManager: true)
        editor.installParagraphPresentation()
        MarkdownTextView.openEditors.add(editor)
        editor.documentURL = fileURL
        editor.baseDirectory = baseDirectory
        editor.bundleRoot = bundleRoot
        editor.linkTargets = linkTargets
        editor.columnWidth = columnWidth
        editor.rendered = !markdownLens
        editor.theme = theme
        editor.loadRemoteImages = loadRemoteImages
        editor.registerForDraggedTypes([.fileURL])
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 0, height: 40)
        editor.textContainer?.widthTracksTextView = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.delegate = context.coordinator
        editor.restyle = { [weak coordinator = context.coordinator, weak editor] in
            guard let coordinator, let editor else { return }
            coordinator.parent.style(editor, incremental: true)
        }
        editor.onSlashKey = { [weak coordinator = context.coordinator] key, slash in
            coordinator?.handleSlashKey(key, slash) ?? false
        }
        editor.onCommandKey = { [weak coordinator = context.coordinator] in coordinator?.parent.onCommandKey() }
        editor.onCodeCopied = { [weak coordinator = context.coordinator] copied in coordinator?.parent.onCodeCopied(copied) }
        editor.string = text
        editor.writingToolsBehavior = .complete
        editor.allowedWritingToolsResultOptions = [.plainText, .richText, .table, .list]
        scroll.documentView = editor
        context.coordinator.editor = editor
        DispatchQueue.main.async {
            textView = editor
            editor.window?.makeFirstResponder(editor)
        }
        style(editor)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        (editor as? MarkdownTextView)?.documentURL = fileURL
        (editor as? MarkdownTextView)?.baseDirectory = baseDirectory
        (editor as? MarkdownTextView)?.bundleRoot = bundleRoot
        (editor as? MarkdownTextView)?.linkTargets = linkTargets
        (editor as? MarkdownTextView)?.columnWidth = columnWidth
        (editor as? MarkdownTextView)?.rendered = !markdownLens
        (editor as? MarkdownTextView)?.theme = theme
        context.coordinator.parent = self
        (editor as? MarkdownTextView)?.loadRemoteImages = loadRemoteImages
        // A render can still carry text the editor pushed a keystroke ago; replaying it would drop the newer typing.
        let echo = context.coordinator.pushedText.contains { $0.isSameText(as: text) }
        let inSync = editor.string.isSameText(as: text)
        if inSync || !echo { context.coordinator.pushedText.removeAll() }
        // Marked text (a dead key's accent, an input method's composition) reaches the binding only once committed:
        // replacing the editor's text before then cancels it, and the accent never combines with the next key (#125).
        let sourceChanged = !inSync && !echo && !editor.hasMarkedText()
        let styleChanged = context.coordinator.lastLens != markdownLens || context.coordinator.lastTheme != theme
        let findChanged = context.coordinator.lastQuery != findQuery || context.coordinator.lastMatchCase != matchCase
            || context.coordinator.lastCurrentMatch != currentMatch
        if sourceChanged || styleChanged {
            (editor as? MarkdownTextView)?.preservingTopLine { anchor in
                context.coordinator.isUpdating = true
                if sourceChanged { editor.string = text }
                style(editor)
                editor.setSelectedRange(anchor.selection(in: editor.string))
                context.coordinator.isUpdating = false
            }
        } else if findChanged {
            updateFindHighlights(editor)
        }
        context.coordinator.lastLens = markdownLens
        context.coordinator.lastQuery = findQuery
        context.coordinator.lastMatchCase = matchCase
        context.coordinator.lastTheme = theme
        context.coordinator.lastCurrentMatch = currentMatch
    }

    /// Styles both lenses from the model. `incremental` (typing) styles a copy and applies only the attributes that
    /// changed: resetting the whole storage makes TextKit 2 discard the layout of every line, and the lines above the
    /// page fall back to estimated heights, so the visible text blanks and jumps on each keystroke.
    func style(_ editor: NSTextView, incremental: Bool = false, using reading: MarkdownModel? = nil) {
        guard let live = editor.textStorage else { return }
        // HTML blocks are imported through WebKit, which spins the run loop: an image or diagram arriving then
        // asks for a restyle in the middle of this pass. It runs once this pass is done instead of inside it.
        let styling = editor as? MarkdownTextView
        styling?.observeEdits()
        if let styling, styling.isStyling { styling.restyleAfterStyling = true; return }
        // A large document's first parse runs off the main thread; styling resumes when it arrives.
        if reading == nil, let styling, styling.needsBackgroundParse {
            styling.parseInBackground()
            return
        }
        let styleKey = StyleKey(native: self, editor: editor)
        if incremental, findQuery.isEmpty, let styling,
           let paragraph = styling.changedStyledParagraph(key: styleKey) {
            if let presentation = styling.paragraphPresentation {
                presentation.configure(self, model: styling.model)
                // Invalidate the edited paragraph's text element without retaining its detailed
                // attributes in source storage. Character edits can have inherited typing styles.
                live.setAttributes(presentation.baseAttributes, range: paragraph.range)
                updateTypingFont(editor)
                styling.recordStyle(key: styleKey)
                return
            }
            let scratch = styling.paragraphStylingView
            scratch.string = paragraph.model.source
            style(scratch, using: paragraph.model)
            live.beginEditing()
            scratch.textStorage?.enumerateAttributes(in: NSRange(location: 0, length: scratch.textStorage?.length ?? 0)) { attributes, range, _ in
                live.setAttributes(attributes, range: NSRange(location: paragraph.range.location + range.location, length: range.length))
            }
            live.endEditing()
            updateTypingFont(editor)
            styling.recordStyle(key: styleKey)
            DispatchQueue.main.async { [weak styling] in styling?.refreshTables() }
            return
        }
        // Assets that finished loading since the last pass (nil: a full pass is needed). Taken here, so a pass that
        // styles everything also clears them.
        let assets = styling?.takeAssetRestyles()
        let storage = incremental ? NSTextStorage(attributedString: live) : live
        styling?.isStyling = true
        defer {
            styling?.recordStyle(key: styleKey)
            styling?.isStyling = false
            if styling?.restyleAfterStyling == true {
                styling?.restyleAfterStyling = false
                DispatchQueue.main.async { [weak styling] in styling?.restyle?() }
            }
        }
        let source = editor.string as NSString
        let whole = NSRange(location: 0, length: source.length)
        let primary = NSColor.labelColor
        let dim = NSColor.tertiaryLabelColor
        let accent = theme.accent
        let base = markdownLens ? theme.mono(14) : theme.prose(18)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (markdownLens ? 10 : 11) * theme.scale
        editor.typingAttributes = [.font: base, .foregroundColor: primary, .paragraphStyle: paragraph]
        let dark = editor.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let model = reading ?? (editor as? MarkdownTextView)?.model ?? MarkdownModel(editor.string, mdx: MarkdownTextView.isMDX(fileURL))
        styling?.paragraphPresentation?.configure(self, model: model)
        styling?.paragraphPresentation?.baseAttributes = [.font: base, .foregroundColor: primary, .paragraphStyle: paragraph]
        if let styling {
            if !markdownLens {
                _ = styling.revealDetails(containing: editor.selectedRange())
                if let currentMatch, styling.detailsFindMatch != currentMatch {
                    _ = styling.revealDetails(containing: currentMatch)
                }
            }
            styling.detailsFindMatch = markdownLens ? nil : currentMatch
        }
        let tableOfContents = markdownLens ? nil : TableOfContentsBlock.find(in: model)
        // Styled lines: the whole document, or only the blocks showing assets that just loaded. A partial pass leaves
        // every other line's attributes as they are; the copy made above matches the live storage outside `scope`.
        var scope = whole
        var partial = false
        if incremental, model.details.isEmpty, let assets, !assets.isEmpty, styling?.canRestyleRegion(key: styleKey) == true,
           let region = styling?.assetScope(assets, model: model, dark: dark, extra: tableOfContents.map { [$0.range] } ?? []) {
            scope = region
            partial = true
        }
        let eagerSpans = styling?.paragraphPresentation?.eagerSpans ?? model.spans
        let spans = partial ? eagerSpans.filter { NSIntersectionRange($0.range, scope).length > 0 } : eagerSpans
        let tables = partial ? model.tables.filter { NSIntersectionRange($0.range, scope).length > 0 } : model.tables
        /// Whether a location or range is styled in this pass.
        func styled(_ location: Int) -> Bool { !partial || NSLocationInRange(location, scope) }
        func styled(_ range: NSRange) -> Bool { !partial || NSIntersectionRange(range, scope).length > 0 }
        guard whole.length > 0 else {
            updateTypingFont(editor)
            return
        }
        storage.beginEditing()
        storage.setAttributes([.font: base, .foregroundColor: primary, .paragraphStyle: paragraph], range: scope)

        func matches(_ pattern: String, _ apply: (NSTextCheckingResult) -> Void) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return }
            regex.enumerateMatches(in: editor.string, range: scope) { match, _, _ in if let match { apply(match) } }
        }
        /// Even at 1pt hidden text keeps a sliver of advance. TextKit caps a negative kern near its own glyph's advance,
        /// so each character cancels its own width and text after a hidden marker starts where it should.
        func collapse(_ range: NSRange, in target: NSMutableAttributedString) {
            var index = range.location
            while index < NSMaxRange(range) {
                let character = source.rangeOfComposedCharacterSequence(at: index)
                let advance = MarkdownTextView.hiddenAdvance(source.substring(with: character))
                var end = NSMaxRange(character)
                // Equal advances have identical attributes. Emit their run once, including whole composed
                // characters at either boundary, instead of allocating a bridged attribute for every character.
                while end < NSMaxRange(range) {
                    let next = source.rangeOfComposedCharacterSequence(at: end)
                    guard MarkdownTextView.hiddenAdvance(source.substring(with: next)) == advance else { break }
                    end = NSMaxRange(next)
                }
                target.addAttribute(.kern, value: -advance, range: NSRange(location: character.location, length: end - character.location))
                index = end
            }
        }
        func marker(_ range: NSRange, in target: NSMutableAttributedString) {
            guard range.location != NSNotFound, range.length > 0 else { return }
            target.addAttributes([.foregroundColor: markdownLens ? dim : NSColor.clear,
                                   .font: markdownLens ? theme.mono(14) : MarkdownTextView.hiddenFont], range: range)
            if !markdownLens { collapse(range, in: target) }
        }
        if let styling, !partial {
            styling.retainHTML(Set(spans.filter { $0.kind == .htmlBlock }.map { (model.source as NSString).substring(with: $0.range) }))
            let urls = Set(spans.compactMap { span -> URL? in
                guard case .image(let path, _) = span.kind else { return nil }
                return MarkdownTextView.imageURL(path, document: styling.documentURL, baseDirectory: styling.baseDirectory)
            })
            // HTML image subscribers are kept until their block disappears as well.
            let htmlURLs = spans.filter { $0.kind == .htmlBlock }.flatMap { span -> [URL] in
                let html = (model.source as NSString).substring(with: span.content)
                let regex = try! NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: .caseInsensitive)
                return regex.matches(in: html, range: NSRange(location: 0, length: (html as NSString).length)).compactMap {
                    MarkdownTextView.htmlAttribute("src", in: (html as NSString).substring(with: $0.range))
                }.map { MarkdownTextView.imageURL($0, document: styling.documentURL, baseDirectory: styling.baseDirectory) }
            }
            RemoteImages.shared.release(owner: styling, keeping: styling.loadRemoteImages ? urls.union(htmlURLs) : [])
            styling.releaseLocalImages(keeping: urls.union(htmlURLs).filter(\.isFileURL))
            let diagramKeys = Set(spans.compactMap { span -> String? in
                guard case .codeBlock(let language?, true) = span.kind, language.lowercased() == "mermaid" else { return nil }
                return "\(dark):\((model.source as NSString).substring(with: span.content))"
            })
            MermaidRenderer.shared.release(owner: styling, keeping: diagramKeys)
            styling.scheduleDiagramLeases()
            styling.retainMath(model: model, dark: dark)
        }
        let secondary = NSColor.secondaryLabelColor
        var hidden: [NSRange] = []
        /// Link and image destinations in the Markdown lens, colored after their dimmed markers.
        var destinations: [NSRange] = []
        var chips: [MarkdownModel.Span] = []
        /// Inline math typeset in the Rendered lens: the span, the font around it and the formula's width.
        var formulas: [(span: MarkdownModel.Span, font: NSFont, width: CGFloat)] = []
        /// Mermaid blocks shown as diagrams in the Rendered lens, with the height their image needs.
        var diagrams: [(span: MarkdownModel.Span, height: CGFloat)] = []
        /// Mermaid blocks that failed to render: shown as code with room below for mermaid's message.
        var failedDiagrams: [MarkdownModel.Span] = []
        /// Code blocks and callouts in the Rendered lens: the lines they cover and the rounded box drawn behind them.
        var boxes: [(range: NSRange, fill: MarkdownBlockFill)] = []
        let textView = editor as? MarkdownTextView
        textView?.inlineFormulas = textView?.inlineFormulas.filter { !styled($0.key) } ?? [:]
        textView?.htmlBlocks = textView?.htmlBlocks.filter { !styled($0.key) } ?? [:]
        textView?.inlineHTMLImages = textView?.inlineHTMLImages.filter { !styled($0.key) } ?? [:]
        textView?.styledEditedFormula = textView?.editedFormula
        /// Markers are styled after every font, since the hidden ones measure their own width.
        func hide(_ ranges: [NSRange]) { hidden += ranges }
        // Repeated spans reuse the same font conversion within this pass. Key by the full font,
        // preserving descriptor attributes, and release the cache when styling finishes.
        var boldFonts: [NSFont: NSFont] = [:]
        var italicFonts: [NSFont: NSFont] = [:]
        func adding(bold: Bool = false, italic: Bool = false, to range: NSRange) {
            guard range.length > 0 else { return }
            // A plain loop over the font runs, not enumerateAttribute: its closure would capture the caches
            // and storage, which Xcode 26's concurrency checks reject in the Release build.
            var location = range.location
            while location < NSMaxRange(range) {
                var segment = NSRange()
                let value = storage.attribute(.font, at: location, longestEffectiveRange: &segment, in: range)
                location = NSMaxRange(segment)
                guard var font = value as? NSFont else { continue }
                if bold {
                    let converted = boldFonts[font] ?? theme.adding(.bold, to: font)
                    boldFonts[font] = converted
                    font = converted
                }
                if italic {
                    let converted = italicFonts[font] ?? theme.adding(.italic, to: font)
                    italicFonts[font] = converted
                    font = converted
                }
                storage.addAttribute(.font, value: font, range: segment)
            }
        }
        let definitionModel = (editor as? MarkdownTextView)?.tableDocument?.model ?? model
        let definitionSource = definitionModel.source as NSString
        let definitions = definitionModel.spans.compactMap { span -> (label: String, text: String, span: MarkdownModel.Span)? in
            guard case .footnoteDefinition(let label, _) = span.kind else { return nil }
            return (label, definitionSource.substring(with: span.content), span)
        }

        // A table of contents Markify keeps is drawn as a Contents card in the Rendered lens; its parts are styled below.
        func inTableOfContents(_ location: Int, body: Bool = false) -> Bool {
            tableOfContents.map { NSLocationInRange(location, body ? $0.body : $0.range) } ?? false
        }

        // Blocks: fonts and fills that inline styles then build on.
        for span in spans {
            switch span.kind {
            case .htmlBlock where inTableOfContents(span.range.location),
                 .listItem where inTableOfContents(span.range.location, body: true):
                continue
            case .heading(let level, _):
                let size: CGFloat = markdownLens ? 16 : (level == 1 ? 36 : level == 2 ? 22 : 19)
                storage.addAttribute(.font, value: markdownLens ? theme.mono(size, weight: .bold) : theme.prose(size, bold: true), range: span.content)
                hide(span.markers)
            case .blockQuote:
                hide(span.markers)
            case .callout(let type, let token):
                let color = Callout.color(type, accent: accent)
                let name = NSRange(location: token.location + 2, length: token.length - 3)
                guard !markdownLens else { storage.addAttribute(.foregroundColor, value: color, range: name); continue }
                storage.addAttribute(.font, value: theme.ui(15), range: span.range)
                boxes.append((span.range, MarkdownBlockFill(color: NSColor.calloutFill(color), radius: 14 * theme.scale, padding: NSSize(width: 18, height: 14))))
                // The type token is hidden; MarkdownTextView draws its title ("Note") in its place. The title's width and a gap
                // are the room the token leaves, so the body text starts after the title as it does on the other lines.
                let title = Callout.title(type) as NSString
                let titleWidth = title.size(withAttributes: [.font: theme.ui(13, weight: .semibold)]).width
                storage.addAttributes([.foregroundColor: NSColor.clear, .font: MarkdownTextView.hiddenFont], range: token)
                collapse(token, in: storage)
                // A kern on the first character of a run is applied in full, so the room goes there (as for inline image chips).
                let first = source.rangeOfComposedCharacterSequence(at: token.location)
                let kern = storage.attribute(.kern, at: first.location, effectiveRange: nil) as? CGFloat ?? 0
                storage.addAttribute(.kern, value: kern + titleWidth + 10 * theme.scale, range: first)
            case .listItem(let item):
                let spaced = NSMaxRange(item.checkbox ?? item.marker) < source.length && [32, 9].contains(source.character(at: NSMaxRange(item.checkbox ?? item.marker)))
                let prefix = NSRange(location: item.marker.location, length: NSMaxRange(item.checkbox ?? item.marker) - item.marker.location + (spaced ? 1 : 0))
                if markdownLens {
                    hide([prefix])
                } else if let box = item.checkbox {
                    // MarkdownLayoutFragment draws the checkbox over the hidden `- [ ] `; the item's first line takes the task style.
                    storage.addAttributes([.foregroundColor: NSColor.clear, .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)], range: prefix)
                    storage.addAttributes([.markifyTaskBox: item.checked, .markifyTaskAccent: theme.accent], range: NSRange(location: item.marker.location, length: 1))
                    let line = source.lineRange(for: NSRange(location: box.location, length: 0))
                    var end = NSMaxRange(line)
                    while end > NSMaxRange(prefix), [10, 13].contains(source.character(at: end - 1)) { end -= 1 }
                    let text = NSRange(location: NSMaxRange(prefix), length: max(0, end - NSMaxRange(prefix)))
                    storage.addAttribute(.font, value: theme.ui(17), range: text)
                    if item.checked { storage.addAttributes([.foregroundColor: dim, .strikethroughStyle: NSUnderlineStyle.single.rawValue], range: text) }
                } else if item.ordered {
                    storage.addAttribute(.foregroundColor, value: secondary, range: item.marker)
                } else {
                    // MarkdownLayoutFragment draws a bullet over the hidden marker, which keeps its width.
                    storage.addAttributes([.foregroundColor: NSColor.clear, .font: theme.mono(18)], range: prefix)
                    storage.addAttribute(.markifyBullet, value: theme.ui(18), range: item.marker)
                }
            case .codeBlock(let language?, true) where !markdownLens && textView != nil && language.lowercased() == "mermaid":
                if let height = diagramHeight(span, source: source, dark: dark, textView: textView) {
                    diagrams.append((span, height))
                    continue
                }
                failedDiagrams.append(span)
                fallthrough
            case .codeBlock:
                if markdownLens {
                    storage.addAttributes([.font: theme.mono(14), .backgroundColor: NSColor.codeFill], range: span.content)
                } else {
                    storage.addAttribute(.font, value: theme.mono(13.5), range: span.content)
                    if span.content.length > 0 { boxes.append((span.content, MarkdownBlockFill(color: .codeFill, radius: 12 * theme.scale, padding: NSSize(width: 18, height: 16)))) }
                }
                hide(span.markers)
                let code = source.substring(with: span.content)
                for (token, kind) in textView?.codeTokens(code) ?? CodeToken.tokens(in: code) {
                    guard let color = theme.code(kind) else { continue }
                    storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: span.content.location + token.location, length: token.length))
                }
            case .htmlBlock where !markdownLens && model.details.contains(where: { NSIntersectionRange($0.range, span.range).length > 0 && !NSLocationInRange(span.range.location, $0.body) }):
                break
            case .htmlBlock where !markdownLens && MarkdownTextView.isInvisibleHTML(source.substring(with: span.range)):
                // Comments and bare tags such as `</details>` show nothing in a browser, so they take no room.
                let collapsed = NSMutableParagraphStyle()
                collapsed.minimumLineHeight = 0.01
                collapsed.maximumLineHeight = 0.01
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear, .paragraphStyle: collapsed],
                                      range: source.lineRange(for: span.range))
            case .htmlBlock where !markdownLens && textView != nil:
                if let rendered = textView?.renderHTML(source.substring(with: span.range), width: columnWidth) {
                    textView?.htmlBlocks[span.range.location] = rendered
                    storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear], range: span.range)
                    let collapsed = NSMutableParagraphStyle()
                    collapsed.minimumLineHeight = 0.01
                    collapsed.maximumLineHeight = 0.01
                    storage.addAttribute(.paragraphStyle, value: collapsed, range: span.range)
                    let first = NSMutableParagraphStyle()
                    first.minimumLineHeight = rendered.height
                    first.maximumLineHeight = rendered.height
                    first.paragraphSpacing = 12 * theme.scale
                    storage.addAttribute(.paragraphStyle, value: first, range: source.lineRange(for: NSRange(location: span.range.location, length: 0)))
                } else {
                    storage.addAttribute(.foregroundColor, value: dim, range: span.range)
                }
            case .htmlBlock, .mdxBlock:
                storage.addAttribute(.foregroundColor, value: dim, range: span.range)
            case .footnoteDefinition(_, let label):
                storage.addAttributes([.font: markdownLens ? base : theme.ui(13), .foregroundColor: markdownLens ? dim : secondary], range: span.range)
                storage.addAttributes([.foregroundColor: accent, .font: markdownLens ? base : theme.ui(13, weight: .semibold)], range: label)
                guard !markdownLens else { continue }
                // The `:` stays visible after the number, as in the design's footnotes section.
                hide([span.markers[0], NSRange(location: span.markers[1].location, length: 1)])
                if span.range.location == definitions.first?.span.range.location {
                    let style = (storage.attribute(.paragraphStyle, at: span.range.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    style.paragraphSpacingBefore = 26 * theme.scale
                    storage.addAttribute(.paragraphStyle, value: style, range: source.paragraphRange(for: span.range))
                }
            case .thematicBreak, .frontmatter, .mathBlock:
                hide(span.markers)
            default:
                break
            }
        }
        if markdownLens {
            // Table syntax: the separator row and the pipes around cells.
            for table in tables {
                for row in table.rows {
                    var location = row.start
                    for cell in row.cells + [NSRange(location: row.end, length: 0)] {
                        let gap = NSRange(location: location, length: cell.location - location)
                        if gap.length > 0, row.separator || source.substring(with: gap).contains("|") { storage.addAttribute(.foregroundColor, value: dim, range: gap) }
                        if row.separator { storage.addAttribute(.foregroundColor, value: dim, range: cell) }
                        location = NSMaxRange(cell)
                    }
                }
            }
        }

        // Inline styles, layered over the block fonts.
        // OKF footnote labels key into `sources` (§5.1).
        let sources = Dictionary(((try? OKFConcept.parse(source: editor.string)?.get())?.sources ?? []).compactMap { source in source.id.map { ($0, source) } },
                                 uniquingKeysWith: { first, _ in first })
        for span in spans {
            switch span.kind {
            case .strong:
                adding(bold: true, to: span.content)
                hide(span.markers)
            case .emphasis:
                adding(italic: true, to: span.content)
                hide(span.markers)
            case .strikethrough:
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.content)
                hide(span.markers)
            case .inlineCode:
                storage.addAttribute(.font, value: theme.mono(markdownLens ? 14 : 15), range: span.content)
                hide(span.markers)
            case .inlineMath:
                let font = storage.attribute(.font, at: span.content.location, effectiveRange: nil) as? NSFont ?? theme.prose(18)
                // Typeset unless the caret is in it: then the LaTeX shows, to be edited in place.
                if !markdownLens, let textView, !textView.isEditing(span),
                   let formula = textView.inlineFormula(source.substring(with: span.content), size: font.pointSize, dark: dark) {
                    textView.inlineFormulas[span.range.location] = formula
                    formulas.append((span, font, formula.width))
                    hide([span.range])
                } else if !markdownLens, let textView, textView.isEditing(span) {
                    // Being edited: the LaTeX and its dimmed dollars, so it's clear where the formula ends.
                    storage.addAttribute(.font, value: theme.prose(18, italic: true), range: span.content)
                    storage.addAttribute(.foregroundColor, value: dim, range: span.range)
                    storage.addAttribute(.foregroundColor, value: primary, range: span.content)
                } else {
                    if !markdownLens { storage.addAttribute(.font, value: theme.prose(18, italic: true), range: span.content) }
                    hide(span.markers)
                }
            case .escape:
                hide(span.markers)
            case .inlineHTML where !markdownLens:
                if source.substring(with: span.range).lowercased().hasPrefix("<img"),
                   let path = MarkdownTextView.htmlAttribute("src", in: source.substring(with: span.range)) {
                    let width = CGFloat(Double(MarkdownTextView.htmlAttribute("width", in: source.substring(with: span.range)) ?? "") ?? 24)
                    let font = storage.attribute(.font, at: span.range.location, effectiveRange: nil) as? NSFont ?? base
                    textView?.inlineHTMLImages[span.range.location] = (path, width * theme.scale, font)
                }
                hide([span.range])
            case .image(_, false) where !markdownLens:
                // Drawn as a chip by MarkdownTextView; the alt text keeps its width but not its ink.
                storage.addAttributes([.font: theme.ui(11.5, weight: .medium), .foregroundColor: NSColor.clear], range: span.content)
                chips.append(span)
            case .link, .image(_, false):
                // The design keeps link text in ink in the Markdown lens and colors only the destination.
                if !markdownLens { storage.addAttribute(.foregroundColor, value: accent, range: span.content) }
                hide(span.markers)
                if markdownLens, let tail = span.markers.last, tail.length > 3 { destinations.append(NSRange(location: tail.location + 2, length: tail.length - 3)) }
            case .image(let path, true):
                guard !markdownLens else {
                    hide(span.markers)
                    if let tail = span.markers.last, tail.length > 3 { destinations.append(NSRange(location: tail.location + 2, length: tail.length - 3)) }
                    continue
                }
                hide([span.range])
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                let height = textView?.blockImageRectSize(path).height ?? MarkdownTextView.imagePlaceholderHeight
                // TextKit ignores paragraphSpacingBefore on the document's first paragraph.
                if span.range.location == 0 {
                    style.minimumLineHeight = height + 30
                    style.maximumLineHeight = height + 30
                } else {
                    style.paragraphSpacingBefore = height + 10
                }
                style.paragraphSpacing = 34
                storage.addAttribute(.paragraphStyle, value: style, range: span.range)
            case .footnoteReference(let label):
                storage.addAttribute(.foregroundColor, value: accent, range: markdownLens ? span.range : span.content)
                guard !markdownLens else { continue }
                storage.addAttributes([.font: theme.ui(11, weight: .semibold), .baselineOffset: 7 * theme.scale], range: span.content)
                let cited = sources[label].map { source in
                    String(localized: "Source: ") + [source.title, source.resource, source.author?.displayName].compactMap { $0 }.joined(separator: " · ")
                }
                let tip = [definitions.first(where: { $0.label == label })?.text, cited].compactMap { $0 }.joined(separator: "\n\n")
                if !tip.isEmpty { storage.addAttribute(.toolTip, value: tip, range: span.content) }
                hide(span.markers)
            default:
                break
            }
        }

        if partial {
            // Asset restyles touch a small region and must leave the rest of the document alone.
            for range in hidden { marker(range, in: storage) }
        } else if !hidden.isEmpty {
            // Inserting markers into fragmented content shifts the remaining run array on every write.
            // Build markers in source order, then merge into cleared storage: each write splits only its tail.
            let overlay = NSMutableAttributedString(string: editor.string)
            var ranges: [NSRange] = []
            for range in hidden.filter({ $0.location != NSNotFound && $0.length > 0 }).sorted(by: { $0.location < $1.location }) {
                if let last = ranges.last, range.location <= NSMaxRange(last) {
                    ranges[ranges.count - 1].length = max(NSMaxRange(last), NSMaxRange(range)) - last.location
                } else {
                    ranges.append(range)
                }
            }
            // Bound Objective-C autorelease pages without discarding the interning cache after each marker.
            for start in stride(from: 0, to: ranges.count, by: 1024) {
                autoreleasepool {
                    for range in ranges[start..<min(start + 1024, ranges.count)] { marker(range, in: overlay) }
                }
            }
            let original = NSAttributedString(attributedString: storage)
            storage.setAttributes([:], range: whole)
            // Push the pool outside enumeration so it also covers Foundation's bridged callback arguments.
            for start in stride(from: 0, to: whole.length, by: 16_384) {
                autoreleasepool {
                    let batch = NSRange(location: start, length: min(16_384, whole.length - start))
                    original.enumerateAttributes(in: batch) { content, contentRange, _ in
                        var location = contentRange.location
                        while location < NSMaxRange(contentRange) {
                            var markerRange = NSRange()
                            let markers = overlay.attributes(at: location, effectiveRange: &markerRange)
                            let end = min(NSMaxRange(contentRange), NSMaxRange(markerRange))
                            storage.setAttributes(content.merging(markers) { _, marker in marker },
                                                  range: NSRange(location: location, length: end - location))
                            location = end
                        }
                    }
                }
            }
        }
        if let textView {
            for (location, image) in textView.inlineHTMLImages where styled(location) {
                let first = source.rangeOfComposedCharacterSequence(at: location)
                let advance = (source.substring(with: first) as NSString).size(withAttributes: [.font: image.font]).width
                storage.addAttributes([.font: image.font, .foregroundColor: NSColor.clear, .kern: image.width - advance], range: first)
            }
        }
        // An inline image reads as a chip: its hidden `![` leaves room for the photo symbol, its hidden destination for the end padding.
        // A kern on the first character of a run is applied in full, so the room goes there.
        for span in chips {
            let opening = NSRange(location: span.range.location, length: span.content.location - span.range.location)
            let closing = NSRange(location: NSMaxRange(span.content), length: NSMaxRange(span.range) - NSMaxRange(span.content))
            for (range, room) in [(opening, MarkdownTextView.chipLead), (closing, MarkdownTextView.chipTrail)] where range.length > 0 {
                storage.addAttributes([.foregroundColor: NSColor.clear, .font: MarkdownTextView.hiddenFont], range: range)
                collapse(range, in: storage)
                let first = source.rangeOfComposedCharacterSequence(at: range.location)
                let kern = storage.attribute(.kern, at: first.location, effectiveRange: nil) as? CGFloat ?? 0
                storage.addAttribute(.kern, value: kern + room * theme.scale, range: first)
            }
        }
        // A typeset formula's hidden source leaves room for it on its opening `$`, which keeps the text's font so a line
        // holding only a formula keeps its height and baseline.
        for formula in formulas {
            let first = source.rangeOfComposedCharacterSequence(at: formula.span.range.location)
            let advance = (source.substring(with: first) as NSString).size(withAttributes: [.font: formula.font]).width
            storage.addAttributes([.font: formula.font, .foregroundColor: NSColor.clear, .kern: formula.width - advance], range: first)
        }
        for range in destinations { storage.addAttribute(.foregroundColor, value: accent, range: range) }
        if !markdownLens {
            // A block image's caption shows its alt text under the drawn image.
            for span in spans { if case .image(_, true) = span.kind { storage.addAttributes([.font: theme.ui(13), .foregroundColor: secondary], range: span.content) } }
        }

        // Hanging indent: wrapped lines of a list item align with its text, not its marker.
        for span in spans {
            guard case .listItem(let item) = span.kind else { continue }
            let line = source.lineRange(for: NSRange(location: item.marker.location, length: 0))
            var end = NSMaxRange(item.checkbox ?? item.marker)
            if end < source.length, [32, 9].contains(source.character(at: end)) { end += 1 }
            let style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            style.headIndent = storage.attributedSubstring(from: NSRange(location: line.location, length: end - line.location)).size().width
            storage.addAttribute(.paragraphStyle, value: style, range: line)
        }
        let lists = MarkdownList.scan(model)
        for lazy in lists.lazyLines where styled(lazy.line) {
            guard let owner = storage.attribute(.paragraphStyle, at: lazy.item, effectiveRange: nil) as? NSParagraphStyle,
                  let style = owner.mutableCopy() as? NSMutableParagraphStyle else { continue }
            style.firstLineHeadIndent = owner.headIndent
            storage.addAttribute(.paragraphStyle, value: style, range: source.paragraphRange(for: lazy.line))
        }
        if !markdownLens {
            // The file keeps its written numbers; MarkdownLayoutFragment draws each item's counted number over them.
            // Tabular digits padded to the list's widest number keep item text in one column.
            let font = NSFont(descriptor: base.fontDescriptor.addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]]), size: base.pointSize) ?? base
            let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
            let numbers = lists.numbers
            let widest = Dictionary(numbers.map { ($0.list, $0.value.count) }, uniquingKeysWith: max)
            for number in numbers where styled(number.range) {
                // Hide digits and delimiter; pad the space after them so the text starts past the widest number.
                storage.addAttributes([.foregroundColor: NSColor.clear, .font: font], range: NSRange(location: number.range.location, length: number.range.length + 1))
                let pad = CGFloat((widest[number.list] ?? 1) - number.range.length) * digit
                if pad != 0 { storage.addAttribute(.kern, value: pad, range: NSRange(location: NSMaxRange(number.range) + 1, length: 1)) }
                storage.addAttributes([.markifyListNumber: number.value + source.substring(with: NSRange(location: NSMaxRange(number.range), length: 1)),
                                       .markifyListNumberOffset: CGFloat((widest[number.list] ?? 1) - number.value.count) * digit], range: number.range)
            }
            for table in tables {
                for row in table.rows {
                    let rowStyle = NSMutableParagraphStyle()
                    rowStyle.minimumLineHeight = row.separator ? 0.01 : (editor as? MarkdownTextView)?.tableRowHeight(row, table: table) ?? 43
                    rowStyle.maximumLineHeight = rowStyle.minimumLineHeight
                    rowStyle.lineBreakMode = .byClipping
                    storage.addAttributes([.font: NSFont.systemFont(ofSize: 1),
                                           .foregroundColor: NSColor.clear,
                                           .paragraphStyle: rowStyle],
                                          range: NSRange(location: row.start, length: row.end - row.start))
                }
            }
            if let toc = tableOfContents, styled(toc.range) {
                let scale = theme.scale
                // The opening comment's line holds the card's title, which the line's fragment draws in its place.
                storage.addAttributes([.foregroundColor: NSColor.clear, .font: theme.ui(11, weight: .semibold)], range: toc.opening)
                storage.addAttribute(.markifyTitle, value: NSAttributedString(string: String(localized: "Contents").localizedUppercase, attributes: [
                    .font: theme.ui(11, weight: .semibold), .kern: 0.7 * scale, .foregroundColor: NSColor.secondaryLabelColor]),
                                     range: NSRange(location: toc.opening.location, length: 1))
                let title = NSMutableParagraphStyle()
                title.paragraphSpacing = 6 * scale
                storage.addAttribute(.paragraphStyle, value: title, range: source.lineRange(for: NSRange(location: toc.opening.location, length: 0)))
                // The closing comment takes no room.
                let collapsed = NSMutableParagraphStyle()
                collapsed.minimumLineHeight = 0.01
                collapsed.maximumLineHeight = 0.01
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear, .paragraphStyle: collapsed],
                                      range: source.lineRange(for: NSRange(location: toc.closing.location, length: 0)))
                // Entries: no bullets, indented by level with a hairline per enclosing level; the top level semibold in ink.
                let step = 16 * scale
                let origin = (editor.textContainer?.lineFragmentPadding ?? 0) + 18 * scale
                func level(_ line: NSRange) -> Int {
                    var spaces = 0
                    while spaces < line.length, source.character(at: line.location + spaces) == 32 { spaces += 1 }
                    return min(spaces / 2, 5)
                }
                for span in spans {
                    guard case .listItem(let item) = span.kind, NSLocationInRange(item.marker.location, toc.body) else { continue }
                    let line = source.lineRange(for: NSRange(location: item.marker.location, length: 0))
                    var end = NSMaxRange(item.marker)
                    if end < source.length, [32, 9].contains(source.character(at: end)) { end += 1 }
                    marker(NSRange(location: line.location, length: end - line.location), in: storage)
                    let depth = level(line)
                    let style = NSMutableParagraphStyle()
                    style.firstLineHeadIndent = CGFloat(depth) * step
                    style.headIndent = style.firstLineHeadIndent
                    style.paragraphSpacing = 3 * scale
                    storage.addAttribute(.paragraphStyle, value: style, range: line)
                    if depth > 0 { storage.addAttribute(.markifyGuides, value: MarkdownGuides(count: depth, origin: origin, step: step, color: .separatorColor), range: line) }
                }
                for span in spans where NSLocationInRange(span.range.location, toc.body) {
                    guard case .link = span.kind else { continue }
                    let top = level(source.lineRange(for: span.range)) == 0
                    storage.addAttributes([.font: top ? theme.ui(15, weight: .semibold) : theme.ui(14), .foregroundColor: top ? primary : secondary], range: span.content)
                }
                boxes.append((toc.range, MarkdownBlockFill(color: .codeFill, radius: 14 * scale, padding: NSSize(width: 18, height: 14))))
            }
            // A box's lines share one rounded fill with padding around the text, as the design's code blocks and callouts.
            for box in boxes {
                let lines = source.lineRange(for: box.range)
                var line = source.lineRange(for: NSRange(location: lines.location, length: 0))
                while line.length > 0 {
                    let first = line.location == lines.location
                    let last = NSMaxRange(line) >= NSMaxRange(lines)
                    let style = (storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    style.headIndent += box.fill.padding.width * theme.scale
                    style.firstLineHeadIndent += box.fill.padding.width * theme.scale
                    style.tailIndent = -box.fill.padding.width * theme.scale
                    // TextKit ignores paragraphSpacingBefore on the document's first paragraph; a box that opens the document
                    // lifts its top edge over that padding instead (see MarkdownBlockFill.lift).
                    let lift = first && line.location == 0 ? box.fill.padding.height * theme.scale : 0
                    if first, lift == 0 { style.paragraphSpacingBefore = box.fill.padding.height * theme.scale }
                    if last { style.paragraphSpacing = box.fill.padding.height * theme.scale }
                    storage.addAttributes([.paragraphStyle: style, .markifyBlockFill: box.fill.edge(first: first, last: last, lift: lift)], range: line)
                    guard !last, NSMaxRange(line) < source.length else { break }
                    line = source.lineRange(for: NSRange(location: NSMaxRange(line), length: 0))
                }
            }
            // A diagram's source collapses to one line as tall as the drawn diagram.
            for diagram in diagrams {
                let collapsed = NSMutableParagraphStyle()
                collapsed.minimumLineHeight = 0.01
                collapsed.maximumLineHeight = 0.01
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear, .paragraphStyle: collapsed], range: diagram.span.range)
                let first = NSMutableParagraphStyle()
                first.minimumLineHeight = diagram.height
                first.maximumLineHeight = diagram.height
                first.paragraphSpacing = 16 * theme.scale
                storage.addAttribute(.paragraphStyle, value: first, range: source.lineRange(for: NSRange(location: diagram.span.range.location, length: 0)))
            }
            for span in failedDiagrams {
                let last = source.lineRange(for: NSRange(location: max(span.range.location, NSMaxRange(span.range) - 1), length: 0))
                let style = (storage.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.paragraphSpacing = MarkdownTextView.diagramErrorHeight * theme.scale
                storage.addAttribute(.paragraphStyle, value: style, range: last)
            }
            for span in spans where span.kind == .mathBlock {
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                style.minimumLineHeight = 80
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear], range: span.range)
                storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: span.range.location, length: min(2, span.range.length)))
            }
        }
        if let frontmatter = spans.first(where: { $0.kind == .frontmatter }) {
            if markdownLens {
                matches("(?m)^([A-Za-z_][A-Za-z0-9_-]*):") { match in
                    if NSLocationInRange(match.range.location, frontmatter.content) {
                        storage.addAttribute(.foregroundColor, value: CodeToken.type.color, range: match.range(at: 1))
                    }
                }
            } else {
                // The YAML collapses to one chip row that MarkdownTextView draws; the source stays untouched.
                let hidden = NSMutableParagraphStyle()
                hidden.minimumLineHeight = 0.01
                hidden.maximumLineHeight = 0.01
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 1), .foregroundColor: NSColor.clear, .paragraphStyle: hidden], range: frontmatter.range)
                let row = NSMutableParagraphStyle()
                row.minimumLineHeight = 24 * theme.scale
                row.maximumLineHeight = 24 * theme.scale
                row.paragraphSpacing = 20 * theme.scale
                storage.addAttribute(.paragraphStyle, value: row, range: source.lineRange(for: NSRange(location: frontmatter.range.location, length: 0)))
            }
        }
        if !markdownLens { styleDetails(model, editor: editor, storage: storage, base: base, paragraph: paragraph, marker: marker) }
        let found = findMatches(in: editor, storage: storage, within: scope)
        for range in found { storage.addAttribute(.backgroundColor, value: range == currentMatch ? NSColor.findCurrent : NSColor.findMatch, range: range) }
        // A partial pass replaces only the highlights in its lines.
        let highlights = Dictionary(found.map { ($0, $0 == currentMatch) }, uniquingKeysWith: { first, _ in first })
        styling?.findHighlights = partial ? (styling?.findHighlights ?? [:]).filter { NSIntersectionRange($0.key, scope).length == 0 }.merging(highlights) { $1 } : highlights
        storage.endEditing()
        if storage !== live { Self.applyChangedAttributes(from: storage, to: live, in: partial ? scope : nil) }
        updateTypingFont(editor)
        if let editor = editor as? MarkdownTextView {
            editor.forgetImages()
            editor.updateDetailsAccessibility()
            DispatchQueue.main.async { [weak editor] in editor?.refreshTables() }
        }
    }

    /// The find matches in `range` that this lens shows: a match whose text is hidden (a marker in the Rendered lens) is not.
    func findMatches(in editor: NSTextView, storage: NSTextStorage, within range: NSRange) -> [NSRange] {
        guard !findQuery.isEmpty,
              let regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: findQuery), options: matchCase ? [] : [.caseInsensitive])
        else { return [] }
        return regex.matches(in: editor.string, range: range).map(\.range).filter { match in
            guard !markdownLens else { return true }
            if let editor = editor as? MarkdownTextView { return editor.isVisible(match, in: storage) }
            var visible = true
            storage.enumerateAttribute(.foregroundColor, in: match) { value, _, stop in
                if let color = value as? NSColor, color.alphaComponent == 0 { visible = false; stop.pointee = true }
            }
            return visible
        }
    }

    /// Moves the find highlights without a syntax pass: the previous matches lose their background (a code block's fill
    /// shows through where one covers them) and the current matches gain theirs. Syntax attributes are left alone.
    func updateFindHighlights(_ editor: NSTextView) {
        guard let storage = editor.textStorage, let styling = editor as? MarkdownTextView else { return }
        styling.paragraphPresentation?.configure(self, model: styling.model)
        let length = storage.length
        let code: [NSRange] = markdownLens ? styling.model.spans.compactMap { span in
            if case .codeBlock = span.kind { return span.content }
            return nil
        } : []
        let found = findMatches(in: editor, storage: storage, within: NSRange(location: 0, length: length))
        let highlights = Dictionary(found.map { ($0, $0 == currentMatch) }, uniquingKeysWith: { first, _ in first })
        let previous = styling.findHighlights
        storage.beginEditing()
        // Only matches that left or changed between current and not are touched.
        for (old, wasCurrent) in previous where highlights[old] != wasCurrent && NSMaxRange(old) <= length {
            storage.removeAttribute(.backgroundColor, range: old)
            for block in code {
                let overlap = NSIntersectionRange(block, old)
                if overlap.length > 0 { storage.addAttribute(.backgroundColor, value: NSColor.codeFill, range: overlap) }
            }
        }
        for (range, isCurrent) in highlights where previous[range] != isCurrent {
            storage.addAttribute(.backgroundColor, value: isCurrent ? NSColor.findCurrent : NSColor.findMatch, range: range)
        }
        storage.endEditing()
        styling.findHighlights = highlights
    }

    /// Copies `styled`'s attributes onto `live` only where they differ, so TextKit keeps the layout of unchanged text.
    /// `scope` limits the comparison to the lines a partial pass styled.
    static func applyChangedAttributes(from styled: NSAttributedString, to live: NSTextStorage, in scope: NSRange? = nil) {
        let length = min(styled.length, live.length)
        let stop = min(scope.map { NSMaxRange($0) } ?? length, length)
        var location = scope?.location ?? 0
        live.beginEditing()
        while location < stop {
            var new = NSRange(), old = NSRange()
            let attributes = styled.attributes(at: location, effectiveRange: &new)
            let current = live.attributes(at: location, effectiveRange: &old)
            let end = min(NSMaxRange(new), NSMaxRange(old), stop)
            if !(attributes as NSDictionary).isEqual(to: current) {
                live.setAttributes(attributes, range: NSRange(location: location, length: end - location))
            }
            location = end
        }
        live.endEditing()
    }

    /// Plain-text NSTextView sizes its caret from the typing font, which must follow our styled text.
    func updateTypingFont(_ editor: NSTextView) {
        let base = markdownLens ? theme.mono(14) : theme.prose(18)
        // The empty-document overlay shows a title in both lenses.
        var font = editor.string.isEmpty ? theme.prose(36, bold: true) : base
        if let storage = editor.textStorage, storage.length > 0 {
            let source = editor.string as NSString
            let location = min(editor.selectedRange().location, source.length)
            let line = source.lineRange(for: NSRange(location: location, length: 0))
            let anchor = max(line.location, location - 1)
            var nearest = Int.max
            let paragraphRange = source.paragraphRange(for: NSRange(location: location, length: 0))
            let presented = (editor as? MarkdownTextView)?.paragraphPresentation?.attributedParagraph(paragraphRange)
            let text: NSAttributedString = presented ?? storage
            let offset = presented == nil ? 0 : paragraphRange.location
            text.enumerateAttributes(in: NSRange(location: line.location - offset, length: line.length)) { attributes, localRange, _ in
                let range = NSRange(location: localRange.location + offset, length: localRange.length)
                guard let candidate = attributes[.font] as? NSFont,
                      (attributes[.foregroundColor] as? NSColor)?.alphaComponent != 0,
                      !source.substring(with: range).trimmingCharacters(in: .newlines).isEmpty else { return }
                let distance = max(range.location - anchor, anchor - (NSMaxRange(range) - 1), 0)
                if distance < nearest { nearest = distance; font = candidate }
            }
        }
        editor.typingAttributes[.font] = font
    }

    /// The height a Mermaid block takes as a diagram, or nil when it failed and shows as code with the error below.
    func diagramHeight(_ span: MarkdownModel.Span, source: NSString, dark: Bool, textView: MarkdownTextView?) -> CGFloat? {
        let diagram = source.substring(with: span.content)
        let key = MarkdownTextView.mermaidKey(diagram, dark: dark)
        let state = MermaidRenderer.shared.state(of: diagram, dark: dark, owner: textView) { [weak textView] in textView?.scheduleRenderRestyle(key) }
        switch state {
        case .rendering: return MarkdownTextView.diagramPadding * 2 + 88
        case .rendered(let image): return MarkdownTextView.fitted(image.size, width: columnWidth).height + MarkdownTextView.diagramPadding * 2
        case .evicted(let size): return MarkdownTextView.fitted(size, width: columnWidth).height + MarkdownTextView.diagramPadding * 2
        case .failed: return nil
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeEditor
        weak var editor: NSTextView?
        var lastLens = false
        var lastQuery = ""
        var lastMatchCase = false
        var lastTheme = EditorTheme()
        var lastCurrentMatch: NSRange?
        var isCreatingTitle = false
        /// Text sent to the binding that SwiftUI has not yet handed back.
        var pushedText: [String] = []
        /// True while updateNSView edits the text view, when SwiftUI state must not be written.
        var isUpdating = false
        private var writingToolsOriginalBody: String?
        var dismissedSlashLocation: Int?
        init(_ parent: NativeEditor) { self.parent = parent }
        @MainActor func handleSlashKey(_ key: SlashKey, _ slash: SlashContext) -> Bool {
            guard dismissedSlashLocation != slash.range.location else { return false }
            if key == .dismiss {
                dismissedSlashLocation = slash.range.location
                parent.onSlash(nil)
                return true
            }
            return parent.onSlashKey(key, slash)
        }
        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            // A dead key's accent stays marked until the next key; the title starts when the composed letter replaces it (#125).
            let onlyMarked = textView.hasMarkedText()
                && textView.markedRange() == NSRange(location: 0, length: (textView.string as NSString).length)
            if !isCreatingTitle, (textView as? MarkdownTextView)?.isMarkingText != true,
               textView.string.isEmpty || onlyMarked,
               let replacementString, !replacementString.isEmpty,
               !replacementString.hasPrefix("/"),
               !replacementString.contains("\n") {
                isCreatingTitle = true
                textView.insertText("# " + replacementString, replacementRange: affectedCharRange)
                isCreatingTitle = false
                return false
            }
            return true
        }
        func textDidChange(_ notification: Notification) {
            guard let editor else { return }
            // One copy for both: the binding hands this string back, and an identical string compares in O(1).
            let source = editor.string
            pushedText.append(source)
            if pushedText.count > 32 { pushedText.removeFirst() }
            parent.text = source
            if writingToolsOriginalBody == nil, (editor as? MarkdownTextView)?.isRenumbering != true { parent.onType() }
            let slash = SlashContext.detect(in: editor.string, selection: editor.selectedRange())
            if slash?.range.location != dismissedSlashLocation { dismissedSlashLocation = nil }
            parent.onSlash(dismissedSlashLocation == nil ? slash?.query : nil)
            parent.style(editor, incremental: true)
        }
        func textViewWritingToolsWillBegin(_ textView: NSTextView) {
            writingToolsOriginalBody = FrontmatterBlock.body(of: textView.string)
            parent.onWritingToolsBegin()
        }
        func textViewWritingToolsDidEnd(_ textView: NSTextView) {
            guard let original = writingToolsOriginalBody else { return }
            writingToolsOriginalBody = nil
            parent.onWritingToolsEnd(FrontmatterBlock.body(of: textView.string) != original)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor else { return }
            if isUpdating {
                DispatchQueue.main.async { [weak self] in self?.textViewDidChangeSelection(notification) }
                return
            }
            if let markdown = editor as? MarkdownTextView, markdown.rendered,
               markdown.revealDetails(containing: editor.selectedRange()) { parent.style(editor) }
            parent.selectedRange = editor.selectedRange()
            let slash = SlashContext.detect(in: editor.string, selection: editor.selectedRange())
            parent.onSlash(slash?.range.location == dismissedSlashLocation ? nil : slash?.query)
            // Moving into a typeset formula shows its LaTeX; moving out typesets it again.
            if let markdown = editor as? MarkdownTextView, markdown.rendered, markdown.editedFormula != markdown.styledEditedFormula {
                parent.style(editor, incremental: true)
            }
            parent.updateTypingFont(editor)
            if let window = editor.window {
                let selection = editor.selectedRange()
                let position = editor.firstRect(forCharacterRange: NSRange(location: selection.location, length: max(1, selection.length)), actualRange: nil)
                let contentRect = window.convertFromScreen(position)
                parent.onSelectionRect(CGRect(x: contentRect.minX, y: window.contentView!.bounds.height - contentRect.maxY, width: contentRect.width, height: contentRect.height))
            }
        }
    }
}

struct StyleKey: Equatable {
    let theme: EditorTheme
    let markdown: Bool
    let width: CGFloat
    let query: String
    let matchCase: Bool
    let match: NSRange?
    let appearance: NSAppearance.Name
    let file: URL?
    let base: URL?
    let root: URL?
    let remote: Bool

    @MainActor init(native: NativeEditor, editor: NSTextView) {
        theme = native.theme; markdown = native.markdownLens; width = native.columnWidth
        query = native.findQuery; matchCase = native.matchCase; match = native.currentMatch
        appearance = editor.effectiveAppearance.name
        file = native.fileURL; base = native.baseDirectory; root = native.bundleRoot
        remote = (editor as? MarkdownTextView)?.loadRemoteImages ?? true
    }
}

class MarkdownTextView: NSTextView {
    static let openEditors = NSHashTable<MarkdownTextView>.weakObjects()
    /// Held strongly: the layout manager keeps its delegate weakly.
    private let layoutDelegate = MarkdownLayoutDelegate()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        observeEdits()
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        observeEdits()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        observeEdits()
    }

    var documentURL: URL?
    var baseDirectory: URL?
    var bundleRoot: URL?
    var linkTargets: [String] = []
    private var isCompletingLink = false
    var columnWidth: CGFloat = 640
    var detailsOpen: [Int: Bool] = [:]
    var detailsFindMatch: NSRange?
    var rendered = true
    var tableReadingOnly = false
    weak var tableDocument: MarkdownTextView?
    var tableSourceRange: NSRange?
    /// A theme change restyles the text, which redraws its fragments; renders made with the old one are dropped.
    var theme = EditorTheme() { didSet { if theme != oldValue { releaseMath() } } }
    var loadRemoteImages = true {
        didSet {
            if !loadRemoteImages { RemoteImages.shared.release(owner: self) }
            if loadRemoteImages != oldValue { requestAssetRestyle(nil); remoteImageLoaded() }
        }
    }
    var onSlashKey: ((SlashKey, SlashContext) -> Bool)?
    /// Restyles the text, for results that arrive later, such as a rendered diagram.
    var restyle: (() -> Void)?
    /// True during a style pass; a restyle asked for meanwhile sets `restyleAfterStyling` and runs after it.
    var isStyling = false
    var restyleAfterStyling = false
    /// Local images by URL; `nil` for a file that could not be read.
    private var imageCache: [URL: NSImage?] = [:]
    private var imageStamps: [URL: FileStamp] = [:]
    private var imageCosts: [URL: Int] = [:]
    private var imageDataURIs: [URL: String] = [:]
    private var imageRequests: [URL: Task<Void, Never>] = [:]
    private var imageValidation: Task<Void, Never>?
    private var lastImageCheck = ContinuousClock.now

    /// Check cached identities on a worker; unrelated edits keep decoded images.
    func forgetImages() {
        guard !imageCache.isEmpty, imageValidation == nil, ContinuousClock.now - lastImageCheck >= .seconds(1) else { return }
        lastImageCheck = .now
        let stamps = imageStamps, urls = Array(imageCache.keys)
        let work = Task.detached(priority: .utility) { urls.filter { FileStamp(at: $0) != stamps[$0] } }
        imageValidation = Task { [weak self] in
            let changed = await work.value
            guard let self, !Task.isCancelled else { return }
            self.imageValidation = nil
            for url in changed { self.removeLocalImage(url) }
            for url in changed { self.scheduleRemoteRestyle(MarkdownTextView.imageKey(url)) }
        }
    }

    private func removeLocalImage(_ url: URL) {
        imageRequests.removeValue(forKey: url)?.cancel()
        imageCache[url] = nil
        imageStamps[url] = nil
        imageCosts[url] = nil
        imageDataURIs[url] = nil
    }

    func releaseLocalImages(keeping urls: Set<URL>) {
        for url in Set(imageCache.keys).union(imageRequests.keys).subtracting(urls) { removeLocalImage(url) }
    }
    private struct FormulaKey: Hashable {
        let latex: String
        let size: CGFloat
        let dark: Bool
    }
    private var mathCache: [FormulaKey: NSImage?] = [:]
    private var mathRequests: [FormulaKey: Task<Void, Never>] = [:]
    private var formulaCache: [FormulaKey: InlineFormula] = [:]
    private var tokenCache: [String: [(NSRange, CodeToken)]] = [:]

    func codeTokens(_ code: String) -> [(NSRange, CodeToken)] {
        if let tokens = tokenCache[code] { return tokens }
        let tokens = CodeToken.tokens(in: code)
        if code.utf8.count <= 256_000 {
            if tokenCache.count >= 32 || tokenCache.keys.reduce(0, { $0 + $1.utf8.count }) > 2_000_000 { tokenCache = [:] }
            tokenCache[code] = tokens
        }
        return tokens
    }

    func inlineFormula(_ latex: String, size: CGFloat, dark: Bool) -> InlineFormula? {
        let key = FormulaKey(latex: latex.trimmingCharacters(in: .whitespacesAndNewlines), size: size, dark: dark)
        if let formula = formulaCache[key] { return formula }
        guard let formula = InlineFormula(latex: key.latex, size: size, dark: dark) else { return nil }
        if formulaCache.count >= 256 { formulaCache = [:] }
        formulaCache[key] = formula
        return formula
    }

    func retainMath(model: MarkdownModel, dark: Bool) {
        let source = model.source as NSString
        let formulas = Set(model.spans.filter { $0.kind == .mathBlock || $0.kind == .inlineMath }
            .map { source.substring(with: $0.content).trimmingCharacters(in: .whitespacesAndNewlines) })
        for key in Set(mathCache.keys).union(mathRequests.keys) where !formulas.contains(key.latex) || key.dark != dark {
            mathRequests.removeValue(forKey: key)?.cancel()
            mathCache[key] = nil
        }
        formulaCache = formulaCache.filter { formulas.contains($0.key.latex) && $0.key.dark == dark }
        let codes = Set(model.spans.compactMap { span -> String? in
            guard case .codeBlock = span.kind else { return nil }
            return source.substring(with: span.content)
        })
        tokenCache = tokenCache.filter { codes.contains($0.key) }
    }

    private func releaseMath() {
        mathRequests.values.forEach { $0.cancel() }
        mathRequests = [:]
        mathCache = [:]
        formulaCache = [:]
        inlineFormulas = [:]
    }

    /// Visible blocks request bounded worker renders; drawing itself only reads completed images.
    func displayMath(_ latex: String, dark: Bool) -> NSImage? {
        let key = FormulaKey(latex: latex, size: 22 * theme.scale, dark: dark)
        if let settled = mathCache[key] { return settled }
        guard mathRequests[key] == nil, mathRequests.count < 4, latex.utf8.count <= 8192 else { return nil }
        let work = Task.detached(priority: .userInitiated) { Self.mathPNG(latex, size: key.size, dark: dark) }
        mathRequests[key] = Task { [weak self] in
            let data = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.mathRequests[key] = nil
            let image = data.flatMap { NSImage(data: $0) }
            image?.size = NSSize(width: (image?.size.width ?? 0) / 2, height: (image?.size.height ?? 0) / 2)
            let cost = self.mathCache.values.compactMap { $0 }.reduce(0) { $0 + $1.size.width * $1.size.height * 16 }
            if self.mathCache.count >= 64 || cost + (image.map { $0.size.width * $0.size.height * 16 } ?? 0) > 64_000_000 { self.mathCache = [:] }
            self.mathCache[key] = .some(image)
            self.needsDisplay = true
        }
        return nil
    }
    private(set) var tableOverlays: [Int: TableRowView] = [:]
    private var modelCache: (version: Int, model: MarkdownModel)?
    /// Bumped whenever the characters change (not their attributes), so caches check validity without comparing the text.
    private(set) var textVersion = 0
    private var editingObserver: NSObjectProtocol?
    private weak var observedStorage: NSTextStorage?
    private var pendingCharacterEdit: (range: NSRange, delta: Int)?
    private var multipleCharacterEdits = false
    private var styledSource: String?
    private var styleKey: StyleKey?
    lazy var paragraphStylingView = NSTextView()
    private(set) var paragraphPresentation: ParagraphPresentation?

    /// Installed for document editors. Standalone styling views and table-cell readers keep
    /// materialized attributes, since their entire contents are deliberately requested at once.
    func installParagraphPresentation() {
        guard paragraphPresentation == nil, let content = textLayoutManager?.textContentManager as? NSTextContentStorage else { return }
        let presentation = ParagraphPresentation(editor: self)
        paragraphPresentation = presentation
        content.delegate = presentation
    }

    /// Find and Replace must inspect the same presentation TextKit uses, including markers
    /// hidden in transient paragraphs that are intentionally absent from source attributes.
    func isVisible(_ range: NSRange, in styledStorage: NSAttributedString? = nil) -> Bool {
        guard let storage = styledStorage ?? textStorage, range.location != NSNotFound, NSMaxRange(range) <= storage.length else { return false }
        let source = string as NSString
        var location = range.location
        while location < NSMaxRange(range) {
            let paragraph = source.paragraphRange(for: NSRange(location: location, length: 0))
            let part = NSIntersectionRange(paragraph, range)
            let presented = paragraphPresentation?.attributedParagraph(paragraph)
            let text: NSAttributedString = presented ?? storage
            let local = NSRange(location: part.location - (presented == nil ? 0 : paragraph.location), length: part.length)
            var visible = true
            text.enumerateAttribute(.foregroundColor, in: local) { value, _, stop in
                if let color = value as? NSColor, color.alphaComponent == 0 { visible = false; stop.pointee = true }
            }
            if !visible { return false }
            location = NSMaxRange(part)
        }
        return true
    }

    func recordStyle(key: StyleKey) {
        styledSource = string
        styleKey = key
        pendingCharacterEdit = nil
        multipleCharacterEdits = false
    }

    /// The find matches currently highlighted, each marked when it is the current match, so a find change moves only the
    /// highlights that changed.
    var findHighlights: [NSRange: Bool] = [:]
    /// Assets that finished loading since the last style pass, in the form `imageKey` and `mermaidKey` build. Nil asks
    /// for a full pass, for callers that cannot name what changed.
    private var assetRestyles: Set<String>? = []

    func requestAssetRestyle(_ asset: String?) {
        guard let asset else { assetRestyles = nil; return }
        assetRestyles?.insert(asset)
    }

    func takeAssetRestyles() -> Set<String>? {
        defer { assetRestyles = [] }
        return assetRestyles
    }

    static func imageKey(_ url: URL) -> String { "image:" + url.absoluteString }
    static func mermaidKey(_ diagram: String, dark: Bool) -> String { "mermaid:\(dark):" + diagram }

    /// Whether a pass may style only some blocks: the text and style settings match the last pass and no edit is pending.
    func canRestyleRegion(key: StyleKey) -> Bool {
        styleKey == key && !multipleCharacterEdits && pendingCharacterEdit == nil && styledSource == string
    }

    /// The asset keys a span shows: an image, the `<img>` tags of an HTML block, or a Mermaid diagram.
    func assetKeys(_ span: MarkdownModel.Span, model: MarkdownModel, dark: Bool) -> [String] {
        let source = model.source as NSString
        func htmlImages(_ html: String) -> [String] {
            let tags = Self.imageTag.matches(in: html, range: NSRange(location: 0, length: (html as NSString).length))
            return tags.compactMap { Self.htmlAttribute("src", in: (html as NSString).substring(with: $0.range)) }
                .map { Self.imageKey(Self.imageURL($0, document: documentURL, baseDirectory: baseDirectory)) }
        }
        switch span.kind {
        case .image(let path, _):
            return [Self.imageKey(Self.imageURL(path, document: documentURL, baseDirectory: baseDirectory))]
        case .inlineHTML:
            return htmlImages(source.substring(with: span.range))
        case .htmlBlock:
            return htmlImages(source.substring(with: span.content))
        case .codeBlock(let language?, true) where language.lowercased() == "mermaid":
            return [Self.mermaidKey(source.substring(with: span.content), dark: dark)]
        default:
            return []
        }
    }

    private static let imageTag = try! NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: .caseInsensitive)

    /// The lines of every block that shows one of `assets`, grown until no block there reaches a block outside it, so
    /// styling just these lines matches a full pass. Nil when no block shows them.
    func assetScope(_ assets: Set<String>, model: MarkdownModel, dark: Bool, extra: [NSRange]) -> NSRange? {
        let source = model.source as NSString
        var region: NSRange?
        for span in model.spans where assetKeys(span, model: model, dark: dark).contains(where: assets.contains) {
            let lines = source.lineRange(for: span.range)
            region = region.map { NSUnionRange($0, lines) } ?? lines
        }
        guard var scope = region else { return nil }
        let candidates = model.spans.map(\.range) + model.tables.map(\.range) + model.lists.map(\.range) + extra
        var grown = true
        while grown {
            grown = false
            for candidate in candidates where NSIntersectionRange(candidate, scope).length > 0 {
                let union = NSUnionRange(scope, source.lineRange(for: candidate))
                if union != scope { scope = union; grown = true }
            }
        }
        return scope
    }

    func changedStyledParagraph(key: StyleKey) -> (range: NSRange, model: MarkdownModel)? {
        guard styleKey == key, !multipleCharacterEdits, let edit = pendingCharacterEdit,
              let styledSource, let previous = modelCache?.model, previous.source == styledSource else { return nil }
        let old = styledSource as NSString, new = string as NSString
        let oldLine = old.paragraphRange(for: NSRange(location: min(edit.range.location, old.length), length: 0))
        let newLine = new.paragraphRange(for: NSRange(location: min(edit.range.location, new.length), length: 0))
        guard oldLine.location == newLine.location, oldLine.length + edit.delta == newLine.length,
              NSMaxRange(edit.range) <= NSMaxRange(newLine), previous.styledParagraph(oldLine) != nil,
              let paragraph = model.styledParagraph(newLine) else { return nil }
        return (newLine, paragraph)
    }

    isolated deinit {
        stopObserving()
    }

    /// SwiftUI teardown can precede AppKit releasing its text view.
    func stopObserving() {
        if let content = textLayoutManager?.textContentManager as? NSTextContentStorage,
           content.delegate === paragraphPresentation { content.delegate = nil }
        paragraphPresentation = nil
        releaseMath()
        tokenCache = [:]
        RemoteImages.shared.release(owner: self)
        MermaidRenderer.shared.release(owner: self)
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        if let commandMonitor { NSEvent.removeMonitor(commandMonitor) }
        commandMonitor = nil
        onCommandKey = nil
        onCodeCopied = nil
        copiedCodeTask?.cancel()
        releaseLocalImages(keeping: [])
        imageValidation?.cancel()
        htmlLoads = [:]
        if let editingObserver { NotificationCenter.default.removeObserver(editingObserver) }
        editingObserver = nil
        observedStorage = nil
        clipObservers.forEach(NotificationCenter.default.removeObserver)
        clipObservers = []
        if let frontmatterPopoverClose { NotificationCenter.default.removeObserver(frontmatterPopoverClose) }
        frontmatterPopoverClose = nil
        tableHoverWork?.cancel()
        tableAnimation?.cancel()
        tableOfContentsUpdate?.cancel()
        for presentation in tablePresentations.values { presentation.reading.stopObserving() }
        for presentation in reusableTablePresentations { presentation.reading.stopObserving() }
        reusableTablePresentations = []
    }

    override var textContainer: NSTextContainer? {
        didSet { observeEdits() }
    }

    fileprivate func observeEdits() {
        textLayoutManager?.delegate = layoutDelegate
        if let paragraphPresentation, let content = textLayoutManager?.textContentManager as? NSTextContentStorage {
            content.delegate = paragraphPresentation
        }
        // TextKit can replace the text network after init. Observe only our storage,
        // so styling a table cell doesn't notify every other cell in the document.
        let storage = textStorage
        guard storage !== observedStorage || editingObserver == nil else { return }
        if let editingObserver { NotificationCenter.default.removeObserver(editingObserver) }
        editingObserver = nil
        if observedStorage != nil, storage !== observedStorage {
            textVersion += 1
            multipleCharacterEdits = true
        }
        observedStorage = storage
        guard let storage else { return }
        editingObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { [weak self] notification in
            guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
            let edited = ObjectIdentifier(storage)
            let range = storage.editedRange, delta = storage.changeInLength
            MainActor.assumeIsolated {
                guard let self, let current = self.textStorage, ObjectIdentifier(current) == edited else { return }
                if self.pendingCharacterEdit != nil { self.multipleCharacterEdits = true }
                let oldEnd = NSMaxRange(range) - delta
                self.detailsOpen = Dictionary(uniqueKeysWithValues: self.detailsOpen.compactMap { location, open in
                    if location < range.location { return (location, open) }
                    if location >= oldEnd { return (location + delta, open) }
                    return nil
                })
                self.pendingCharacterEdit = (range, delta)
                self.textVersion += 1
                self.scheduleTableOfContentsUpdate()
            }
        }
    }

    /// The parsed source, shared by styling, drawing and clicks until the text changes. A large document whose parse is
    /// still running reads as empty until it lands: a parse here would run a second copy on the main thread.
    var model: MarkdownModel {
        let mdx = Self.isMDX(documentURL)
        if let cached = cachedModel(mdx: mdx) { return cached }
        if needsBackgroundParse {
            parseInBackground()
            return MarkdownModel("", mdx: mdx)
        }
        let model = MarkdownModel(string, mdx: mdx)
        modelCache = (textVersion, model)
        tableRowsCache = nil
        anchorCache = nil
        return model
    }

    /// Texts at least this long (UTF-16 units) are parsed off the main thread before they are styled. A parse that long
    /// hangs the window, and styling waits for it anyway.
    static let backgroundParseLength = 100_000
    /// Posted, with the editor as its object, when a background parse caches the model.
    static let modelReady = Notification.Name("MarkdownTextView.modelReady")
    private var backgroundParse: (version: Int, text: String, task: Task<MarkdownModel, Never>)?

    /// Whether styling must wait for the current text's model, which is not cached yet and is large enough to parse in the background.
    var needsBackgroundParse: Bool {
        if cachedModel(mdx: Self.isMDX(documentURL)) != nil { return false }
        return (string as NSString).length >= Self.backgroundParseLength
    }

    /// The cached model while it describes the current text. An identical re-set bumps `textVersion` without changing the
    /// text, so the cache then adopts the new version rather than parsing the same document again.
    private func cachedModel(mdx: Bool) -> MarkdownModel? {
        guard let modelCache, modelCache.model.mdx == mdx else { return nil }
        if modelCache.version == textVersion { return modelCache.model }
        guard modelCache.model.source == string else { return nil }
        self.modelCache = (textVersion, modelCache.model)
        return modelCache.model
    }

    /// Parses the current text on a background task and restyles when it lands. A newer edit supersedes the parse, and its result is dropped.
    /// Recent background parses, offered to the next editor that opens the same text: launch can create a second editor
    /// for the document, and this keeps it from parsing again. Each offer is taken once and dropped after a few seconds.
    private static var handoffs: [(text: String, mdx: Bool, model: MarkdownModel, token: Int)] = []
    private static var handoffToken = 0

    private static func offer(_ model: MarkdownModel, text: String, mdx: Bool) {
        handoffToken += 1
        let token = handoffToken
        handoffs.append((text, mdx, model, token))
        if handoffs.count > 4 { handoffs.removeFirst() }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            handoffs.removeAll { $0.token == token }
        }
    }

    func parseInBackground() {
        // Keyed by text, not version: setting the same text again bumps the version but must not start a second parse.
        if let backgroundParse, backgroundParse.text == string { return }
        let text = string, mdx = Self.isMDX(documentURL), version = textVersion
        if let index = Self.handoffs.firstIndex(where: { $0.mdx == mdx && $0.text == text }) {
            let offered = Self.handoffs.remove(at: index)
            modelCache = (version, offered.model)
            tableRowsCache = nil
            anchorCache = nil
            NotificationCenter.default.post(name: Self.modelReady, object: self)
            DispatchQueue.main.async { [weak self] in self?.restyle?() }
            return
        }
        let task = Task.detached(priority: .userInitiated) { MarkdownModel(text, mdx: mdx) }
        backgroundParse = (version, text, task)
        Task { [weak self] in
            let model = await task.value
            guard let self, self.backgroundParse?.version == version else { return }
            self.backgroundParse = nil
            // An edit that changed the text supersedes this parse; an identical re-set keeps its result.
            guard self.string == text else { return }
            self.modelCache = (self.textVersion, model)
            self.tableRowsCache = nil
            self.anchorCache = nil
            Self.offer(model, text: text, mdx: mdx)
            NotificationCenter.default.post(name: Self.modelReady, object: self)
            self.restyle?()
        }
    }

    private(set) var tablePresentations: [Int: TableCellPresentation] = [:]
    private var reusableTablePresentations: [TableCellPresentation] = []
    private var hoveredTableRow: Int?
    /// True while a table row, column or table is dragged from its grip; hover and layout hold still meanwhile.
    var tableDragging = false
    private var tableHoverWork: DispatchWorkItem?
    private var tableAnimation: Task<Void, Never>?
    private var tableAnimatedHeights: [Int: CGFloat] = [:]
    /// Column widths by table, with the table's source text they were measured from. After an edit they hold while the
    /// table's own text is unchanged, so typing elsewhere keeps them.
    private var tableWidthCache: (width: CGFloat, values: [Int: (text: String, version: Int, widths: [CGFloat])])?
    private var tableRowsCache: (version: Int, rendered: Bool, rows: [(MarkdownTable.Row, Bool, MarkdownModel.Table, Int)], indices: [Int: Int])?
    private var tableRowIndices: [Int: Int] = [:]
    private var refreshingTables = false
    private var tableRefreshScheduled = false
    private var tableHeightRefreshScheduled = false

    func scheduleTableHeightRefresh() {
        guard !tableHeightRefreshScheduled else { return }
        tableHeightRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tableHeightRefreshScheduled = false
            autoreleasepool { self.refreshTableHeights() }
        }
    }

    func hoverTableRow(_ start: Int?) {
        guard !tableDragging else { return }
        tableHoverWork?.cancel()
        guard hoveredTableRow != start else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let previous = self.hoveredTableRow
            self.hoveredTableRow = start
            self.animateTableHeights(changed: Set([previous, start].compactMap { $0 }))
        }
        tableHoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (start == nil ? 0.06 : hoveredTableRow == nil ? 0.12 : 0.06), execute: work)
    }

    private func animateTableHeights(changed: Set<Int>) {
        tableAnimation?.cancel()
        let changed = changed.union(tableAnimatedHeights.keys)
        let rows = model.tables.flatMap { table in table.rows.filter { !$0.separator && changed.contains($0.start) }.map { ($0, table) } }
        let from = Dictionary(uniqueKeysWithValues: rows.map { row, _ in
            (row.start, tableAnimatedHeights[row.start] ?? tableRowIndices[row.start].flatMap { tableOverlays[$0]?.frame.height } ?? 43)
        })
        tableAnimatedHeights = [:]
        let to = Dictionary(uniqueKeysWithValues: rows.map { ($0.0.start, tableRowHeight($0.0, table: $0.1)) })
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, from != to else { refreshTableHeights(changed: changed); return }
        tableAnimatedHeights = from
        refreshTableHeights(changed: changed)
        let began = Date.timeIntervalSinceReferenceDate
        let version = textVersion
        tableAnimation = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self else { return }
                guard self.textVersion == version else {
                    self.tableAnimatedHeights = [:]
                    self.refreshTableHeights()
                    return
                }
                let t = min(1, CGFloat((Date.timeIntervalSinceReferenceDate - began) / 0.28))
                let eased = 1 - pow(1 - t, 3)
                self.tableAnimatedHeights = to
                for (start, target) in to { self.tableAnimatedHeights[start] = (from[start] ?? 43) + (target - (from[start] ?? 43)) * eased }
                if t == 1 { self.tableAnimatedHeights = [:] }
                self.refreshTableHeights(changed: changed)
                if t == 1 { return }
            }
        }
    }

    func refreshTableHeights(changed: Set<Int>? = nil) {
        guard rendered, let storage = textStorage else { return }
        preservingVisibleSelection {
            storage.beginEditing()
            for table in model.tables {
                for row in table.rows where !row.separator && (changed?.contains(row.start) ?? true) {
                    let style = NSMutableParagraphStyle()
                    style.minimumLineHeight = tableRowHeight(row, table: table)
                    style.maximumLineHeight = style.minimumLineHeight
                    style.lineBreakMode = .byClipping
                    if storage.attribute(.paragraphStyle, at: row.start, effectiveRange: nil) as? NSParagraphStyle != style {
                        storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: row.start, length: row.end - row.start))
                    }
                }
            }
            storage.endEditing()
            refreshTables()
        }
    }

    func tableWidths(_ table: MarkdownModel.Table) -> [CGFloat] {
        if tableWidthCache?.width != columnWidth { tableWidthCache = (columnWidth, [:]) }
        let key = table.rows.first?.start ?? 0
        if let entry = tableWidthCache?.values[key] {
            if entry.version == textVersion { return entry.widths }
            // The text changed since these widths were measured; they still hold if this table's text did not.
            let text = (string as NSString).substring(with: table.range)
            if text == entry.text {
                tableWidthCache?.values[key] = (text, textVersion, entry.widths)
                return entry.widths
            }
        }
        let source = string as NSString
        let count = table.rows.first?.cells.count ?? 0
        guard count > 0 else { return [] }
        let id = tableIDColumn(table)
        let body = table.rows.dropFirst().filter { !$0.separator }
        let compact = (0..<count).filter { col in
            if col == id { return true }
            let values = body.compactMap { row in row.cells.indices.contains(col) ? source.substring(with: row.cells[col]).trimmingCharacters(in: .whitespaces) : nil }.filter { !$0.isEmpty }
            return !values.isEmpty && values.allSatisfy { $0.count <= 12 && Double($0) != nil }
        }
        var widths = Array(repeating: columnWidth / CGFloat(count), count: count)
        if compact.count < count {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            for col in compact {
                let measured = table.rows.filter { !$0.separator && $0.cells.indices.contains(col) }.map { row in
                    (source.substring(with: row.cells[col]) as NSString).size(withAttributes: [.font: font]).width + 42
                }.max() ?? 56
                widths[col] = min(max(48, measured), columnWidth / CGFloat(count))
            }
            let remaining = columnWidth - compact.reduce(0) { $0 + widths[$1] }
            for col in widths.indices where !compact.contains(col) { widths[col] = remaining / CGFloat(count - compact.count) }
        }
        if tableWidthCache?.values.count ?? 0 >= 64 { tableWidthCache?.values = [:] }
        tableWidthCache?.values[key] = (source.substring(with: table.range), textVersion, widths)
        return widths
    }

    func tableIDColumn(_ table: MarkdownModel.Table) -> Int? {
        let source = string as NSString
        return table.rows.first?.cells.firstIndex { range in
            ["#", "id", "rank", "demand rank"].contains(source.substring(with: range).trimmingCharacters(in: .whitespaces).lowercased())
        }
    }

    func tableRowExpanded(_ row: MarkdownTable.Row) -> Bool {
        hoveredTableRow == row.start || (tableRowIndices[row.start].flatMap { tableOverlays[$0] }?.fields.contains { $0.currentEditor() != nil } == true)
    }

    func tableRowHeight(_ row: MarkdownTable.Row, table: MarkdownModel.Table) -> CGFloat {
        if let height = tableAnimatedHeights[row.start] { return height }
        guard row.start != table.rows.first?.start, tableRowExpanded(row) else { return 43 }
        let widths = tableWidths(table)
        let id = tableIDColumn(table)
        return row.cells.enumerated().map { col, range in
            let width = rowColumnWidth(col, widths: widths, cellCount: row.cells.count)
            if col == id {
                let text = (string as NSString).substring(with: range)
                let badge = TableRowView.badgeWidth(text, available: width - 28)
                return TableRowView.cellHeight(text, width: badge, id: true) + 22
            }
            return tablePresentation(range, width: width - 28, column: col, header: false, alignment: tableAlignment(col, table: table)).fullHeight + 22
        }.max() ?? 43
    }

    /// A cell's column width. Widths measured for the table can be shorter than a row (MARKIFY-2X), so a column
    /// without a measured width takes an even share of the row instead of trapping.
    func rowColumnWidth(_ col: Int, widths: [CGFloat], cellCount: Int) -> CGFloat {
        if widths.indices.contains(col) { return widths[col] }
        return columnWidth / CGFloat(max(cellCount, 1))
    }

    /// A cell's reading. The caller knows the cell's column, header and alignment, so nothing is searched for here.
    func tablePresentation(_ range: NSRange, width: CGFloat, column: Int, header: Bool, alignment: NSTextAlignment) -> TableCellPresentation {
        // Scrolling can keep the main queue busy across many refreshes. Drain TextKit's
        // temporary views here instead of retaining discarded cells until that queue idles.
        autoreleasepool {
            let presentation = tablePresentations[range.location] ?? reusableTablePresentations.popLast() ?? TableCellPresentation()
            tablePresentations[range.location] = presentation
            presentation.reading.tableSourceRange = range
            presentation.update(source: (string as NSString).substring(with: range), width: width, owner: self, header: header, alignment: alignment)
            return presentation
        }
    }

    func tableAlignment(_ column: Int, table: MarkdownModel.Table) -> NSTextAlignment {
        switch table.alignments.indices.contains(column) ? table.alignments[column] : nil {
        case .left: .left
        case .center: .center
        case .right: .right
        case nil: column == tableIDColumn(table) ? .center : .left
        }
    }

    func refreshTables() {
        guard window != nil, !refreshingTables else { return }
        refreshingTables = true
        defer { refreshingTables = false }
        autoreleasepool { refreshTableOverlays() }
    }

    private func refreshTableOverlays() {
        if !rendered {
            tableHoverWork?.cancel()
            tableAnimation?.cancel()
            hoveredTableRow = nil
            tableAnimatedHeights = [:]
        }
        if tableRowsCache?.version != textVersion || tableRowsCache?.rendered != rendered {
            let rows: [(MarkdownTable.Row, Bool, MarkdownModel.Table, Int)] = rendered ? model.tables.flatMap { table in
                table.rows.enumerated().compactMap { index, row in row.separator ? nil : (row, index == 0, table, index) }
            } : []
            tableRowsCache = (textVersion, rendered, rows, Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.0.start, $0.offset) }))
        }
        let rows = (tableRowsCache?.rows ?? []).filter { !isInClosedDetails($0.0.start) }
        tableRowIndices = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.0.start, $0.offset) })
        var wanted = Set(rows.indices)
        if rows.count > 32, let manager = textLayoutManager, let content = manager.textContentManager {
            manager.ensureLayout(for: visibleRect.insetBy(dx: 0, dy: -200))
            manager.textViewportLayoutController.layoutViewport()
            if let viewport = manager.textViewportLayoutController.viewportRange {
                let start = content.offset(from: content.documentRange.location, to: viewport.location)
                let end = content.offset(from: content.documentRange.location, to: viewport.endLocation)
                let visible = rows.indices.filter { rows[$0].0.end >= start && rows[$0].0.start <= end }
                wanted = Set(visible.flatMap { max(0, $0 - 5)...min(rows.count - 1, $0 + 5) })
            } else { wanted = Set(rows.indices.prefix(32)) }
            // Keep the field editor alive if its row scrolls out of view.
            wanted.formUnion(tableOverlays.compactMap { rows.indices.contains($0.key) && $0.value.fields.contains { $0.currentEditor() != nil } ? $0.key : nil })
        }
        if let hoveredTableRow, !wanted.contains(where: { rows[$0].0.start == hoveredTableRow }) {
            self.hoveredTableRow = nil
            tableHoverWork?.cancel()
            tableAnimation?.cancel()
            tableAnimatedHeights = [:]
            scheduleTableHeightRefresh()
        }
        // Rows shrink and diagrams finish asynchronously. Settle the prefix before reading any
        // overlay frames, so every row uses the same positions rather than estimated heights.
        if let last = wanted.max() { settleLayout(through: rows[last].0.end) }
        for (index, (row, header, table, ordinal)) in rows.enumerated() {
            guard wanted.contains(index) else { continue }
            let line = textRect(NSRange(location: row.start, length: 1))
            let overlay = tableOverlays[index] ?? TableRowView()
            if overlay.superview == nil { addSubview(overlay) }
            tableOverlays[index] = overlay
            overlay.frame = NSRect(x: 0, y: line.minY, width: columnWidth, height: tableRowHeight(row, table: table))
            overlay.owner = self
            overlay.rowStart = row.start
            overlay.widths = tableWidths(table)
            overlay.alignments = overlay.widths.indices.map { tableAlignment($0, table: table) }
            overlay.idColumn = tableIDColumn(table)
            overlay.expanded = !header && tableRowExpanded(row)
            overlay.striped = ordinal % 2 == 0
            overlay.first = header
            overlay.last = row.start == table.rows.last?.start
            overlay.onHover = { [weak self] inside in self?.hoverTableRow(inside && !header ? row.start : nil) }
            overlay.update(cells: row.cells, source: string, header: header,
                           onEdit: { [weak self] range, value in
                               self?.replaceTableCell(range, with: value) ?? range
                           },
                           onFocus: { [weak self] range in
                               self?.setSelectedRange(NSRange(location: range.location, length: 0))
                               DispatchQueue.main.async { [weak self] in
                                   self?.tableAnimation?.cancel()
                                   self?.tableAnimatedHeights = [:]
                                   self?.refreshTableHeights()
                               }
                           },
                           onTab: { [weak self] range, backward in
                               guard let self else { return }
                               self.setSelectedRange(range)
                               if self.navigateTable(backward: backward) {
                                   DispatchQueue.main.async { [weak self] in
                                       self?.refreshTables()
                                       self?.focusTableCell()
                                   }
                               }
                           })
        }
        let locations = Set(rows.enumerated().filter { wanted.contains($0.offset) }.flatMap { $0.element.0.cells.map(\.location) })
        for location in tablePresentations.keys.filter({ !locations.contains($0) }) {
            if let presentation = tablePresentations.removeValue(forKey: location) {
                presentation.removeFromSuperview()
                presentation.prepareForReuse()
                // Reuse native text views instead of churning their AppKit observers on every scroll.
                if reusableTablePresentations.count < 64 { reusableTablePresentations.append(presentation) }
                else { presentation.reading.textContainer = nil }
            }
        }
        for index in tableOverlays.keys.filter({ !wanted.contains($0) }) {
            tableOverlays[index]?.removeFromSuperview()
            tableOverlays[index] = nil
        }
    }

    /// Writes a cell edit into the Markdown source and returns the cell's new range,
    /// so the next keystroke lands correctly before the overlays re-layout.
    func replaceTableCell(_ range: NSRange, with value: String) -> NSRange {
        insertText(value, replacementRange: range)
        return NSRange(location: range.location, length: (value as NSString).length)
    }

    private func focusTableCell() {
        let selection = selectedRange()
        for overlay in tableOverlays.values {
            if let field = overlay.fields.first(where: { $0.sourceRange == selection || $0.sourceRange.location == selection.location }) {
                window?.makeFirstResponder(field)
                field.selectText(nil)
                return
            }
        }
    }

    /// True while an input method marks text, such as a dead key's accent waiting for the next key.
    private(set) var isMarkingText = false

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        isMarkingText = true
        defer { isMarkingText = false }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func keyDown(with event: NSEvent) {
        if rendered, event.keyCode == 48,
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           navigateTable(backward: event.modifierFlags.contains(.shift)) { return }
        let key: SlashKey?
        switch event.keyCode {
        case 125: key = .down
        case 126: key = .up
        case 36, 76: key = .insert
        case 53: key = .dismiss
        default: key = nil
        }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           let key, let slash = SlashContext.detect(in: string, selection: selectedRange()),
           onSlashKey?(key, slash) == true { return }
        if key == .insert, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           continueList() { return }
        super.keyDown(with: event)
    }

    private(set) var isRenumbering = false
    private var pendingEdit: (before: MarkdownList.Scan, range: NSRange, length: Int)?

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        guard super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings) else { return false }
        if rendered {
            var revealed = false
            for range in affectedRanges { revealed = revealDetails(containing: range.rangeValue) || revealed }
            if revealed { restyle?() }
        }
        if !isRenumbering {
            // Remember list structure so a list that loses its first item keeps its start number.
            if affectedRanges.count == 1, let replacement = replacementStrings?.first {
                pendingEdit = (MarkdownList.scan(model), affectedRanges[0].rangeValue, (replacement as NSString).length)
            } else { pendingEdit = nil }
        }
        return true
    }

    /// Keeps ordered lists counting up after any edit, in the same undo group as the edit.
    override func didChangeText() {
        super.didChangeText()
        closeImagePreview()
        guard !isRenumbering, !(undoManager?.isUndoing ?? false), !(undoManager?.isRedoing ?? false) else { return }
        // Typing `](` or `](/` offers the bundle's concepts.
        if !isCompletingLink, !linkTargets.isEmpty, let range = linkTargetRange, selectedRange().location > 0,
           ["(", "/"].contains((string as NSString).substring(with: NSRange(location: selectedRange().location - 1, length: 1))),
           range.length <= 1 {
            DispatchQueue.main.async { [weak self] in self?.complete(nil) }
        }
        let edit = pendingEdit
        pendingEdit = nil
        renumberLists(MarkdownList.renumbering(model, previous: edit?.before, edit: edit?.range ?? NSRange(location: 0, length: 0), length: edit?.length ?? 0))
    }

    /// Applies list number fixes as one undoable edit, keeping the caret on its text.
    private func renumberLists(_ fixes: [(range: NSRange, value: String)]) {
        guard !isRenumbering, !fixes.isEmpty, let storage = textStorage else { return }
        isRenumbering = true
        defer { isRenumbering = false }
        guard shouldChangeText(inRanges: fixes.map { NSValue(range: $0.range) }, replacementStrings: fixes.map(\.value)) else { return }
        var selection = selectedRange()
        storage.beginEditing()
        for fix in fixes.reversed() {
            storage.replaceCharacters(in: fix.range, with: fix.value)
            if NSMaxRange(fix.range) <= selection.location { selection.location += (fix.value as NSString).length - fix.range.length }
        }
        storage.endEditing()
        didChangeText()
        setSelectedRange(selection)
    }

    /// Return inside a list item starts the next item; Return on an empty item ends the list.
    func continueList() -> Bool {
        let selection = selectedRange()
        guard selection.length == 0 else { return false }
        let source = string as NSString
        let line = source.lineRange(for: NSRange(location: selection.location, length: 0))
        // The innermost item whose marker is on this line, with the caret past its marker.
        let items = model.spans.compactMap { span -> MarkdownModel.ListItem? in
            guard case .listItem(let item) = span.kind, NSLocationInRange(item.marker.location, line) else { return nil }
            return item
        }
        guard let item = items.last else { return false }
        var end = NSMaxRange(item.checkbox ?? item.marker)
        var checkbox = item.checkbox != nil
        // An empty task item has no content for GFM to hang its checkbox on, so read the box from the text.
        if !checkbox, let box = try? NSRegularExpression(pattern: #"[ \t]\[[ xX]\](?=[ \t]|$)"#).firstMatch(in: string, options: .anchored, range: NSRange(location: end, length: NSMaxRange(line) - end)) {
            end = NSMaxRange(box.range)
            checkbox = true
        }
        guard end < NSMaxRange(line), [32, 9].contains(source.character(at: end)) else { return false }
        end += 1
        guard selection.location >= end else { return false }
        let rest = source.substring(with: NSRange(location: end, length: NSMaxRange(line) - end)).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty {
            insertText("", replacementRange: NSRange(location: line.location, length: end - line.location))
            return true
        }
        let indent = source.substring(with: NSRange(location: line.location, length: item.marker.location - line.location))
        let marker = source.substring(with: item.marker)
        let next: String
        if let digits = item.digits {
            next = "\((Int(source.substring(with: digits)) ?? 0) + 1)\(marker.suffix(1)) "
        } else {
            next = marker + (checkbox ? " [ ]" : "") + " "
        }
        insertText("\n" + indent + next, replacementRange: selection)
        return true
    }

    func navigateTable(backward: Bool) -> Bool {
        guard let table = MarkdownTable.containing(model, location: selectedRange().location),
              let move = table.move(from: selectedRange().location, backward: backward) else { return false }
        switch move {
        case .select(let range): setSelectedRange(range)
        case .addRow(let replacement, let at, let caret):
            insertText(replacement, replacementRange: NSRange(location: at, length: 0))
            setSelectedRange(NSRange(location: at + caret, length: 0))
        }
        scrollRangeToVisible(selectedRange())
        return true
    }

    /// Where table commands act: the cell being edited in the Rendered lens, or the caret.
    var tableLocation: Int {
        tableOverlays.values.flatMap(\.fields).first { $0.currentEditor() != nil }?.sourceRange.location ?? selectedRange().location
    }

    func tableChange(_ edit: MarkdownTable.Edit, at location: Int) -> MarkdownTable.Change? {
        MarkdownTable.containing(model, location: location)?.change(edit, in: string, at: location)
    }

    /// Applies a row or column edit as one undoable change and moves to the cell it leaves the caret in.
    @discardableResult
    func editTable(_ edit: MarkdownTable.Edit, at location: Int? = nil) -> Bool {
        let location = location ?? tableLocation
        guard let table = MarkdownTable.containing(model, location: location), let change = table.change(edit, in: string, at: location) else { return false }
        return applyTable(change, actionName: edit.title, tableStart: table.rows[0].start, anchored: true)
    }

    /// Applies a table change as one undoable edit and moves the caret to the cell it leaves it in. `tableStart` is where
    /// the table begins once the change is applied. An anchored change keeps the table where it is on screen.
    @discardableResult
    func applyTable(_ change: MarkdownTable.Change, actionName: String, tableStart start: Int, anchored: Bool) -> Bool {
        guard let storage = textStorage else { return false }
        // The table stays where it is on screen. Restyling after the edit re-estimates the layout above it, and taking focus
        // back from a cell, selecting the new cell and refocusing it scroll, often to the top of the document (as ticking
        // a task did, issue #8), so the page is anchored on the table's first line rather than on a scroll offset.
        let clip = anchored ? enclosingScrollView?.contentView : nil
        let offset = clip.map { textRect(NSRange(location: start, length: 1)).minY - $0.bounds.minY }
        func keepPage() {
            guard let clip, let offset else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: max(0, textRect(NSRange(location: start, length: 1)).minY - offset)))
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
        // A cell field would keep showing its old text over what is now another cell.
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        breakUndoCoalescing()
        guard shouldChangeText(in: change.range, replacementString: change.replacement) else { return false }
        storage.replaceCharacters(in: change.range, with: change.replacement)
        didChangeText()
        undoManager?.setActionName(actionName)
        if let rows = model.tables.first(where: { $0.rows.first?.start == start })?.rows,
           rows.indices.contains(change.row), rows[change.row].cells.indices.contains(change.column) {
            setSelectedRange(rows[change.row].cells[change.column])
        }
        keepPage()
        // Scroll only when the cell the caret moved to is out of sight, such as a row added below the fold.
        func revealCell() {
            guard window != nil else { return }
            let cell = textRect(selectedRange())
            if !visibleRect.contains(cell) { scrollToVisible(cell.insetBy(dx: 0, dy: -12)) }
        }
        revealCell()
        if rendered {
            DispatchQueue.main.async { [weak self] in
                self?.refreshTables()
                self?.focusTableCell()
                keepPage()
                revealCell()
            }
        }
        return true
    }

    /// The rule that marks where a dragged table row, column or table will land.
    private lazy var tableDropRule: NSView = {
        let rule = NSView()
        rule.wantsLayer = true
        rule.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        rule.isHidden = true
        addSubview(rule)
        return rule
    }()

    /// Shows the drop rule over `frame` (this view's coordinates), or hides it when nil.
    func showTableDropRule(_ frame: NSRect?) {
        guard let frame else { tableDropRule.isHidden = true; return }
        tableDropRule.frame = frame
        tableDropRule.isHidden = false
    }

    /// The rect of a rendered table's rows, from its first row to its last.
    private func tableFrame(_ table: MarkdownModel.Table) -> NSRect? {
        table.rows.filter { !$0.separator }.map { row -> NSRect in
            tableRowIndices[row.start].flatMap { tableOverlays[$0]?.frame } ?? textRect(NSRange(location: row.start, length: 1))
        }.reduce(nil) { union, rect in union.map { $0.union(rect) } ?? rect }
    }

    /// The gap a table column dragged to `x` (this view's coordinates) lands in, as an index into the columns, and the
    /// rule that marks it: a vertical line along the table's height.
    func tableColumnGap(tableStart start: Int, x: CGFloat) -> (slot: Int, rule: NSRect)? {
        guard rendered, let table = model.tables.first(where: { $0.rows.first?.start == start }),
              let header = tableRowIndices[start].flatMap({ tableOverlays[$0] }), let frame = tableFrame(table) else { return nil }
        var position = header.frame.minX
        var slot = header.widths.count
        for (index, width) in header.widths.enumerated() {
            if x < position + width / 2 { slot = index; break }
            position += width
        }
        let boundary = header.widths.prefix(slot).reduce(header.frame.minX, +)
        return (slot, NSRect(x: boundary - 1, y: frame.minY, width: 2, height: frame.height))
    }

    /// The line start a table dragged to `point` (this view's coordinates) would land at, with the rule that marks it.
    /// Nil over the table itself, and inside a block a table cannot go into: code, math, quotes, callouts, lists, HTML,
    /// MDX and frontmatter.
    func tableBlockGap(tableStart start: Int, point: NSPoint) -> (location: Int, rule: NSRect)? {
        guard rendered, let table = model.tables.first(where: { $0.rows.first?.start == start }) else { return nil }
        let source = string as NSString
        let location = source.lineRange(for: NSRange(location: characterIndexForInsertion(at: point), length: 0)).location
        guard MarkdownTable(rows: table.rows, current: 0).move(to: location, in: string) != nil else { return nil }
        let closed = model.spans.contains { span in
            switch span.kind {
            case .codeBlock, .blockQuote, .callout, .listItem, .mathBlock, .htmlBlock, .frontmatter, .mdxBlock:
                span.range.location < location && location < NSMaxRange(span.range)
            default: false
            }
        }
        guard !closed else { return nil }
        // At the end of the text the rule goes under the last line.
        let y = location < source.length ? textRect(NSRange(location: location, length: 1)).minY : textRect(NSRange(location: source.length - 1, length: 1)).maxY
        return (location, NSRect(x: 0, y: y - 1, width: columnWidth, height: 2))
    }

    /// Gives a document that ends with a table an empty paragraph under it. Returns whether it added one.
    @discardableResult
    func ensureParagraphAfterTable() -> Bool {
        guard let insertion = MarkdownTable.trailingParagraph(in: string) else { return false }
        insertText(insertion.text, replacementRange: NSRange(location: insertion.location, length: 0))
        return true
    }

    /// Moves the caret from a table's last row to the paragraph under the table, as the down arrow does in Word.
    /// False when the caret is not in the last row, so the arrow keeps its normal behavior there.
    func exitTableBelow(from location: Int) -> Bool {
        guard let table = MarkdownTable.containing(model, location: location), table.current == table.rows.count - 1 else { return false }
        ensureParagraphAfterTable()
        let source = string as NSString
        var target = table.rows[table.rows.count - 1].end
        while target < source.length, source.character(at: target) == 10 { target += 1 }
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: target, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    /// Moves the whole table starting at `start` so it starts at `location`, a line start outside the table.
    @discardableResult
    func moveTable(tableStart start: Int, to location: Int) -> Bool {
        guard let table = model.tables.first(where: { $0.rows.first?.start == start }),
              let moved = MarkdownTable(rows: table.rows, current: 0).move(to: location, in: string) else { return false }
        return applyTable(moved.change, actionName: String(localized: "Move Table"), tableStart: moved.start, anchored: false)
    }

    /// Moves the column at `index` into the gap before `slot` of the table starting at `start`.
    @discardableResult
    func moveTableColumn(tableStart start: Int, from index: Int, to slot: Int) -> Bool {
        guard let table = model.tables.first(where: { $0.rows.first?.start == start }),
              let change = MarkdownTable(rows: table.rows, current: 0).moveColumn(index, to: slot, in: string) else { return false }
        return applyTable(change, actionName: String(localized: "Move Column"), tableStart: start, anchored: true)
    }

    /// The gap a table row dragged to `y` (this view's coordinates) lands in: its index in the table's rows, and the y
    /// of the rule that marks it. Nil when the row is not in a rendered table with body rows.
    func tableRowGap(rowStart: Int, y: CGFloat) -> (slot: Int, rule: CGFloat)? {
        guard rendered, let table = MarkdownTable.containing(model, location: rowStart), table.rows.count > 2 else { return nil }
        func frame(_ row: MarkdownTable.Row) -> NSRect {
            tableRowIndices[row.start].flatMap { tableOverlays[$0]?.frame } ?? textRect(NSRange(location: row.start, length: 1))
        }
        for slot in 2..<table.rows.count where y < frame(table.rows[slot]).midY {
            return (slot, frame(table.rows[slot]).minY)
        }
        return (table.rows.count, frame(table.rows[table.rows.count - 1]).maxY)
    }

    /// Moves the body row starting at `rowStart` into the gap before `slot` (an index into its table's rows).
    @discardableResult
    func moveTableRow(rowStart: Int, to slot: Int) -> Bool {
        guard let table = MarkdownTable.containing(model, location: rowStart), let index = table.rows.firstIndex(where: { $0.start == rowStart }),
              let change = table.moveRow(index, to: slot, in: string) else { return false }
        return applyTable(change, actionName: String(localized: "Move Row"), tableStart: table.rows[0].start, anchored: true)
    }

    private struct TableCommand {
        let edit: MarkdownTable.Edit
        let location: Int
    }

    /// Copies the table at `location` as Markdown source, with an HTML table for apps that paste rich text. Nothing in the
    /// document changes.
    @discardableResult
    func copyTable(at location: Int, to pasteboard: NSPasteboard = .general) async -> Bool {
        guard let table = MarkdownTable.containing(model, location: location) else { return false }
        let source = (string as NSString).substring(with: NSRange(location: table.rows[0].start, length: table.rows[table.rows.count - 1].end - table.rows[0].start))
        return await DocumentExport.copyForMedium(source, mdx: Self.isMDX(documentURL), to: pasteboard)
    }

    /// Row and column commands for the table at `location`, and copying it; none outside a table.
    func tableMenuItems(at location: Int) -> [NSMenuItem] {
        guard MarkdownTable.containing(model, location: location) != nil else { return [] }
        let groups: [[MarkdownTable.Edit]] = [[.insertRowAbove, .insertRowBelow], [.insertColumnLeft, .insertColumnRight], [.deleteRow, .deleteColumn]]
        let edits = groups.enumerated().flatMap { index, edits in
            (index > 0 ? [NSMenuItem.separator()] : []) + edits.map { edit in
                let item = NSMenuItem(title: edit.title, action: #selector(tableMenuAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = TableCommand(edit: edit, location: location)
                return item
            }
        }
        let copy = NSMenuItem(title: String(localized: "Copy Table"), action: #selector(copyTableAction(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = location
        return edits + [.separator(), copy]
    }

    @objc private func copyTableAction(_ sender: NSMenuItem) {
        guard let location = sender.representedObject as? Int else { return }
        Task { await copyTable(at: location) }
    }

    @objc private func tableMenuAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? TableCommand else { return }
        editTable(command.edit, at: command.location)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(tableMenuAction(_:)) {
            guard let command = item.representedObject as? TableCommand else { return false }
            return tableChange(command.edit, at: command.location) != nil
        }
        return super.validateMenuItem(item)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        let location = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let items = tableMenuItems(at: location)
        guard let menu, !items.isEmpty else { return menu }
        for (index, item) in (items + [.separator()]).enumerated() { menu.insertItem(item, at: index) }
        return menu
    }

    /// Task items in the Rendered lens, at any depth.
    private func tasks(in spans: [MarkdownModel.Span]? = nil) -> [MarkdownModel.ListItem] {
        guard rendered else { return [] }
        return (spans ?? model.spans).compactMap { span in
            if case .listItem(let item) = span.kind, item.checkbox != nil, !isInClosedDetails(item.marker.location) { item } else { nil }
        }
    }

    private func checkboxRect(for item: MarkdownModel.ListItem) -> NSRect? {
        guard window != nil else { return nil }
        return MarkdownLayoutFragment.checkboxRect(marker: textRect(NSRange(location: item.marker.location, length: 1)))
    }

    private var clipObservers: [NSObjectProtocol] = []

    /// Overlays placed while outside the visible area are not painted when it grows to include them.
    private func visibleAreaChanged() {
        scheduleDiagramLeases()
        for overlay in tableOverlays.values where overlay.frame.intersects(visibleRect) { overlay.needsDisplay = true }
        guard !tableRefreshScheduled, !refreshingTables, !model.tables.isEmpty else { return }
        tableRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tableRefreshScheduled = false
            self.refreshTables()
        }
    }

    /// Table overlays need a window to place themselves; the first style pass can run before the view has one.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        if let commandMonitor { NSEvent.removeMonitor(commandMonitor) }
        commandMonitor = nil
        scheduleDiagramLeases()
        guard let window else { return }
        // Owned here, not by the window's SwiftUI view: a monitor that outlives the window keeps every editor it reaches.
        commandMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.modifierFlags.contains(.command), event.window != nil, event.window === self.window { self.onCommandKey?() }
            }
            return event
        }
        // The window brought to the front renews its lease, loading again the diagrams other windows evicted.
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleDiagramLeases() }
        }
        DispatchQueue.main.async { [weak self] in self?.refreshTables() }
    }

    private var keyObserver: NSObjectProtocol?
    private var commandMonitor: Any?
    var onCommandKey: (() -> Void)?
    private var diagramLeasesScheduled = false

    /// Leases the diagrams near the visible text once the current scroll, resize or style pass settles.
    func scheduleDiagramLeases() {
        guard !diagramLeasesScheduled else { return }
        diagramLeasesScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.diagramLeasesScheduled = false
            self.leaseDiagrams()
        }
    }

    /// Leases the Mermaid diagrams within about a screen of the viewport, so eviction drops those nobody is about to see.
    func leaseDiagrams() {
        // Leasing never lays out text: laying out the viewport here can resize the view while the user types.
        // Before the first layout there is no lease; the next scroll, style pass or focus brings one.
        guard rendered, window != nil, let manager = textLayoutManager, let content = manager.textContentManager,
              let viewport = manager.textViewportLayoutController.viewportRange else {
            MermaidRenderer.shared.lease([], owner: self)
            return
        }
        let start = content.offset(from: content.documentRange.location, to: viewport.location)
        let end = content.offset(from: content.documentRange.location, to: viewport.endLocation)
        // The viewport's own length in characters stands in for a screen above and below, so no text outside it is laid out.
        let margin = max(end - start, 2000)
        let near = NSRange(location: max(0, start - margin), length: end - max(0, start - margin) + margin)
        let source = string as NSString
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let diagrams = model.spans.compactMap { span -> (source: String, dark: Bool)? in
            guard case .codeBlock(let language?, true) = span.kind, language.lowercased() == "mermaid",
                  NSIntersectionRange(span.range, near).length > 0 else { return nil }
            return (source.substring(with: span.content), dark)
        }
        MermaidRenderer.shared.lease(diagrams, owner: self)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        clipObservers.forEach(NotificationCenter.default.removeObserver)
        clipObservers = []
        guard let clip = superview as? NSClipView else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        // Scrolling moves the visible area; resizing the window grows it without a bounds change.
        clipObservers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibleAreaChanged() }
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let reflows = newSize.width != frame.width
        super.setFrameSize(newSize)
        // A new width rewraps the text above a table, moving its rows.
        if reflows, !tableOverlays.isEmpty { scheduleTableHeightRefresh() }
    }

    /// Selects `range` and scrolls its first line near the top of the page, even when it is already on screen,
    /// so a jump from the Contents or Links pane always lands in the same place.
    func reveal(_ range: NSRange) {
        setSelectedRange(range)
        window?.makeFirstResponder(self)
        guard let scroll = enclosingScrollView else { return scrollRangeToVisible(range) }
        // A distant heading still has estimated paragraphs above it. Resolve that prefix
        // before reading its position, so the first jump lands where layout will draw it.
        settleLayout(through: NSMaxRange(range))
        let clip = scroll.contentView
        let top = convert(textRect(range), to: clip).minY - 24
        var bounds = clip.bounds
        bounds.origin.y = max(0, top)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// Runs `update`, which restyles or replaces the whole text, and keeps the source line at the top of the page where
    /// it was. Restyling discards the layout of every line, so the lines above are settled before the line is read (#168).
    func preservingTopLine(_ update: (SourceAnchor) -> Void) {
        guard let clip = enclosingScrollView?.contentView, clip.documentView === self else {
            return update(SourceAnchor(source: string, selection: selectedRange(), topOffset: 0))
        }
        var topOffset = characterIndexForInsertion(at: NSPoint(x: 0, y: clip.bounds.minY))
        // A code fence is a line in the Markdown lens and no line in the Rendered one, so a fence at the top cannot be
        // held in place across both; hold the code line beside it instead.
        for span in model.spans {
            guard case .codeBlock = span.kind, span.content.length > 0,
                  let fence = span.markers.first(where: { NSLocationInRange(topOffset, $0) }) else { continue }
            topOffset = fence.location < span.content.location ? span.content.location : NSMaxRange(span.content) - 1
            break
        }
        let anchor = SourceAnchor(source: string, selection: selectedRange(), topOffset: topOffset)
        // The visual line at the top, not its source line: a long paragraph wraps differently in the other lens, so
        // its first line would put a different sentence at the top.
        let line = NSRange(location: anchor.topOffset, length: 0)
        let offset = textRect(line).minY - clip.bounds.minY
        update(anchor)
        layoutSubtreeIfNeeded()
        settleLayout(through: line.location)
        // Laying out the viewport after the jump can move the clip again (TextKit corrects its estimated heights),
        // so keep pinning the line until the page stops moving.
        for _ in 0..<5 {
            var bounds = clip.bounds
            bounds.origin.y = textRect(line).minY - offset
            let target = clip.constrainBoundsRect(bounds).origin
            if abs(target.y - clip.bounds.minY) < 0.5 { break }
            clip.scroll(to: target)
            enclosingScrollView?.reflectScrolledClipView(clip)
            textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
    }

    /// Asset and table heights can change after a Contents jump. Keep a visible caret's
    /// source line in place, but leave a reader who has scrolled away from it alone.
    private func preservingVisibleSelection(_ update: () -> Void) {
        let selection = selectedRange()
        let anchor = NSRange(location: selection.location, length: 0)
        guard let clip = enclosingScrollView?.contentView, clip.documentView === self,
              visibleRect.intersects(textRect(anchor)) else { return update() }
        let offset = textRect(anchor).minY - clip.bounds.minY
        let version = textVersion
        update()
        guard textVersion == version, selectedRange() == selection else { return }
        settleLayout(through: selection.location)
        var bounds = clip.bounds
        bounds.origin.y = textRect(anchor).minY - offset
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// Moves to the heading whose anchor (as export writes it) is `anchor`. Returns false when there is none.
    @discardableResult
    func revealAnchor(_ anchor: String) -> Bool {
        guard let heading = DocumentHeading.extract(from: model).first(where: { $0.anchor == anchor }) else { return false }
        reveal(NSRange(location: heading.range.location, length: 0))
        return true
    }

    /// The `#anchor` of the Contents card entry under `point`, in the Rendered lens.
    func tableOfContentsLink(at point: NSPoint) -> String? {
        guard rendered, let toc = TableOfContentsBlock.find(in: model) else { return nil }
        let index = characterIndexForInsertion(at: point)
        guard NSLocationInRange(index, toc.body) else { return nil }
        let link = model.spans.first { span in
            guard case .link = span.kind, NSLocationInRange(index, span.range) || index == NSMaxRange(span.range) else { return false }
            return textRect(span.content).insetBy(dx: -4, dy: -3).contains(point)
        }
        guard let link, case let .link(destination) = link.kind, destination.hasPrefix("#") else { return nil }
        return destination
    }

    private var tableOfContentsUpdate: Task<Void, Never>?

    /// Keeps a `<!-- toc -->` block in step with the headings, a moment after typing pauses. The document is scanned
    /// off the main thread; the new list is applied only if the text hasn't changed since. Undo and redo don't
    /// trigger it, so undoing an update sticks until the next edit.
    private func scheduleTableOfContentsUpdate() {
        guard undoManager?.isUndoing != true, undoManager?.isRedoing != true else { return }
        tableOfContentsUpdate?.cancel()
        let version = textVersion
        let source = string
        let mdx = Self.isMDX(documentURL)
        tableOfContentsUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            let change = await Task.detached(priority: .utility) { () -> (range: NSRange, text: String)? in
                guard (source as NSString).range(of: "toc", options: .caseInsensitive).location != NSNotFound else { return nil }
                let model = MarkdownModel(source, mdx: mdx)
                guard let toc = TableOfContentsBlock.find(in: model) else { return nil }
                let text = TableOfContentsBlock.text(DocumentHeading.extract(from: model), depth: toc.depth)
                return (source as NSString).substring(with: toc.range) == text ? nil : (toc.range, text)
            }.value
            guard let self, !Task.isCancelled, self.textVersion == version, let change else { return }
            self.replaceTableOfContents(change.range, with: change.text, automatic: true)
        }
    }

    /// Rewrites the table of contents for the current headings, as one undo step. Skips the automatic update while the
    /// caret is inside the block; `depth` (from the pane) also changes how deep it goes. Returns false when there is
    /// no table of contents or nothing changed.
    @discardableResult
    func updateTableOfContents(depth: Int? = nil) -> Bool {
        guard (string as NSString).range(of: "toc", options: .caseInsensitive).location != NSNotFound else { return false }
        let model = self.model
        guard let toc = TableOfContentsBlock.find(in: model) else { return false }
        let replacement = TableOfContentsBlock.text(DocumentHeading.extract(from: model), depth: depth ?? toc.depth)
        guard (string as NSString).substring(with: toc.range) != replacement else { return false }
        return replaceTableOfContents(toc.range, with: replacement, automatic: depth == nil)
    }

    /// Swaps in a new table of contents as one undo step, keeping the caret on its text. An automatic update leaves
    /// the block alone while the caret or selection is in it.
    @discardableResult
    private func replaceTableOfContents(_ range: NSRange, with replacement: String, automatic: Bool) -> Bool {
        guard let storage = textStorage, NSMaxRange(range) <= storage.length else { return false }
        if automatic, selectedRanges.contains(where: { NSIntersectionRange($0.rangeValue, range).length > 0 || NSLocationInRange($0.rangeValue.location, range) }) {
            return false
        }
        let selection = selectedRange()
        let delta = (replacement as NSString).length - range.length
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: replacement) else { return false }
        storage.replaceCharacters(in: range, with: replacement)
        didChangeText()
        undoManager?.setActionName("Update Table of Contents")
        if selection.location >= NSMaxRange(range) {
            setSelectedRange(NSRange(location: selection.location + delta, length: selection.length))
        }
        return true
    }

    /// The source offset at the reading line, a quarter down the page (at most 120pt), and how far through the document
    /// the page is scrolled, from 0 to 1.
    var readingPosition: (offset: Int, progress: Double) {
        guard let scroll = enclosingScrollView, let manager = textLayoutManager, let content = manager.textContentManager else { return (0, 0) }
        let visible = scroll.contentView.bounds
        let y = visible.minY + min(120, visible.height * 0.25) - textContainerOrigin.y
        let offset: Int
        if let fragment = manager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, y))) {
            offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        } else {
            offset = y <= 0 ? 0 : (string as NSString).length
        }
        let scrollable = bounds.height - visible.height
        return (offset, scrollable > 1 ? min(max(visible.minY / scrollable, 0), 1) : 1)
    }

    /// Inserts `block` at the caret as its own block, with blank lines around it, as one undo step.
    func insertBlock(_ block: String) {
        let text = string as NSString
        let range = selectedRange()
        var before = ""
        if range.location > 0, text.character(at: range.location - 1) != 0x0A { before = "\n\n" }
        else if range.location > 1, text.character(at: range.location - 2) != 0x0A { before = "\n" }
        let end = NSMaxRange(range)
        let after = end < text.length && text.character(at: end) != 0x0A ? "\n\n" : "\n"
        window?.makeFirstResponder(self)
        insertText(before + block + after, replacementRange: range)
    }

    /// Changes a link's destination from `old` to `new` in every link range given (or in its reference definition),
    /// as one undo step. Returns how many places changed.
    @discardableResult
    func replaceLinkDestination(_ old: String, with new: String, in links: [NSRange], actionName: String = "Fix Link") -> Int {
        let text = string as NSString
        var targets: [NSRange] = []
        for link in links where NSMaxRange(link) <= text.length {
            // The destination is the last copy of it inside the link: `[text](old)`, `<old>`.
            let found = text.range(of: old, options: .backwards, range: link)
            if found.location != NSNotFound { targets.append(found); continue }
            // A reference link: its definition holds the destination.
            let escaped = NSRegularExpression.escapedPattern(for: old)
            if let definition = try? NSRegularExpression(pattern: "^ {0,3}\\[[^\\]]+\\]:[ \\t]*<?(\(escaped))>?", options: .anchorsMatchLines),
               let match = definition.firstMatch(in: string, range: NSRange(location: 0, length: text.length)) {
                targets.append(match.range(at: 1))
            }
        }
        let unique = Set(targets.map { NSStringFromRange($0) }).map(NSRangeFromString).sorted { $0.location > $1.location }
        guard !unique.isEmpty, let storage = textStorage else { return 0 }
        window?.makeFirstResponder(self)
        breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
        var changed = 0
        for range in unique where shouldChangeText(in: range, replacementString: new) {
            storage.replaceCharacters(in: range, with: new)
            didChangeText()
            changed += 1
        }
        undoManager?.setActionName(actionName)
        undoManager?.endUndoGrouping()
        return changed
    }

    /// The frame of the first line segment of `range`, in this view's coordinates.
    /// `firstRect(forCharacterRange:)` answers only for text inside the viewport, and overlays also sit on text
    /// above or below it, so this asks TextKit 2's layout manager, laying the range out first.
    func textRect(_ range: NSRange) -> NSRect {
        let length = (string as NSString).length
        var range = range
        if range.length == 0, range.location < length { range.length = 1 }
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: min(range.location, length)),
              let end = content.location(start, offsetBy: min(range.length, length - min(range.location, length))),
              let textRange = NSTextRange(location: start, end: end) else { return .zero }
        manager.ensureLayout(for: textRange)
        var first: CGRect?
        manager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
            first = frame
            return false
        }
        guard let frame = first else { return .zero }
        return frame.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// TextKit 2 places text it has not laid out yet at estimated positions, and moves it once layout catches up.
    /// Lays out everything up to `location` so positions read for overlays are the ones the text settles at.
    func settleLayout(through location: Int) {
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let end = content.location(content.documentRange.location, offsetBy: min(location, (string as NSString).length)),
              let range = NSTextRange(location: content.documentRange.location, end: end) else { return }
        manager.ensureLayout(for: range)
        // The viewport keeps drawing text where it first estimated it until it lays out again.
        manager.textViewportLayoutController.layoutViewport()
    }

    /// Draws bullets, list numbers, checkboxes, images, math and chips; `dirtyRect` is in this view's coordinates.
    private var anchorCache: (version: Int, mdx: Bool, anchors: [(location: Int, span: MarkdownModel.Span)])?

    struct HTMLBlockRender {
        let text: NSAttributedString
        let scale: CGFloat
        let height: CGFloat
    }
    var htmlBlocks: [Int: HTMLBlockRender] = [:]
    /// Rendered HTML blocks by width, accent and final HTML (images inlined), so unchanged blocks skip WebKit.
    private var htmlRenderCache: [String: HTMLBlockRender] = [:]
    private var htmlLoads: [String: UUID] = [:]
    private var htmlFailures: Set<String> = []
    private var htmlCosts: [String: Int] = [:]
    private var htmlInputs: [String: String] = [:]
    private var activeHTML: Set<String> = []

    func retainHTML(_ blocks: Set<String>) {
        activeHTML = blocks
        for key in Array(htmlInputs.keys) where !blocks.contains(htmlInputs[key]!) && htmlLoads[key] == nil {
            htmlInputs[key] = nil
            htmlRenderCache[key] = nil
            htmlCosts[key] = nil
            htmlFailures.remove(key)
        }
    }
    var inlineHTMLImages: [Int: (path: String, width: CGFloat, font: NSFont)] = [:]

    static func htmlAttribute(_ name: String, in html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "(?<=\\s)" + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(["'])(.*?)\1"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)) else { return nil }
        return (html as NSString).substring(with: match.range(at: 2))
    }

    private static let invisibleHTML = try! NSRegularExpression(
        pattern: #"<!--.*?-->|<!--.*$|</?(?!(?:img|br|hr|svg|input|video|audio|iframe|object|embed|canvas|picture|meter|progress|textarea|select|button)\b)[a-z][a-z0-9-]*\b[^>]*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let inlineSVG = try! NSRegularExpression(pattern: #"<svg\b.*?</svg\s*>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// HTML a browser shows nothing for: comments and tags without text or media.
    static func isInvisibleHTML(_ html: String) -> Bool {
        invisibleHTML.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: "")
            .allSatisfy(\.isWhitespace)
    }

    func renderHTML(_ raw: String, width: CGFloat) -> HTMLBlockRender? {
        let imageTag = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: .caseInsensitive)
        let html = NSMutableString(string: raw)
        for match in (imageTag?.matches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) ?? []).reversed() {
            let tag = (raw as NSString).substring(with: match.range)
            guard let path = Self.htmlAttribute("src", in: tag) else { continue }
            let replacement: String
            switch image(for: path, embed: true) {
            case .image where ["http", "https"].contains(Self.imageURL(path, document: documentURL, baseDirectory: baseDirectory).scheme?.lowercased() ?? ""):
                // The downloaded bytes, not a TIFF of the decoded image: a screenshot as TIFF is megabytes of HTML.
                replacement = RemoteImages.shared.dataURI(of: Self.imageURL(path, document: documentURL, baseDirectory: baseDirectory)) ?? ""
            case .image:
                let url = Self.imageURL(path, document: documentURL, baseDirectory: baseDirectory)
                replacement = imageDataURIs[url] ?? ""
            case .placeholder(let message):
                html.replaceCharacters(in: match.range, with: "<span>\(MarkdownHTML.escape(message))</span>")
                continue
            }
            let updated = tag.replacingOccurrences(of: path, with: replacement)
            html.replaceCharacters(in: match.range, with: updated)
        }
        // WebKit's text import drops inline SVG but keeps images, so each drawing becomes an image of itself.
        for match in Self.inlineSVG.matches(in: html as String, range: NSRange(location: 0, length: html.length)).reversed() {
            let svg = html.substring(with: match.range)
            let opening = String(svg.prefix { $0 != ">" })
            let size = ["width", "height"].compactMap { name in Self.htmlAttribute(name, in: opening).map { " \(name)=\"\(MarkdownHTML.escape($0))\"" } }
            html.replaceCharacters(in: match.range, with: "<img src=\"data:image/svg+xml;base64,\(Data(svg.utf8).base64EncodedString())\"\(size.joined())>")
        }
        // Importing HTML goes through WebKit and is slow; a restyle reuses every block whose HTML, images included, is unchanged.
        let key = "\(width)|\(theme.accent)|\(html)"
        if let cached = htmlRenderCache[key] { return cached }
        guard htmlLoads[key] == nil, !htmlFailures.contains(key), htmlLoads.count < 2,
              key.utf8.count <= 1_000_000, htmlRenderCache.count + htmlFailures.count < 64,
              htmlCosts.values.reduce(0, +) + key.utf8.count <= 8_000_000 else { return nil }
        let token = UUID()
        let accent = theme.accent
        htmlLoads[key] = token
        htmlInputs[key] = raw
        htmlCosts[key] = key.utf8.count
        // WebKit's supported asynchronous importer keeps its work outside the typing/style call.
        // Cold WebKit startup and a busy main thread can exceed five seconds.
        NSAttributedString.loadFromHTML(string: html as String, options: [.timeout: 30]) { [weak self] parsed, _, _ in
            let imported = HTMLImportResult(parsed)
            // WebKit delivers this completion through its main-queue navigation callbacks and timeout.
            MainActor.assumeIsolated {
                guard let self, self.htmlLoads[key] == token else { return }
                self.htmlLoads[key] = nil
                guard self.activeHTML.contains(raw), self.columnWidth == width, self.theme.accent == accent else {
                    self.htmlInputs[key] = nil
                    self.htmlCosts[key] = nil
                    self.scheduleRemoteRestyle(nil)
                    return
                }
                guard let parsed = imported.text, parsed.length > 0 else { self.htmlFailures.insert(key); return }
                let text = NSMutableAttributedString(attributedString: parsed)
                let all = NSRange(location: 0, length: text.length)
                text.addAttribute(.foregroundColor, value: NSColor.labelColor, range: all)
                var links: [NSRange] = []
                text.enumerateAttribute(.link, in: all) { link, range, _ in if link != nil { links.append(range) } }
                for range in links { text.addAttribute(.foregroundColor, value: accent, range: range) }
                let cost = key.utf8.count + text.length * 64
                guard self.htmlCosts.values.reduce(0, +) - (self.htmlCosts[key] ?? 0) + cost <= 8_000_000 else { self.htmlFailures.insert(key); return }
                let size = text.size()
                let scale = min(1, width / max(size.width, 1))
                self.htmlRenderCache[key] = HTMLBlockRender(text: text, scale: scale, height: max(20, ceil(size.height * scale)))
                self.htmlCosts[key] = cost
                self.scheduleRemoteRestyle(nil)
            }
        }
        return nil
    }

    /// Where each decoration is drawn from, sorted: the character whose layout fragment draws it.
    var decorationAnchors: [(location: Int, span: MarkdownModel.Span)] {
        let model = self.model
        if let anchorCache, anchorCache.version == textVersion, anchorCache.mdx == model.mdx { return anchorCache.anchors }
        var anchors: [(location: Int, span: MarkdownModel.Span)] = []
        var firstFootnote = true
        for span in model.spans {
            switch span.kind {
            case .image(_, true): anchors.append((span.content.location, span))
            case .image(_, false), .mathBlock, .inlineMath, .frontmatter: anchors.append((span.range.location, span))
            case .htmlBlock, .inlineHTML: anchors.append((span.range.location, span))
            case .callout(_, let token): anchors.append((token.location, span))
            case .codeBlock(let language, let fenced):
                // Every block with code draws its copy button from its first line; Mermaid also draws from the fences.
                if language != nil, fenced { anchors.append((span.range.location, span)) }
                if span.content.length > 0 { anchors.append((span.content.location, span)) }
                if language != nil, fenced { anchors.append((max(span.range.location, NSMaxRange(span.range) - 1), span)) }
            case .footnoteDefinition where firstFootnote:
                firstFootnote = false
                anchors.append((span.range.location, span))
            default: break
            }
        }
        anchors.sort { $0.location < $1.location }
        anchorCache = (textVersion, model.mdx, anchors)
        return anchors
    }

    /// Spans the current fragment draws for, and the text whose decorations it owns.
    private var drawingSpans: [MarkdownModel.Span] = []
    private var anchorRange = NSRange(location: 0, length: 0)

    /// Draws the decorations anchored in `range` — images, math, diagrams, callout titles, code labels, the footnotes rule,
    /// frontmatter and image chips — in this view's coordinates. `MarkdownLayoutFragment` calls it for the text it lays out,
    /// with its context moved to view coordinates, so each decoration is drawn by exactly one fragment.
    func drawDecorations(anchoredIn range: NSRange) {
        guard rendered else { return }
        anchorRange = range
        let anchors = decorationAnchors
        // Binary search for the first anchor in range; anchors are sorted by location.
        var low = 0, high = anchors.count
        while low < high {
            let middle = (low + high) / 2
            if anchors[middle].location < range.location { low = middle + 1 } else { high = middle }
        }
        var spans: [MarkdownModel.Span] = []
        while low < anchors.count, anchors[low].location < NSMaxRange(range) {
            if spans.last != anchors[low].span { spans.append(anchors[low].span) }
            low += 1
        }
        // Rich table cells own their decorations; the hidden source row must not paint them again.
        spans.removeAll { span in isInClosedDetails(span.range.location) || model.tables.contains { NSLocationInRange(span.range.location, $0.range) } }
        drawDetails(anchoredIn: range)
        guard !spans.isEmpty else { return }
        drawingSpans = spans
        defer { drawingSpans = [] }
        drawImages(in: .infinite)
        drawHTML()
        drawMath(in: .infinite)
        drawInlineMath()
        drawDiagrams(in: .infinite)
        drawDecorations(in: .infinite)
    }

    static let imagePlaceholderHeight: CGFloat = 120

    /// A block image's drawn size: its own size, scaled down only when wider than the column.
    static func blockImageSize(_ size: NSSize, width: CGFloat) -> NSSize {
        guard size.width > 0, size.height > 0 else { return NSSize(width: width, height: imagePlaceholderHeight) }
        let scale = min(1, width / size.width)
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    /// The box a block image takes: the fitted image, or a full-width placeholder while it loads or is unavailable.
    func blockImageRectSize(_ path: String) -> NSSize {
        guard case .image(let image) = image(for: path) else { return NSSize(width: columnWidth, height: Self.imagePlaceholderHeight) }
        return Self.blockImageSize(image.size, width: columnWidth)
    }

    private func drawImages(in dirtyRect: NSRect) {
        guard window != nil else { return }
        for span in drawingSpans {
            guard case .image(let path, true) = span.kind, NSLocationInRange(span.content.location, anchorRange) else { continue }
            let caption = textRect(span.content)
            let size = blockImageRectSize(path)
            let y = span.range.location == 0 ? caption.minY + 8 : caption.minY - size.height - 8
            let rect = NSRect(x: (columnWidth - size.width) / 2, y: y, width: size.width, height: size.height)
            guard rect.intersects(dirtyRect) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).addClip()
            NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
            rect.fill()
            switch image(for: path) {
            case .image(let image):
                image.draw(in: rect)
            case .placeholder(let text):
                let label = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
                label.draw(at: NSPoint(x: rect.midX - label.size().width / 2, y: rect.midY - label.size().height / 2))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawHTML() {
        guard window != nil, let context = NSGraphicsContext.current?.cgContext else { return }
        for span in drawingSpans where NSLocationInRange(span.range.location, anchorRange) {
            switch span.kind {
            case .htmlBlock:
                guard let rendered = htmlBlocks[span.range.location] else { continue }
                let line = textRect(NSRange(location: span.range.location, length: 1))
                context.saveGState()
                context.translateBy(x: 0, y: line.minY)
                context.scaleBy(x: rendered.scale, y: rendered.scale)
                rendered.text.draw(at: .zero)
                context.restoreGState()
            case .inlineHTML:
                guard let image = inlineHTMLImages[span.range.location] else { continue }
                let line = textRect(NSRange(location: span.range.location, length: 1))
                let height = min(image.width, line.height)
                switch self.image(for: image.path) {
                case .image(let bitmap):
                    bitmap.draw(in: NSRect(x: line.minX, y: line.minY, width: image.width, height: height))
                case .placeholder:
                    break
                }
            default:
                break
            }
        }
    }

    enum ImageContent {
        case image(NSImage)
        /// What to show instead: the file name, or the host of a remote image that is off, loading or unavailable.
        case placeholder(String)
    }

    /// The image an `![](path)` shows: a file beside the document, or a remote image when Settings allows it.
    func image(for path: String, embed: Bool = false) -> ImageContent {
        let resolved = Self.imageURL(path, document: documentURL, baseDirectory: baseDirectory)
        if baseDirectory?.isFileURL == false && resolved.isFileURL { return .placeholder(String(localized: "Local image unavailable in a web document")) }
        if ["http", "https"].contains(resolved.scheme?.lowercased() ?? "") {
            let remote = resolved
            let host = remote.host() ?? path
            guard loadRemoteImages else { return .placeholder(String(localized: "Remote image — \(host)")) }
            switch RemoteImages.shared.state(of: remote, owner: self, onChange: { [weak self] in self?.scheduleRemoteRestyle(MarkdownTextView.imageKey(remote)) }) {
            case .loaded(let image): return .image(image)
            case .loading: return .placeholder(String(localized: "Loading image — \(host)"))
            case .failed: return .placeholder(String(localized: "Image unavailable — \(host)"))
            }
        }
        let url = resolved
        if let cached = imageCache[url], !embed || cached == nil || imageDataURIs[url] != nil {
            return cached.map(ImageContent.image) ?? .placeholder(String(localized: "Image unavailable — \(url.lastPathComponent)"))
        }
        guard imageRequests[url] == nil, imageRequests.count < 4, imageCache.count < 64 else {
            return imageCache[url]?.map(ImageContent.image) ?? .placeholder(String(localized: "Loading image — \(url.lastPathComponent)"))
        }
        let work = Task.detached(priority: .utility) { () -> (FileStamp, CGImage, String?)? in
            guard let stamp = FileStamp(at: url), let data = try? FileRead.data(at: url, maximumBytes: 10_000_000),
                  let image = ImagePreparation.decode(data), FileStamp(at: url) == stamp, !Task.isCancelled else { return nil }
            let uri = embed ? ImagePreparation.png(image).map { "data:image/png;base64," + $0.base64EncodedString() } : nil
            return (stamp, image, uri)
        }
        imageRequests[url] = Task { [weak self] in
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.imageRequests[url] = nil
            if let (stamp, image, uri) = result {
                let cost = image.bytesPerRow * image.height + (uri?.utf8.count ?? 0)
                if self.imageCosts.values.reduce(0, +) - (self.imageCosts[url] ?? 0) + cost <= 64_000_000 {
                    self.imageCache[url] = .some(NSImage(cgImage: image, size: .zero))
                    self.imageCosts[url] = cost
                    self.imageDataURIs[url] = uri
                } else { self.imageCache[url] = .some(nil) }
                self.imageStamps[url] = stamp
            } else { self.imageCache[url] = .some(nil) }
            self.scheduleRemoteRestyle(MarkdownTextView.imageKey(url))
        }
        return imageCache[url]?.map(ImageContent.image) ?? .placeholder(String(localized: "Loading image — \(url.lastPathComponent)"))
    }

    private func remoteImageLoaded() {
        // Fragments draw images; restyling lays them out again with the loaded image.
        preservingVisibleSelection { restyle?() }
        if let previewSpan { showImagePreview(for: previewSpan, force: true) }
    }

    private var remoteRestyleScheduled = false
    func scheduleRenderRestyle(_ asset: String?) { scheduleRemoteRestyle(asset) }
    /// Every style pass asks again for each image still loading, so one arrival can carry many callbacks,
    /// and several images arrive together: they share one restyle on the next turn of the run loop.
    private func scheduleRemoteRestyle(_ asset: String?) {
        requestAssetRestyle(asset)
        guard !remoteRestyleScheduled else { return }
        remoteRestyleScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            remoteRestyleScheduled = false
            autoreleasepool { remoteImageLoaded() }
        }
    }

    static let diagramPadding: CGFloat = 16
    static let diagramErrorHeight: CGFloat = 48

    /// A diagram's size inside the code container, scaled down to fit the column.
    static func fitted(_ size: NSSize, width: CGFloat) -> NSSize {
        let room = width - diagramPadding * 2
        let scale = size.width > room ? room / size.width : 1
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    /// Mermaid blocks: the rendered diagram in the code container, a placeholder while it renders,
    /// or mermaid's message under the source when it cannot be parsed.
    private func drawDiagrams(in dirtyRect: NSRect) {
        guard window != nil else { return }
        let source = string as NSString
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        func rect(_ range: NSRange) -> NSRect { textRect(range) }
        for span in drawingSpans {
            guard case .codeBlock(let language?, true) = span.kind, language.lowercased() == "mermaid",
                  let state = MermaidRenderer.shared.cached(source.substring(with: span.content), dark: dark) else { continue }
            if case .failed(let message) = state {
                // The message belongs to the closing fence's line, the label to the first line of code.
                if span.content.length > 0, NSLocationInRange(span.content.location, anchorRange) { drawCodeHeader(span, language: language) }
                guard NSLocationInRange(max(span.range.location, NSMaxRange(span.range) - 1), anchorRange) else { continue }
                let last = rect(NSRange(location: max(span.range.location, NSMaxRange(span.range) - 1), length: 1))
                let body = span.content.length > 0 ? rect(NSRange(location: span.content.location, length: 1)).minX : last.minX
                let text = NSAttributedString(string: message, attributes: [.font: theme.ui(12), .foregroundColor: NSColor.systemRed])
                // Drawn in the paragraph spacing reserved under the closing fence.
                let frame = NSRect(x: body, y: last.maxY + 4, width: columnWidth - body, height: (Self.diagramErrorHeight - 8) * theme.scale)
                guard frame.intersects(dirtyRect) else { continue }
                text.draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                continue
            }
            guard NSLocationInRange(span.range.location, anchorRange) else { continue }
            let line = rect(NSRange(location: span.range.location, length: 1))
            let container = NSRect(x: 0, y: line.minY, width: columnWidth, height: line.height)
            guard container.intersects(dirtyRect) else { continue }
            NSColor.codeFill.setFill()
            NSBezierPath(roundedRect: container, xRadius: 12, yRadius: 12).fill()
            drawCodeHeader(span, language: language)
            switch state {
            case .rendered(let image):
                let size = Self.fitted(image.size, width: columnWidth)
                image.draw(in: NSRect(x: container.midX - size.width / 2, y: container.midY - size.height / 2, width: size.width, height: size.height))
            default:
                let text = NSAttributedString(string: String(localized: "Rendering diagram…"), attributes: [.font: theme.ui(12), .foregroundColor: NSColor.secondaryLabelColor])
                text.draw(at: NSPoint(x: container.midX - text.size().width / 2, y: container.midY - text.size().height / 2))
            }
        }
    }

    /// Resolves an image destination against the document's folder; inserted paths are percent-encoded.
    static func imageURL(_ path: String, document: URL?, baseDirectory: URL? = nil) -> URL {
        if let baseDirectory, !baseDirectory.isFileURL,
           let remote = URL(string: path, relativeTo: baseDirectory)?.absoluteURL { return remote }
        if let absolute = URL(string: path), absolute.scheme != nil { return absolute }
        let base = document?.deletingLastPathComponent() ?? baseDirectory ?? URL(fileURLWithPath: "/")
        return URL(fileURLWithPath: path.removingPercentEncoding ?? path, relativeTo: base).standardizedFileURL
    }

    private func drawMath(in dirtyRect: NSRect) {
        guard window != nil else { return }
        let source = string as NSString
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        for span in drawingSpans where span.kind == .mathBlock && NSLocationInRange(span.range.location, anchorRange) {
            let line = textRect(NSRange(location: span.range.location, length: 1))
            let rect = NSRect(x: 0, y: line.midY - 40, width: columnWidth, height: 80)
            guard rect.intersects(dirtyRect) else { continue }
            let latex = source.substring(with: span.content).trimmingCharacters(in: .whitespacesAndNewlines)
            if let image = displayMath(latex, dark: dark) {
                let frame = NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                                   width: image.size.width, height: image.size.height)
                image.draw(in: frame)
            } else {
                (latex as NSString).draw(at: NSPoint(x: rect.minX, y: rect.midY - 11),
                                         withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.secondaryLabelColor])
            }
        }
    }

    /// Inline formulas typeset by the last style pass, by their span's location; a formula being edited has none.
    var inlineFormulas: [Int: InlineFormula] = [:]
    /// The formula the last style pass showed as source, so a selection change restyles only when it changes.
    var styledEditedFormula: Int?

    /// True while the caret or selection touches `span`, so its source shows for editing.
    func isEditing(_ span: MarkdownModel.Span) -> Bool {
        if tableReadingOnly { return false }
        let selection = selectedRange()
        return selection.location <= NSMaxRange(span.range) && NSMaxRange(selection) >= span.range.location
    }

    /// The inline math span the caret is in, if any; entering or leaving one restyles it.
    var editedFormula: Int? {
        model.spans.first { $0.kind == .inlineMath && isEditing($0) }?.range.location
    }

    /// Inline formulas sit on the text's baseline, in the room their hidden source leaves.
    private func drawInlineMath() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for span in drawingSpans where span.kind == .inlineMath && NSLocationInRange(span.range.location, anchorRange) {
            guard let formula = inlineFormulas[span.range.location], let baseline = baselineY(at: span.range.location) else { continue }
            let x = textRect(NSRange(location: span.range.location, length: 1)).minX
            formula.draw(in: context, x: x, baseline: baseline)
        }
    }

    /// The baseline of the line holding `location`, in view coordinates.
    func baselineY(at location: Int) -> CGFloat? {
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let target = content.location(content.documentRange.location, offsetBy: location),
              let fragment = manager.textLayoutFragment(for: target) else { return nil }
        let offset = content.offset(from: fragment.rangeInElement.location, to: target)
        let line = fragment.textLineFragments.first { NSLocationInRange(offset, $0.characterRange) } ?? fragment.textLineFragments.last
        guard let line else { return nil }
        return fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + line.glyphOrigin.y + textContainerOrigin.y
    }

    func renderMath(_ latex: String, dark: Bool) -> NSImage? {
        guard let data = Self.mathPNG(latex, size: 22 * theme.scale, dark: dark),
              let image = NSImage(data: data) else { return nil }
        image.size = NSSize(width: image.size.width / 2, height: image.size.height / 2)
        return image
    }

    nonisolated private static func mathPNG(_ latex: String, size: CGFloat, dark: Bool) -> Data? {
        guard !Task.isCancelled, latex.utf8.count <= 8192,
              let list = try? SwaTexEngine.displayList(for: latex, style: .display, color: dark ? .white : .black) else { return nil }
        let options = RenderOptions(fontSize: size, padding: 2)
        let metrics = DisplayListRenderer.metrics(for: list, options: options)
        guard !Task.isCancelled, metrics.width.isFinite, metrics.height.isFinite,
              metrics.width <= 2048, metrics.height <= 2048, metrics.width * metrics.height <= 1_000_000 else { return nil }
        return ImageRenderer.png(for: list, options: options)
    }

    /// A fenced Mermaid block's settled render, failure included; nil for other code or a diagram not yet requested.
    private func mermaidState(_ span: MarkdownModel.Span) -> MermaidRenderer.State? {
        guard case .codeBlock(let language?, true) = span.kind, language.lowercased() == "mermaid" else { return nil }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return MermaidRenderer.shared.cached((string as NSString).substring(with: span.content), dark: dark)
    }

    /// The copy button in a code block's top padding, at the box's right edge; drawing and clicks share it.
    /// A rendered diagram's button sits in its container, which replaces the code.
    func codeCopyButtonRect(_ span: MarkdownModel.Span) -> NSRect? {
        guard rendered, case .codeBlock = span.kind, span.content.length > 0 else { return nil }
        let size = 18 * theme.scale
        let labelHeight = ("Ag" as NSString).size(withAttributes: [.font: theme.ui(11, weight: .medium)]).height
        let top: CGFloat
        if let state = mermaidState(span), !{ if case .failed = state { true } else { false } }() {
            top = textRect(NSRange(location: span.range.location, length: 1)).minY + 8
        } else {
            top = textRect(NSRange(location: span.content.location, length: 1)).minY - 12 * theme.scale
        }
        // Clear of the vertical scroller, which overlays the column's right edge; its legacy width also covers an expanded overlay one.
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return NSRect(x: columnWidth - scroller - 6 - size, y: top + labelHeight / 2 - size / 2, width: size, height: size)
    }

    /// The code block whose copy button was just clicked, drawn in green until the flash ends.
    private var copiedCodeBlock: Int?
    private var copiedCodeTask: Task<Void, Never>?
    /// The code block whose copy button is under the pointer.
    private var hoveredCodeBlock: Int?
    /// Reports a code block copy, so the window shows the same notice as Copy All.
    var onCodeCopied: ((Bool) -> Void)?

    /// The copy button and, right-aligned against it, the language label; a long name truncates rather than reach the code.
    private func drawCodeHeader(_ span: MarkdownModel.Span, language: String?) {
        guard let button = codeCopyButtonRect(span) else { return }
        let copied = copiedCodeBlock == span.range.location
        let hovered = hoveredCodeBlock == span.range.location
        if copied || hovered {
            (copied ? NSColor.systemGreen.withAlphaComponent(0.2) : NSColor.labelColor.withAlphaComponent(0.1)).setFill()
            NSBezierPath(roundedRect: button, xRadius: 5 * theme.scale, yRadius: 5 * theme.scale).fill()
        }
        // systemGreen adapts to light and dark appearances.
        let color: NSColor = copied ? .systemGreen : hovered ? .labelColor : .secondaryLabelColor
        if let symbol = NSImage(systemSymbolName: copied ? "checkmark" : "doc.on.doc", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13 * theme.scale, weight: .semibold).applying(.init(paletteColors: [color]))) {
            symbol.draw(in: NSRect(x: button.midX - symbol.size.width / 2, y: button.midY - symbol.size.height / 2,
                                   width: symbol.size.width, height: symbol.size.height))
        }
        guard let language, !language.isEmpty else { return }
        let label = NSAttributedString(string: language, attributes: [
            .font: theme.ui(11, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor])
        let width = min(ceil(label.size().width), max(40, columnWidth / 2))
        let height = label.size().height
        label.draw(with: NSRect(x: button.minX - 6 * theme.scale - width, y: button.midY - height / 2, width: width, height: height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// The code block with a copy button at `point`, in the Rendered lens.
    private func codeBlock(withCopyButtonAt point: NSPoint) -> MarkdownModel.Span? {
        guard rendered else { return nil }
        // The button sits in the padding above the first line of code, so only the blocks at or just below the point qualify.
        let near = [point, NSPoint(x: point.x, y: point.y + 20 * theme.scale)].map { characterIndexForInsertion(at: $0) }
        return model.spans.first { span in
            guard !isInClosedDetails(span.range.location), case .codeBlock = span.kind, near.contains(where: { NSLocationInRange($0, span.range) }) else { return false }
            return codeCopyButtonRect(span)?.insetBy(dx: -4, dy: -4).contains(point) == true
        }
    }

    /// Copies a code block's content as written, without its fences, and flashes its button.
    func copyCode(_ span: MarkdownModel.Span, to pasteboard: NSPasteboard = .general) {
        let code = (string as NSString).substring(with: span.content)
        let copied = DocumentExport.copyAll(code, to: pasteboard)
        onCodeCopied?(copied)
        guard copied else { return }
        copiedCodeTask?.cancel()
        let previous = copiedCodeBlock
        copiedCodeBlock = span.range.location
        redrawCodeHeader(previous)
        redrawCodeHeader(span.range.location)
        copiedCodeTask = Task { [weak self] in
            // As long as the copy notice stays up.
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let self else { return }
            self.copiedCodeBlock = nil
            self.redrawCodeHeader(span.range.location)
        }
    }

    /// Repaints the copy button of the code block starting at `location`. TextKit 2 draws each layout fragment in its own
    /// layer-backed subview, which marking this view alone leaves as it was.
    private func redrawCodeHeader(_ location: Int?) {
        guard let location, let span = model.spans.first(where: { span in
                  guard case .codeBlock = span.kind else { return false }
                  return span.range.location == location
              }),
              let button = codeCopyButtonRect(span)?.insetBy(dx: -4, dy: -4) else { return }
        func mark(_ view: NSView) {
            let rect = view.convert(button, from: self)
            guard view.bounds.intersects(rect) else { return }
            view.setNeedsDisplay(rect)
            view.subviews.forEach(mark)
        }
        setNeedsDisplay(button)
        subviews.forEach(mark)
    }

    /// Callout titles, code headers, the footnotes rule and the frontmatter chip row.
    private func drawDecorations(in dirtyRect: NSRect) {
        guard window != nil else { return }
        func rect(_ range: NSRange) -> NSRect { textRect(range) }

        for span in drawingSpans {
            switch span.kind {
            case .callout(let type, let range):
                guard NSLocationInRange(range.location, anchorRange) else { continue }
                let token = rect(range)
                guard token.intersects(dirtyRect.insetBy(dx: 0, dy: -20)) else { continue }
                let title = NSAttributedString(string: Callout.title(type), attributes: [
                    .font: theme.ui(13, weight: .semibold), .foregroundColor: Callout.color(type, accent: theme.accent)])
                title.draw(at: NSPoint(x: token.minX, y: token.maxY - title.size().height))
            case .image(let path, false):
                guard NSLocationInRange(span.range.location, anchorRange),
                      let frame = inlineImageChipFrame(span), frame.intersects(dirtyRect) else { continue }
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2).fill()
                let symbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 11 * theme.scale, weight: .medium).applying(.init(hierarchicalColor: .secondaryLabelColor)))
                if let symbol {
                    symbol.draw(in: NSRect(x: frame.minX + 9 * theme.scale, y: frame.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height))
                }
                let alt = (string as NSString).substring(with: span.content)
                let text = NSAttributedString(string: alt.isEmpty ? (path as NSString).lastPathComponent : alt,
                                              attributes: [.font: theme.ui(11.5, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
                if !alt.isEmpty { text.draw(at: NSPoint(x: rect(span.content).minX, y: frame.midY - text.size().height / 2)) }
            case .codeBlock(let language, _) where span.content.length > 0 && mermaidState(span) == nil:
                // Mermaid blocks with a render (or its message) draw their header in `drawDiagrams`.
                guard NSLocationInRange(span.content.location, anchorRange),
                      let button = codeCopyButtonRect(span), button.intersects(dirtyRect.insetBy(dx: 0, dy: -20)) else { continue }
                drawCodeHeader(span, language: language)
            default:
                break
            }
        }
        if let first = drawingSpans.first(where: { if case .footnoteDefinition = $0.kind { true } else { false } }),
           NSLocationInRange(first.range.location, anchorRange),
           first.range.location == model.spans.first(where: { if case .footnoteDefinition = $0.kind { true } else { false } })?.range.location {
            let line = rect(NSRange(location: first.range.location, length: 1))
            let y = line.minY - 12 * theme.scale
            if dirtyRect.minY <= y, y <= dirtyRect.maxY {
                NSColor.separatorColor.setFill()
                NSRect(x: 0, y: y, width: columnWidth, height: 1).fill()
            }
        }
        if let frontmatter = Frontmatter.parse(string), NSLocationInRange(frontmatter.range.location, anchorRange) {
            for (chip, frame) in frontmatterChips(frontmatter) where frame.intersects(dirtyRect) {
                if let fill = chip.fill {
                    fill.setFill()
                    NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2).fill()
                }
                chip.text.draw(at: NSPoint(x: frame.minX + (chip.fill != nil ? 9 : 0), y: frame.midY - chip.text.size().height / 2))
            }
        }
    }

    static func isMDX(_ url: URL?) -> Bool { url?.pathExtension.lowercased() == "mdx" }

    static let chipLead: CGFloat = 26
    static let chipTrail: CGFloat = 9

    // Equal ASCII advances let adjacent hidden characters share kern runs without changing their zero width.
    static let hiddenFont = NSFont.monospacedSystemFont(ofSize: 1, weight: .regular)
    private static var hiddenAdvances: [String: CGFloat] = [:]

    /// The advance of a character in the 1pt font hidden markers use.
    static func hiddenAdvance(_ character: String) -> CGFloat {
        if let advance = hiddenAdvances[character] { return advance }
        let advance = (character as NSString).size(withAttributes: [.font: hiddenFont]).width
        hiddenAdvances[character] = advance
        return advance
    }

    /// The capsule an inline image is drawn as, on the line where it starts.
    func inlineImageChipFrame(_ span: MarkdownModel.Span) -> NSRect? {
        guard rendered, window != nil else { return nil }
        func rect(_ range: NSRange) -> NSRect { textRect(range) }
        let whole = rect(span.range)
        let height = ("Ag" as NSString).size(withAttributes: [.font: theme.ui(11.5, weight: .medium)]).height + 6
        return NSRect(x: whole.minX, y: whole.midY - height / 2, width: whole.width, height: height)
    }

    private var hoverArea: NSTrackingArea?
    private(set) var previewPopover: NSPopover?
    private var previewSpan: MarkdownModel.Span?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        updateImagePreview(at: point)
        let code = codeBlock(withCopyButtonAt: point)?.range.location
        if code != nil { NSCursor.pointingHand.set() }
        if code != hoveredCodeBlock {
            let previous = hoveredCodeBlock
            hoveredCodeBlock = code
            redrawCodeHeader(previous)
            redrawCodeHeader(code)
        }
    }

    fileprivate func updateImagePreview(at point: NSPoint) {
        let hit = model.spans.first { span in
            guard !isInClosedDetails(span.range.location), case .image(_, false) = span.kind else { return false }
            return inlineImageChipFrame(span)?.contains(point) == true
        }
        if let hit { showImagePreview(for: hit) } else { closeImagePreview() }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        closeImagePreview()
        if let hovered = hoveredCodeBlock {
            hoveredCodeBlock = nil
            redrawCodeHeader(hovered)
        }
    }

    /// Hovering an inline image chip previews the image in a popover.
    private func showImagePreview(for span: MarkdownModel.Span, force: Bool = false) {
        guard case .image(let path, false) = span.kind, let frame = inlineImageChipFrame(span) else { return }
        if !force, previewPopover?.isShown == true, previewSpan?.range == span.range { return }
        closeImagePreview()
        let content: NSView
        switch image(for: path) {
        case .image(let image):
            let scale = min(1, 320 / max(image.size.width, 1), 240 / max(image.size.height, 1))
            let view = NSImageView(frame: NSRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale))
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            content = view
        case .placeholder(let text):
            let label = NSTextField(labelWithString: text)
            label.textColor = .secondaryLabelColor
            label.sizeToFit()
            content = label
        }
        let container = NSView(frame: content.frame.insetBy(dx: -8, dy: -8).offsetBy(dx: 8, dy: 8))
        content.frame.origin = NSPoint(x: 8, y: 8)
        container.addSubview(content)
        let controller = NSViewController()
        controller.view = container
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.show(relativeTo: frame, of: self, preferredEdge: .maxY)
        previewPopover = popover
        previewSpan = span
    }

    fileprivate func closeImagePreview() {
        previewPopover?.close()
        previewPopover = nil
        previewSpan = nil
    }

    /// One item in the frontmatter row: a capsule when it has a fill, plain text otherwise; `link` makes it follow a destination.
    struct FrontmatterChip {
        let text: NSAttributedString
        let fill: NSColor?
        var link: String? = nil
    }

    /// The OKF reading of the frontmatter, reparsed only when the YAML changes.
    private func okfConcept(_ frontmatter: Frontmatter) -> OKFConcept? {
        let yaml = (string as NSString).substring(with: frontmatter.body)
        if let cached = conceptCache, cached.yaml == yaml { return cached.concept }
        let concept = (try? OKFConcept(yaml: yaml)).flatMap { $0.isConcept ? $0 : nil }
        conceptCache = (yaml, concept)
        return concept
    }
    private var conceptCache: (yaml: String, concept: OKFConcept?)?

    /// Type, status, staleness and trust badges for an OKF concept, ahead of the tags.
    private func okfChips(_ concept: OKFConcept) -> [FrontmatterChip] {
        let font = theme.ui(11.5, weight: .medium)
        func chip(_ text: String, _ color: NSColor, filled: Bool = true) -> FrontmatterChip {
            FrontmatterChip(text: NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]),
                            fill: filled ? color.withAlphaComponent(0.13) : nil)
        }
        var chips = [chip(concept.type ?? "", theme.accent)]
        switch concept.status {
        case .stable: break
        case .draft: chips.append(chip(String(localized: "Draft"), .systemOrange))
        case .deprecated: chips.append(chip(String(localized: "Deprecated"), .systemRed))
        case .other(let raw): chips.append(chip(raw, .secondaryLabelColor))
        }
        if concept.isStale() { chips.append(chip(String(localized: "Stale"), .systemOrange)) }
        switch concept.trustTier {
        case .humanReviewed: chips.append(chip(String(localized: "✓ Reviewed"), .systemGreen))
        case .machineConfirmed: chips.append(chip(String(localized: "Machine-confirmed"), .secondaryLabelColor))
        case .unverified: chips.append(chip(String(localized: "Unverified"), .tertiaryLabelColor, filled: false))
        }
        return chips
    }

    /// Chip layout for the frontmatter row: OKF badges, tags as capsules, the date as plain text, then the OKF resource link.
    private func frontmatterChips(_ frontmatter: Frontmatter) -> [(chip: FrontmatterChip, frame: NSRect)] {
        guard window != nil else { return [] }
        let line = textRect(NSRange(location: frontmatter.range.location, length: 1))
        let font = theme.ui(11.5, weight: .medium)
        let tagFill = NSColor.labelColor.withAlphaComponent(0.06)
        let concept = okfConcept(frontmatter)
        var items = concept.map(okfChips) ?? []
        items += frontmatter.tags.map { FrontmatterChip(text: NSAttributedString(string: $0, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]), fill: tagFill) }
        if let date = frontmatter.displayDate {
            items.append(FrontmatterChip(text: NSAttributedString(string: date, attributes: [.font: theme.ui(11.5), .foregroundColor: NSColor.secondaryLabelColor]), fill: nil))
        }
        if let resource = concept?.resource {
            let label = URL(string: resource)?.host() ?? (resource as NSString).lastPathComponent
            items.append(FrontmatterChip(text: NSAttributedString(string: "↗ " + label, attributes: [.font: theme.ui(11.5), .foregroundColor: theme.accent]), fill: nil, link: resource))
        }
        if items.isEmpty {
            items.append(FrontmatterChip(text: NSAttributedString(string: String(localized: "Frontmatter"), attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]), fill: tagFill))
        }
        var x: CGFloat = 0
        return items.compactMap { item in
            let width = item.text.size().width + (item.fill != nil ? 18 : 0)
            // Chips past the column edge are dropped rather than drawn outside it.
            guard x + width <= columnWidth || x == 0 else { return nil }
            let height = item.text.size().height + 6
            let frame = NSRect(x: x, y: line.midY - height / 2, width: width, height: height)
            x += width + 6
            return (item, frame)
        }
    }

    /// Edits the frontmatter YAML in a small popover, writing it back to the source as one undoable change.
    private func editFrontmatter(_ frontmatter: Frontmatter, at frame: NSRect) {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 120))
        editor.isRichText = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.string = (string as NSString).substring(with: frontmatter.body)
        let scroll = NSScrollView(frame: editor.frame)
        scroll.documentView = editor
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        editor.drawsBackground = false
        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        let body = frontmatter.body
        let original = editor.string
        frontmatterPopoverClose = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: popover, queue: .main) { [weak self, weak editor] _ in
            MainActor.assumeIsolated {
                guard let self, let editor else { return }
                if let token = self.frontmatterPopoverClose { NotificationCenter.default.removeObserver(token) }
                self.frontmatterPopoverClose = nil
                if editor.string != original, NSMaxRange(body) <= (self.string as NSString).length {
                    self.insertText(editor.string, replacementRange: body)
                }
            }
        }
        popover.show(relativeTo: frame, of: self, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeFirstResponder(editor)
    }
    private var frontmatterPopoverClose: NSObjectProtocol?

    override func mouseDown(with event: NSEvent) {
        closeImagePreview()
        let point = convert(event.locationInWindow, from: nil)
        if rendered, let section = model.details.first(where: { !isInClosedDetails($0.summary.location) && detailsRect($0).contains(point) }) {
            toggleDetails(section)
            return
        }
        if rendered, let frontmatter = Frontmatter.parse(string),
           let hit = frontmatterChips(frontmatter).first(where: { $0.frame.contains(point) }) {
            if let link = hit.chip.link { return Knowledge.follow(link, title: nil, from: documentURL, bundleRoot: bundleRoot, baseDirectory: baseDirectory) }
            return editFrontmatter(frontmatter, at: hit.frame)
        }
        if let code = codeBlock(withCopyButtonAt: point) { return copyCode(code) }
        if event.modifierFlags.contains(.command), followFootnote(at: characterIndexForInsertion(at: point)) { return }
        // In the Rendered lens, a click on a Contents card entry goes to its heading, as in a book's contents.
        if rendered, !event.modifierFlags.contains(.shift), let link = tableOfContentsLink(at: point) {
            if !revealAnchor(LinkTarget.fragment(link) ?? "") { NSSound.beep() }
            return
        }
        // ⌘-click follows a link, resolving `/…` against the OKF bundle root.
        if event.modifierFlags.contains(.command), let link = link(at: characterIndexForInsertion(at: point)) {
            // A link to a heading in this document moves there.
            if link.target.hasPrefix("#") {
                if !revealAnchor(LinkTarget.fragment(link.target) ?? "") { NSSound.beep() }
                return
            }
            return Knowledge.follow(link.target, title: link.text, from: documentURL, bundleRoot: bundleRoot, baseDirectory: baseDirectory)
        }
        for item in tasks() {
            guard let rect = checkboxRect(for: item), rect.contains(point), let box = item.checkbox else { continue }
            toggleTask(box: box, checked: item.checked)
            return
        }
        super.mouseDown(with: event)
    }

    /// Use the same CommonMark/GFM reading as styling, including reference links and autolinks.
    func link(at location: Int) -> (target: String, text: String)? {
        for span in model.spans where NSLocationInRange(location, span.range) {
            guard case .link(let target) = span.kind else { continue }
            return (target, (string as NSString).substring(with: span.content))
        }
        return nil
    }

    /// The link the selection starts in or touches, so the link popover can change or remove it.
    func linkSpan(touching selection: NSRange) -> (range: NSRange, content: NSRange, destination: String)? {
        for span in model.spans {
            guard case .link(let destination) = span.kind else { continue }
            let inside = selection.length == 0
                ? NSLocationInRange(selection.location, span.range) || selection.location == NSMaxRange(span.range)
                : NSIntersectionRange(selection, span.range).length > 0
            if inside { return (span.range, span.content, destination) }
        }
        return nil
    }

    /// A destination as it is written inside `(...)`: spaces cannot appear there, so they are percent-encoded.
    static func linkDestination(_ typed: String) -> String {
        typed.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .whitespacesAndNewlines).joined(separator: "%20")
    }

    /// Wraps the selection (or `text`, when nothing is selected) in a link, as one undoable edit.
    func addLink(destination: String, text: String, selection: NSRange) {
        let target = Self.linkDestination(destination)
        let selected = (string as NSString).substring(with: selection)
        // Selected text keeps whatever Markdown it holds; typed text is literal.
        let label = selected.isEmpty
            ? (text.isEmpty ? destination : text).replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            : selected
        window?.makeFirstResponder(self)
        insertText("[\(label)](\(target))", replacementRange: selection)
    }

    /// Replaces a whole link with its text, as one undoable edit.
    func removeLink(range: NSRange, content: NSRange) {
        let text = (string as NSString).substring(with: content)
        window?.makeFirstResponder(self)
        insertText(text, replacementRange: range)
    }

    /// Flips a task's `[ ]`/`[x]` as one undoable edit. The caret and the page stay put: `insertText` would move the
    /// caret to the box and scroll to wherever the caret was before the click (issue #8).
    private func toggleTask(box: NSRange, checked: Bool) {
        let range = NSRange(location: box.location + 1, length: 1)
        let mark = checked ? " " : "x"
        let selection = selectedRange()
        let clip = enclosingScrollView?.contentView
        let origin = clip?.bounds.origin
        guard shouldChangeText(in: range, replacementString: mark) else { return }
        textStorage?.replaceCharacters(in: range, with: mark)
        didChangeText()
        setSelectedRange(selection)
        if let clip, let origin {
            clip.scroll(to: origin)
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// The reference a footnote jump left from, so ⌘-clicking the definition returns to it.
    private var footnoteOrigin: (label: String, location: Int)?

    /// ⌘-click on a footnote reference selects its definition; on a definition's label, the reference it was reached from.
    /// Returns false when `index` is on neither.
    func followFootnote(at index: Int) -> Bool {
        if let parent = tableDocument, let cell = tableSourceRange,
           let reference = model.spans.first(where: { span in
               if case .footnoteReference = span.kind { return NSLocationInRange(index, span.range) }; return false
           }),
           let original = parent.model.spans.first(where: { $0.kind == reference.kind && NSLocationInRange($0.range.location, cell) }) {
            return parent.followFootnote(at: original.range.location)
        }
        let spans = model.spans
        func hit(_ range: NSRange) -> Bool { range.location <= index && index <= NSMaxRange(range) }
        func reveal(_ range: NSRange) {
            setSelectedRange(range)
            scrollRangeToVisible(range)
            showFindIndicator(for: range)
        }
        for span in spans {
            switch span.kind {
            case .footnoteReference(let label) where hit(span.range):
                let definition = spans.lazy.compactMap { span -> NSRange? in
                    if case .footnoteDefinition(label, let labelRange) = span.kind { labelRange } else { nil }
                }.first
                guard let definition else { NSSound.beep(); return true }
                footnoteOrigin = (label, span.range.location)
                reveal(definition)
                return true
            case .footnoteDefinition(let label, let labelRange) where hit(NSRange(location: span.range.location, length: NSMaxRange(labelRange) + 2 - span.range.location)):
                let references = spans.filter { $0.kind == .footnoteReference(label: label) }
                guard let first = references.first else { NSSound.beep(); return true }
                // Edits since the jump can move the reference; fall back to the first one.
                let origin = references.first { footnoteOrigin?.label == label && $0.range.location == footnoteOrigin?.location }
                reveal((origin ?? first).content)
                return true
            default:
                continue
            }
        }
        return false
    }

    /// The partial destination between `](` and the caret, when the caret is inside one.
    private var linkTargetRange: NSRange? {
        let selection = selectedRange()
        guard selection.length == 0 else { return nil }
        let source = string as NSString
        let line = source.lineRange(for: NSRange(location: selection.location, length: 0))
        let prefix = source.substring(with: NSRange(location: line.location, length: selection.location - line.location))
        guard let match = try? NSRegularExpression(pattern: #"\]\((/?[^)\s]*)$"#).firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) else { return nil }
        let partial = match.range(at: 1)
        let value = (prefix as NSString).substring(with: partial)
        guard value.isEmpty || value.hasPrefix("/") else { return nil }
        return NSRange(location: line.location + partial.location, length: partial.length)
    }

    override var rangeForUserCompletion: NSRange {
        (linkTargets.isEmpty ? nil : linkTargetRange) ?? super.rangeForUserCompletion
    }

    override func completions(forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>) -> [String]? {
        guard !linkTargets.isEmpty, let range = linkTargetRange, range == charRange else {
            return super.completions(forPartialWordRange: charRange, indexOfSelectedItem: index)
        }
        let partial = (string as NSString).substring(with: range)
        let matches = linkTargets.filter { partial.isEmpty || partial == "/" || $0.localizedCaseInsensitiveContains(partial) }
        return Array(matches.prefix(40)).map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0 }
    }

    override func insertCompletion(_ word: String, forPartialWordRange charRange: NSRange, movement: Int, isFinal flag: Bool) {
        isCompletingLink = true
        super.insertCompletion(word, forPartialWordRange: charRange, movement: movement, isFinal: flag)
        isCompletingLink = false
    }

    static let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "webp"]
    static let noteExtensions = ["md", "mdx", "markdown"]

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = NSURL(from: sender.draggingPasteboard) as URL?, url.isFileURL else { return super.performDragOperation(sender) }
        if Self.noteExtensions.contains(url.pathExtension.lowercased()) {
            // A note dropped from the sidebar or Finder becomes a link to it where it lands.
            let title = (try? String(contentsOf: url, encoding: .utf8)).map { Self.noteTitle($0, url: url) } ?? url.deletingPathExtension().lastPathComponent
            let location = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
            insertText(Self.noteLink(to: url, title: title, from: documentURL, bundleRoot: bundleRoot, baseDirectory: baseDirectory), replacementRange: NSRange(location: location, length: 0))
            return true
        }
        guard Self.imageExtensions.contains(url.pathExtension.lowercased()) else { return super.performDragOperation(sender) }
        return insertImage(url)
    }

    /// A note's title: its frontmatter `title`, else its first `# ` heading, else its file name.
    static func noteTitle(_ source: String, url: URL) -> String {
        let lines = FrontmatterBlock.body(of: source).split(separator: "\n", omittingEmptySubsequences: true)
        return Frontmatter.parse(source)?.title ?? lines.first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
            ?? url.deletingPathExtension().lastPathComponent
    }

    /// A portable Markdown link to another note: relative to this document, bundle-absolute when both sit in its OKF bundle,
    /// and absolute while the document is unsaved, as dropped images are.
    static func noteLink(to target: URL, title: String, from document: URL?, bundleRoot: URL?, baseDirectory: URL? = nil) -> String {
        let path: String
        if let document {
            if let bundleRoot, OKFLinks.bundlePath(of: document, root: bundleRoot) != nil, let inBundle = OKFLinks.bundlePath(of: target, root: bundleRoot) {
                path = inBundle
            } else {
                path = OKFLinks.relativePath(to: target, from: document.deletingLastPathComponent())
            }
        } else if let baseDirectory {
            path = OKFLinks.relativePath(to: target, from: baseDirectory)
        } else {
            path = target.path
        }
        let text = title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return "[\(text)](\(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path))"
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first,
           Self.imageExtensions.contains(url.pathExtension.lowercased()) {
            _ = insertImage(url)
        } else if documentURL != nil, pasteboard.string(forType: .string) == nil,
                  let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")
            _ = insertImage(data: png, name: "Pasted image \(stamp).png")
        } else {
            super.paste(sender)
            ensureParagraphAfterTable()
        }
    }

    /// Settings › Save pasted images to: a folder name beside the document, or "" for the document's own folder.
    private var imageFolder: String {
        (UserDefaults.standard.string(forKey: "imageFolder") ?? "./assets").replacingOccurrences(of: "./", with: "")
    }

    private func insertImage(_ imageURL: URL) -> Bool {
        guard documentURL != nil else {
            insertText("![\(imageURL.deletingPathExtension().lastPathComponent)](\(imageURL.path))", replacementRange: selectedRange())
            return true
        }
        return insertImage(data: nil, name: imageURL.lastPathComponent, copying: imageURL)
    }

    /// Copies an image beside the document (numbering name collisions) and links it with a relative path.
    private func insertImage(data: Data?, name: String, copying source: URL? = nil) -> Bool {
        guard let documentURL else { return false }
        do {
            var folder = documentURL.deletingLastPathComponent()
            if !imageFolder.isEmpty { folder.appendPathComponent(imageFolder, isDirectory: true) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var target = folder.appendingPathComponent(name)
            var number = 2
            while FileManager.default.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent("\(stem)-\(number).\(ext)")
                number += 1
            }
            if let source { try FileManager.default.copyItem(at: source, to: target) } else { try data?.write(to: target) }
            let path = (imageFolder.isEmpty ? "" : imageFolder + "/") + target.lastPathComponent
            let link = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            insertText("![\(stem)](\(link))", replacementRange: selectedRange())
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }
}

/// ImageIO decodes only a display-sized bitmap, on a worker, even for enormous source dimensions.
nonisolated enum ImagePreparation {
    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

/// Bounded remote images, shared by windows; subscribers are deduplicated by editor identity.
@MainActor final class RemoteImages {
    static let shared = RemoteImages()
    enum State { case loading, loaded(NSImage), failed }
    private var states: [URL: State] = [:]
    private var waiting: [URL: [ObjectIdentifier: () -> Void]] = [:]
    private var tasks: [URL: Task<Void, Never>] = [:]
    private var queue: [URL] = []
    private var dataURIs: [URL: String] = [:]
    private var costs: [URL: Int] = [:]
    private var encodings: [URL: Task<Void, Never>] = [:]
    private let session: URLSession
    private let budget = 64_000_000
    var pendingCount: Int { tasks.count + queue.count }
    var memoryCost: Int { costs.values.reduce(0, +) }

    init(session: URLSession = .shared) { self.session = session }

    func dataURI(of url: URL) -> String? {
        if let uri = dataURIs[url] { return uri }
        guard case .loaded(let image) = states[url], encodings[url] == nil,
              let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let work = Task.detached(priority: .utility) { ImagePreparation.png(bitmap).map { "data:image/png;base64," + $0.base64EncodedString() } }
        encodings[url] = Task { [weak self] in
            let prepared = await work.value
            guard let self, !Task.isCancelled, self.states[url] != nil else { return }
            self.encodings[url] = nil
            guard let uri = prepared else { return }
            if self.costs.values.reduce(0, +) + uri.utf8.count <= self.budget {
                self.dataURIs[url] = uri
                self.costs[url, default: 0] += uri.utf8.count
                self.waiting[url]?.values.forEach { $0() }
            }
        }
        return nil
    }

    func release(owner: MarkdownTextView, keeping urls: Set<URL> = []) {
        let id = ObjectIdentifier(owner)
        for url in Array(waiting.keys) where !urls.contains(url) {
            waiting[url]?.removeValue(forKey: id)
            if waiting[url]?.isEmpty == true {
                tasks.removeValue(forKey: url)?.cancel()
                encodings.removeValue(forKey: url)?.cancel()
                queue.removeAll { $0 == url }
                states[url] = nil
                waiting[url] = nil
                dataURIs[url] = nil
                costs[url] = nil
            }
        }
        start()
    }

    func state(of url: URL, owner: MarkdownTextView, onChange: @escaping () -> Void) -> State {
        guard url.absoluteString.utf8.count <= 8192 else { return .failed }
        if let state = states[url] {
            waiting[url, default: [:]][ObjectIdentifier(owner)] = onChange
            return state
        }
        guard states.count < 64 else { return .failed }
        states[url] = .loading
        waiting[url] = [ObjectIdentifier(owner): onChange]
        queue.append(url)
        start()
        return .loading
    }

    private func start() {
        while tasks.count < 4, !queue.isEmpty {
            let url = queue.removeFirst()
            let session = session
            let work = Task.detached(priority: .utility) { () -> CGImage? in
                var request = URLRequest(url: url)
                request.timeoutInterval = 20
                guard let (data, response) = try? await session.boundedData(for: request, maximumBytes: 10_000_000),
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      !Task.isCancelled, let image = ImagePreparation.decode(data) else { return nil }
                return image
            }
            tasks[url] = Task { [weak self] in
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.tasks[url] = nil
                if let image = result {
                    let cost = image.bytesPerRow * image.height
                    if self.costs.values.reduce(0, +) + cost <= self.budget {
                        self.states[url] = .loaded(NSImage(cgImage: image, size: .zero))
                        self.costs[url] = cost
                    } else { self.states[url] = .failed }
                } else { self.states[url] = .failed }
                self.waiting[url]?.values.forEach { $0() }
                self.start()
            }
        }
    }
}

/// A cell reads through the same TextKit renderer as the document, and edits through its source field.
final class TableCellPresentation: NSView {
    override var isFlipped: Bool { true }
    let reading = TableCellReading(usingTextLayoutManager: true)
    let summary = NSTextField(labelWithString: "")
    let thumbnail = NSImageView()
    weak var field: TableCellField?
    private weak var owner: MarkdownTextView?
    private var source = ""
    private var theme: EditorTheme?
    private var width: CGFloat = 0
    private var expanded = false
    private var mediaSummary: String?
    private var header = false
    private var alignment: NSTextAlignment = .left
    private var contextDefinitions: [String] = []
    private var footnoteContext: [String] = []
    private(set) var fullHeight: CGFloat = 21

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        reading.drawsBackground = false
        reading.isEditable = false
        reading.isSelectable = true
        reading.textContainerInset = .zero
        reading.textContainer?.lineFragmentPadding = 0
        reading.textContainer?.widthTracksTextView = true
        reading.presentation = self
        summary.font = .systemFont(ofSize: 14)
        summary.lineBreakMode = .byTruncatingTail
        summary.postsFrameChangedNotifications = false
        thumbnail.postsFrameChangedNotifications = false
        addSubview(reading)
        addSubview(summary)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 4
        thumbnail.layer?.masksToBounds = true
        addSubview(thumbnail)
    }
    required init?(coder: NSCoder) { fatalError("Table presentations are created in code") }

    override func prepareForReuse() {
        super.prepareForReuse()
        reading.stopObserving()
        reading.restyle = nil
        reading.tableDocument = nil
        reading.tableSourceRange = nil
        owner = nil
        field = nil
        theme = nil
    }

    /// The cell's text as the reading shows it. A cell's HTML list becomes Markdown bullets: a cell has no
    /// document to render an HTML block into, so its raw tags would otherwise show as text.
    static func documentSource(_ source: String) -> String {
        source.replacingOccurrences(of: "<li>", with: "\n- ", options: .caseInsensitive)
            .replacingOccurrences(of: "</?(ul|ol)>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</li>", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\\|", with: "|")
            .trimmingCharacters(in: .newlines)
    }

    func update(source: String, width: CGFloat, owner: MarkdownTextView, header: Bool, alignment: NSTextAlignment) {
        self.owner = owner
        reading.observeEdits()
        reading.tableDocument = owner
        let definitions = reading.referenceDefinitions()
        let footnotes = reading.footnoteDefinitions()
        let changed = contextDefinitions != definitions || self.header != header || self.alignment != alignment || self.source != source || self.width != width || theme != owner.theme
            || footnoteContext != footnotes || reading.bundleRoot != owner.bundleRoot
            || reading.documentURL != owner.documentURL || reading.baseDirectory != owner.baseDirectory
            || reading.loadRemoteImages != owner.loadRemoteImages || reading.effectiveAppearance.name != owner.effectiveAppearance.name
        guard changed else { return }
        contextDefinitions = definitions
        footnoteContext = footnotes
        self.header = header
        self.alignment = alignment
        summary.alignment = alignment
        self.source = source
        self.width = max(1, width)
        theme = owner.theme
        reading.appearance = owner.effectiveAppearance
        reading.tableDocument = owner
        reading.documentURL = owner.documentURL
        reading.baseDirectory = owner.baseDirectory
        reading.bundleRoot = owner.bundleRoot
        reading.loadRemoteImages = owner.loadRemoteImages
        let decoded = Self.documentSource(source)
        if reading.string != decoded { reading.string = decoded }
        reading.setSelectedRange(NSRange(location: (reading.string as NSString).length, length: 0))
        // A read-only cell never exposes a formula as source at its selection.
        reading.tableReadingOnly = true
        reading.frame = NSRect(x: 0, y: 0, width: self.width, height: 1000)
        reading.columnWidth = self.width
        reading.restyle = { [weak self] in self?.render() }
        render()
    }

    private func render() {
        guard let owner, let theme else { return }
        var cellTheme = theme
        cellTheme.proseFont = "SF Pro"
        cellTheme.proseSize = header ? 12.5 : 14
        reading.theme = cellTheme
        reading.textContainer?.maximumNumberOfLines = 0
        reading.textContainer?.lineBreakMode = .byWordWrapping
        NativeEditor(text: .constant(reading.string), fileURL: owner.documentURL, columnWidth: width,
                     markdownLens: false, findQuery: "", matchCase: false,
                     selectedRange: .constant(NSRange(location: 0, length: 0)), textView: .constant(nil),
                     onType: {}, onSlash: { _ in }, onSlashKey: { _, _ in false }, onSelectionRect: { _ in },
                     theme: cellTheme, bundleRoot: owner.bundleRoot, baseDirectory: owner.baseDirectory).style(reading)
        if let storage = reading.textStorage {
            if header {
                var fonts: [(NSRange, NSFont)] = []
                storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    guard let font = value as? NSFont, font.pointSize > 1,
                          !font.fontDescriptor.symbolicTraits.contains(.bold),
                          !font.fontDescriptor.symbolicTraits.contains(.monoSpace) else { return }
                    let semibold = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
                    fonts.append((range, NSFont(descriptor: semibold.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits), size: font.pointSize) ?? semibold))
                }
                for (range, font) in fonts { storage.addAttribute(.font, value: font, range: range) }
            }
            var changes: [(NSRange, NSParagraphStyle)] = []
            storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let paragraph = value as? NSParagraphStyle,
                      let copy = paragraph.mutableCopy() as? NSMutableParagraphStyle else { return }
                copy.alignment = alignment
                if paragraph.maximumLineHeight == 0 {
                    copy.lineSpacing = 0
                    copy.minimumLineHeight = 21
                }
                changes.append((range, copy))
            }
            for (range, paragraph) in changes { storage.addAttribute(.paragraphStyle, value: paragraph, range: range) }
        }
        if let manager = reading.textLayoutManager {
            manager.ensureLayout(for: manager.documentRange)
            var height: CGFloat = 21
            manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
                height = max(height, fragment.layoutFragmentFrame.maxY)
                return true
            }
            let old = fullHeight
            fullHeight = ceil(height) + 2
            if old != fullHeight, let range = reading.tableSourceRange,
               owner.model.tables.contains(where: { table in table.rows.contains { $0.cells.contains(range) && owner.tableRowExpanded($0) } }) {
                owner.scheduleTableHeightRefresh()
            }
        }
        let spans = reading.model.spans
        mediaSummary = nil
        thumbnail.image = nil
        if let image = spans.first(where: { if case .image = $0.kind { return true }; return false }),
           case .image(let path, _) = image.kind {
            if case .image(let content) = reading.image(for: path) { thumbnail.image = content }
            mediaSummary = (thumbnail.image == nil ? "▧ " : "") + ((path.removingPercentEncoding ?? path).components(separatedBy: "/").last ?? path)
        } else if let diagram = spans.first(where: { if case .codeBlock(let language?, _) = $0.kind { return language.lowercased() == "mermaid" }; return false }) {
            let content = (reading.string as NSString).substring(with: diagram.content)
            mediaSummary = "◇ Mermaid · " + content.replacingOccurrences(of: "\n", with: " → ")
        }
        summary.stringValue = mediaSummary ?? ""
        show(expanded: expanded)
    }

    func show(expanded: Bool) {
        self.expanded = expanded
        let useSummary = !expanded && mediaSummary != nil
        summary.isHidden = !useSummary
        reading.isHidden = useSummary
        thumbnail.isHidden = !useSummary || thumbnail.image == nil
        let thumbnailFrame = NSRect(x: 0, y: 0, width: 34, height: 21)
        if thumbnail.frame != thumbnailFrame { thumbnail.frame = thumbnailFrame }
        let inset: CGFloat = thumbnail.isHidden ? 0 : 42
        let summaryFrame = NSRect(x: inset, y: 0, width: max(1, width - inset), height: 21)
        if summary.frame != summaryFrame { summary.frame = summaryFrame }
        reading.textContainer?.maximumNumberOfLines = expanded ? 0 : 1
        reading.textContainer?.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
        let readingFrame = NSRect(x: 0, y: 0, width: width, height: max(21, fullHeight))
        if reading.frame != readingFrame { reading.frame = readingFrame }
        needsDisplay = true
    }

    func beginEditing() {
        guard let field else { return }
        isHidden = true
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    override func mouseDown(with event: NSEvent) { beginEditing() }
    override func menu(for event: NSEvent) -> NSMenu? { field?.menu(for: event) }


}

final class TableCellReading: MarkdownTextView {
    weak var presentation: TableCellPresentation?
    private var contextModel: (source: String, model: MarkdownModel)?
    private static let reference = try! NSRegularExpression(pattern: #"^!?\[([^\]]+)\](?:\[([^\]]*)\])?$"#)

    func footnoteDefinitions() -> [String] {
        guard let owner = tableDocument else { return [] }
        let labels = Set(contextSpans().compactMap { span -> String? in
            guard case .footnoteReference(let label) = span.kind else { return nil }
            return label
        })
        guard !labels.isEmpty else { return [] }
        let original = owner.string as NSString
        return owner.model.spans.compactMap { span in
            guard case .footnoteDefinition(let label, _) = span.kind, labels.contains(label) else { return nil }
            return original.substring(with: span.range)
        }
    }

    private func contextSpans() -> ArraySlice<MarkdownModel.Span> {
        guard let owner = tableDocument, let range = tableSourceRange else { return [] }
        let spans = owner.model.spans
        var low = 0, high = spans.count
        while low < high {
            let middle = (low + high) / 2
            if spans[middle].range.location < range.location { low = middle + 1 } else { high = middle }
        }
        return spans[low...].prefix { $0.range.location < NSMaxRange(range) }
    }

    func referenceDefinitions() -> [String] {
        guard let owner = tableDocument else { return [] }
        let original = owner.string as NSString
        return contextSpans().compactMap { span -> String? in
            let destination: String
            switch span.kind {
            case .link(let target): destination = target
            case .image(let target, _): destination = target
            default: return nil
            }
            let raw = original.substring(with: span.range) as NSString
            guard let match = Self.reference.firstMatch(in: raw as String, range: NSRange(location: 0, length: raw.length)) else { return nil }
            let explicit = match.range(at: 2)
            let label = explicit.location != NSNotFound && explicit.length > 0 ? raw.substring(with: explicit) : raw.substring(with: match.range(at: 1))
            return "[" + label + "]: <" + destination.replacingOccurrences(of: ">", with: "%3E") + ">"
        }
    }

    override var model: MarkdownModel {
        let definitions = referenceDefinitions()
        guard !definitions.isEmpty else { return super.model }
        let contextual = string + "\n\n" + definitions.joined(separator: "\n")
        if let contextModel, contextModel.source == contextual { return contextModel.model }
        let parsed = MarkdownModel(contextual, mdx: Self.isMDX(documentURL))
        contextModel = (contextual, parsed)
        return parsed
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { super.mouseDown(with: event) }
        else { presentation?.beginEditing() }
    }
    override func menu(for event: NSEvent) -> NSMenu? { presentation?.menu(for: event) }
}

final class TableRowView: NSView {
    override var isFlipped: Bool { true }
    var fields: [TableCellField] = []
    static var textParagraph: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 21
        paragraph.maximumLineHeight = 21
        return paragraph
    }
    static func badgeWidth(_ value: String, available: CGFloat) -> CGFloat {
        let width = value.count == 1 ? 21 : ceil((value as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)]).width) + 14
        return min(max(21, width), max(21, available))
    }
    static func cellHeight(_ text: String, width: CGFloat, id: Bool) -> CGFloat {
        let font = id ? NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold) : NSFont.systemFont(ofSize: 14)
        if (text as NSString).size(withAttributes: [.font: font]).width <= max(1, width - 4) { return 21 }
        let height = (text as NSString).boundingRect(with: NSSize(width: max(1, width - 4), height: .greatestFiniteMagnitude),
                                                   options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                   attributes: [.font: font, .paragraphStyle: textParagraph]).height
        return max(21, ceil(height) + 2)
    }
    private var header = false
    weak var owner: MarkdownTextView?
    var rowStart = 0
    var hoveredColumn: Int? { didSet { window?.invalidateCursorRects(for: self) } }
    var widths: [CGFloat] = []
    var alignments: [NSTextAlignment] = []
    var idColumn: Int?
    var expanded = false { didSet { window?.invalidateCursorRects(for: self) } }
    var striped = false
    var first = false
    var last = false
    var onHover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?
    /// A body row's grip sits in the left margin; it is shown while the row is hovered.
    private var canDragRow: Bool { expanded && !header }
    private var dragging = false
    private var drop: (slot: Int, rule: CGFloat)?
    /// The header's grip sits along its top edge above the hovered column and drags that column.
    private var dragColumn: Int?
    private var columnDrop: (slot: Int, rule: NSRect)?
    /// The header's grip in its left margin drags the whole table.
    private var dragTable = false
    private var tableDrop: (location: Int, rule: NSRect)?
    private var pointerInside = false { didSet { window?.invalidateCursorRects(for: self) } }

    private func column(atX x: CGFloat) -> Int? {
        var end: CGFloat = 0
        return widths.firstIndex { width in end += width; return x < end }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect follows resizing; replacing the area during expansion sends spurious exits.
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    /// An open hand over the grips, so they read as something to drag.
    override func resetCursorRects() {
        if canDragRow { addCursorRect(NSRect(x: 0, y: 0, width: 12, height: bounds.height), cursor: .openHand) }
        if header {
            addCursorRect(NSRect(x: 0, y: 10, width: 12, height: bounds.height - 10), cursor: .openHand)
            addCursorRect(NSRect(x: 12, y: 0, width: max(0, bounds.width - 12), height: 10), cursor: .openHand)
        }
    }

    /// Holds a closed hand for the whole drag, however far the pointer travels.
    private func beginGripDrag() {
        NSCursor.closedHand.push()
    }

    private func endGripDrag() {
        NSCursor.pop()
    }

    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        onHover?(true)
    }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        hoveredColumn = nil
        for case let presentation as TableCellPresentation in subviews { presentation.reading.closeImagePreview() }
        needsDisplay = true
        onHover?(false)
    }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if header, point.x < 12, point.y >= 10, let owner {
            dragTable = true
            beginGripDrag()
            owner.tableDragging = true
            return
        }
        if header, point.y < 10, let owner, let column = column(atX: point.x) {
            dragColumn = column
            beginGripDrag()
            owner.tableDragging = true
            return
        }
        guard canDragRow, point.x < 12, let owner else { return super.mouseDown(with: event) }
        dragging = true
        beginGripDrag()
        owner.tableDragging = true
    }
    override func mouseDragged(with event: NSEvent) {
        if dragTable, let owner {
            tableDrop = owner.tableBlockGap(tableStart: rowStart, point: owner.convert(event.locationInWindow, from: nil))
            owner.showTableDropRule(tableDrop?.rule)
            return
        }
        if dragColumn != nil, let owner {
            columnDrop = owner.tableColumnGap(tableStart: rowStart, x: owner.convert(event.locationInWindow, from: nil).x)
            owner.showTableDropRule(columnDrop?.rule)
            return
        }
        guard dragging, let owner else { return super.mouseDragged(with: event) }
        drop = owner.tableRowGap(rowStart: rowStart, y: owner.convert(event.locationInWindow, from: nil).y)
        owner.showTableDropRule(drop.map { NSRect(x: frame.minX, y: $0.rule - 1, width: frame.width, height: 2) })
    }
    override func mouseUp(with event: NSEvent) {
        if dragTable, let owner {
            dragTable = false
            endGripDrag()
            owner.tableDragging = false
            owner.showTableDropRule(nil)
            if let tableDrop { owner.moveTable(tableStart: rowStart, to: tableDrop.location) }
            tableDrop = nil
            return
        }
        if let column = dragColumn, let owner {
            dragColumn = nil
            endGripDrag()
            owner.tableDragging = false
            owner.showTableDropRule(nil)
            if let columnDrop { owner.moveTableColumn(tableStart: rowStart, from: column, to: columnDrop.slot) }
            columnDrop = nil
            return
        }
        guard dragging, let owner else { return super.mouseUp(with: event) }
        dragging = false
        endGripDrag()
        owner.tableDragging = false
        owner.showTableDropRule(nil)
        if let drop { owner.moveTableRow(rowStart: rowStart, to: drop.slot) }
        drop = nil
    }
    override func mouseMoved(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        var end: CGFloat = 0
        hoveredColumn = widths.firstIndex { width in end += width; return x < end }
        // The row owns an overlapping tracking area. Keep cell previews working when AppKit
        // delivers the movement here rather than to the nested text view.
        for case let presentation as TableCellPresentation in subviews {
            let reading = presentation.reading
            if !presentation.isHidden, !reading.isHidden {
                reading.updateImagePreview(at: reading.convert(event.locationInWindow, from: nil))
            }
        }
        needsDisplay = true
    }

    func update(cells: [NSRange], source: String, header: Bool,
                onEdit: @escaping (NSRange, String) -> NSRange,
                onFocus: @escaping (NSRange) -> Void,
                onTab: @escaping (NSRange, Bool) -> Void) {
        self.header = header
        while fields.count < cells.count {
            let field = TableCellField(frame: .zero)
            addSubview(field)
            fields.append(field)
        }
        while fields.count > cells.count { fields.removeLast().removeFromSuperview() }
        var x: CGFloat = 0
        for (index, range) in cells.enumerated() {
            let field = fields[index]
            let width = widths.indices.contains(index) ? widths[index] : bounds.width / CGFloat(max(cells.count, 1))
            let cellX = x
            let value = (source as NSString).substring(with: range)
            let badgeWidth = Self.badgeWidth(value, available: width - 28)
            let alignment = alignments.indices.contains(index) ? alignments[index] : .left
            let badgeInset = alignment == .right ? width - 14 - badgeWidth : alignment == .center ? (width - badgeWidth) / 2 : 14
            field.frame = NSRect(x: index == idColumn ? cellX + badgeInset : x + 14, y: 11, width: index == idColumn ? badgeWidth : max(1, width - 28), height: index == idColumn ? min(bounds.height - 22, expanded ? Self.cellHeight((source as NSString).substring(with: range), width: badgeWidth, id: true) : 21) : bounds.height - 22)
            x += width
            field.maximumNumberOfLines = expanded ? 0 : 1
            field.cell?.wraps = expanded
            field.cell?.isScrollable = !expanded
            field.cell?.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
            field.alignment = alignment
            field.drawsBackground = expanded && index == idColumn
            field.backgroundColor = .controlAccentColor
            field.wantsLayer = true
            field.layer?.cornerRadius = 6
            field.layer?.masksToBounds = true
            field.sourceRange = range
            if field.currentEditor() == nil {
                let paragraph = Self.textParagraph.mutableCopy() as! NSMutableParagraphStyle
                paragraph.alignment = field.alignment
                paragraph.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
                field.attributedStringValue = NSAttributedString(string: (source as NSString).substring(with: range), attributes: [.paragraphStyle: paragraph])
            }
            field.font = index == idColumn ? .monospacedDigitSystemFont(ofSize: header ? 12.5 : 14, weight: header || expanded ? .semibold : .regular) : .systemFont(ofSize: header ? 12.5 : 14, weight: header ? .semibold : .regular)
            field.textColor = expanded && index == idColumn ? .white : header || index == idColumn ? .secondaryLabelColor : .labelColor
            field.onEdit = onEdit
            field.onFocus = onFocus
            field.onTab = onTab
            if index != idColumn, let owner {
                let presentation = owner.tablePresentation(range, width: width - 28, column: index, header: header, alignment: alignment)
                if presentation.superview !== self { presentation.removeFromSuperview(); addSubview(presentation) }
                presentation.field = field
                presentation.frame = NSRect(x: cellX + 14, y: 11, width: max(1, width - 28), height: bounds.height - 22)
                presentation.show(expanded: expanded)
                presentation.isHidden = field.currentEditor() != nil
                field.isHidden = false
            } else { field.isHidden = false }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill = expanded ? NSColor.controlAccentColor.withAlphaComponent(0.1) : NSColor.labelColor.withAlphaComponent(header ? 0.045 : striped ? 0.02 : 0)
        fill.setFill()
        let rect = bounds.insetBy(dx: 0.25, dy: 0.25)
        let top: CGFloat = first ? 12 : 0
        let bottom: CGFloat = last ? 12 : 0
        let outline = NSBezierPath()
        outline.move(to: NSPoint(x: rect.minX + top, y: rect.minY))
        outline.line(to: NSPoint(x: rect.maxX - top, y: rect.minY))
        outline.curve(to: NSPoint(x: rect.maxX, y: rect.minY + top), controlPoint1: NSPoint(x: rect.maxX, y: rect.minY), controlPoint2: NSPoint(x: rect.maxX, y: rect.minY))
        outline.line(to: NSPoint(x: rect.maxX, y: rect.maxY - bottom))
        outline.curve(to: NSPoint(x: rect.maxX - bottom, y: rect.maxY), controlPoint1: NSPoint(x: rect.maxX, y: rect.maxY), controlPoint2: NSPoint(x: rect.maxX, y: rect.maxY))
        outline.line(to: NSPoint(x: rect.minX + bottom, y: rect.maxY))
        outline.curve(to: NSPoint(x: rect.minX, y: rect.maxY - bottom), controlPoint1: NSPoint(x: rect.minX, y: rect.maxY), controlPoint2: NSPoint(x: rect.minX, y: rect.maxY))
        outline.line(to: NSPoint(x: rect.minX, y: rect.minY + top))
        outline.curve(to: NSPoint(x: rect.minX + top, y: rect.minY), controlPoint1: NSPoint(x: rect.minX, y: rect.minY), controlPoint2: NSPoint(x: rect.minX, y: rect.minY))
        outline.close()
        outline.fill()
        if expanded, let col = hoveredColumn, col != idColumn, widths.indices.contains(col) {
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            NSRect(x: widths.prefix(col).reduce(0, +), y: 0, width: widths[col], height: bounds.height).fill()
        }
        NSColor.separatorColor.setStroke()
        outline.lineWidth = 0.5
        outline.stroke()
        if expanded {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 6, width: 3, height: bounds.height - 12), xRadius: 1.5, yRadius: 1.5).fill()
        }
        if header, let col = hoveredColumn, widths.indices.contains(col) {
            // Three dots along the top edge of the hovered column: the grip that drags the column.
            NSColor.secondaryLabelColor.setFill()
            let center = widths.prefix(col).reduce(0, +) + widths[col] / 2
            for offset in [-4.0, 0, 4.0] {
                NSBezierPath(ovalIn: NSRect(x: center + offset - 0.75, y: 3.5, width: 1.5, height: 1.5)).fill()
            }
        }
        // Six dots in the left margin: the grip that drags a body row, or the whole table from its header.
        if canDragRow || (header && pointerInside) {
            NSColor.secondaryLabelColor.setFill()
            for column in [4.0, 7.5] {
                for row in [-4.0, 0, 4.0] {
                    NSBezierPath(ovalIn: NSRect(x: column, y: bounds.midY + row - 0.75, width: 1.5, height: 1.5)).fill()
                }
            }
        }
    }
}

final class TableCellField: NSTextField, NSTextFieldDelegate {
    var sourceRange = NSRange(location: 0, length: 0)
    var onEdit: ((NSRange, String) -> NSRange)?
    var onFocus: ((NSRange) -> Void)?
    var onTab: ((NSRange, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Table cells are created in code") }

    override func draw(_ dirtyRect: NSRect) {
        if let row = superview as? TableRowView,
           let presentation = row.owner?.tablePresentations[sourceRange.location], !presentation.isHidden { return }
        super.draw(dirtyRect)
    }

    override func becomeFirstResponder() -> Bool {
        let focused = super.becomeFirstResponder()
        if focused {
            if let row = superview as? TableRowView, let owner = row.owner {
                owner.tablePresentations[sourceRange.location]?.isHidden = true
                isHidden = false
                stringValue = (owner.string as NSString).substring(with: sourceRange)
            }
            onFocus?(sourceRange)
        }
        return focused
    }


    func controlTextDidChange(_ obj: Notification) {
        if let range = onEdit?(sourceRange, stringValue) { sourceRange = range }
    }
    func controlTextDidBeginEditing(_ obj: Notification) {
        onFocus?(sourceRange)
        if let editor = currentEditor() as? NSTextView {
            editor.isHorizontallyResizable = false
            editor.textContainer?.widthTracksTextView = true
            editor.textContainer?.lineBreakMode = .byWordWrapping
            let paragraph = TableRowView.textParagraph.mutableCopy() as! NSMutableParagraphStyle
            paragraph.alignment = alignment
            editor.defaultParagraphStyle = paragraph
        }
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        DispatchQueue.main.async { [weak self] in
            (self?.superview?.superview as? MarkdownTextView)?.refreshTableHeights()
        }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertTab(_:)) { onTab?(sourceRange, false); return true }
        if selector == #selector(NSResponder.insertBacktab(_:)) { onTab?(sourceRange, true); return true }
        if selector == #selector(NSResponder.moveDown(_:)), let owner = (superview as? TableRowView)?.owner,
           owner.exitTableBelow(from: sourceRange.location) { return true }
        return false
    }

    /// The editor's row and column commands for this cell.
    private var tableItems: [NSMenuItem] {
        var view = superview
        while let current = view, !(current is MarkdownTextView) { view = current.superview }
        return (view as? MarkdownTextView)?.tableMenuItems(at: sourceRange.location) ?? []
    }

    // Right-click on a cell that isn't being edited.
    override func menu(for event: NSEvent) -> NSMenu? {
        let items = tableItems
        guard !items.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        items.forEach(menu.addItem)
        return menu
    }

    // Right-click in the cell being edited: the field editor asks its delegate, this field.
    @objc(textView:menu:forEvent:atIndex:) func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        let items = tableItems
        guard !items.isEmpty else { return menu }
        for (index, item) in (items + [.separator()]).enumerated() { menu.insertItem(item, at: index) }
        return menu
    }
}

enum MarkdownList {
    struct Scan {
        /// Number replacements that make each ordered list count up from its start, tagged with their list.
        var fixes: [(range: NSRange, value: String, list: Int)] = []
        /// Digits of every ordered item with the number it displays, tagged with its list.
        var numbers: [(range: NSRange, value: String, list: Int)] = []
        /// Source span of each ordered list, from its first item to its last line.
        var spans: [NSRange] = []
        /// Unindented lines that continue the item above them (CommonMark lazy continuation).
        var lazyLines: [(line: NSRange, item: Int)] = []
        /// Line start of every ordered item, mapped to whether it heads its list and that list's start.
        var ordered: [Int: (head: Bool, start: Int)] = [:]
    }

    /// Reads the list structure from the parsed model. `start` picks a list's start number from its head's line location and written number.
    static func scan(_ text: String, start: @escaping (Int, Int) -> Int = { $1 }) -> Scan {
        scan(MarkdownModel(text), start: start)
    }

    static func scan(_ model: MarkdownModel, start: @escaping (Int, Int) -> Int = { $1 }) -> Scan {
        let source = model.source as NSString
        func lineStart(_ location: Int) -> Int { source.lineRange(for: NSRange(location: location, length: 0)).location }
        var result = Scan()
        for list in model.lists where list.ordered {
            guard let head = list.items.first else { continue }
            let id = result.spans.count
            let headLine = lineStart(head.marker.location)
            let first = start(headLine, list.start)
            result.spans.append(NSRange(location: headLine, length: NSMaxRange(list.range) - headLine))
            for (index, item) in list.items.enumerated() {
                guard let digits = item.digits else { continue }
                let expected = first + index
                result.ordered[lineStart(item.marker.location)] = (index == 0, first)
                result.numbers.append((digits, "\(expected)", id))
                if Int(source.substring(with: digits)) != expected { result.fixes.append((digits, "\(expected)", id)) }
            }
        }
        result.numbers.sort { $0.range.location < $1.range.location }
        result.fixes.sort { $0.range.location < $1.range.location }
        // An unindented line inside an item's range continues it lazily; nested items come later and claim their own lines.
        var lazy: [Int: (line: NSRange, item: Int)] = [:]
        for span in model.spans {
            guard case .listItem(let item) = span.kind else { continue }
            let owner = lineStart(item.marker.location)
            var line = source.lineRange(for: NSRange(location: owner, length: 0))
            while NSMaxRange(line) < NSMaxRange(span.range) {
                line = source.lineRange(for: NSRange(location: NSMaxRange(line), length: 0))
                guard line.length > 0 else { break }
                let first = source.character(at: line.location)
                if ![32, 9, 10, 13].contains(first) { lazy[line.location] = (line, owner) }
            }
        }
        result.lazyLines = lazy.values.sorted { $0.line.location < $1.line.location }
        return result
    }

    /// Fixes for the lists an edit touched, after replacing `edit` in `previous` with `length` characters.
    /// Lists elsewhere keep their written numbers; the rendered lens shows them counted instead.
    /// A list whose head was removed keeps the start it had; a head that already led its list keeps its own number.
    static func renumbering(_ text: String, previous: Scan?, edit: NSRange, length: Int) -> [(range: NSRange, value: String)] {
        renumbering(MarkdownModel(text), previous: previous, edit: edit, length: length)
    }

    static func renumbering(_ model: MarkdownModel, previous: Scan?, edit: NSRange, length: Int) -> [(range: NSRange, value: String)] {
        let result = scan(model) { location, written in
            guard let previous else { return written }
            let old: Int
            if location < edit.location { old = location }
            else if location >= edit.location + length { old = location - length + edit.length }
            else { return written }
            guard let before = previous.ordered[old], !before.head else { return written }
            return before.start
        }
        let end = edit.location + length
        return result.fixes.filter { fix in
            let span = result.spans[fix.list]
            return span.location <= end && edit.location <= NSMaxRange(span)
        }.map { ($0.range, $0.value) }
    }
}

struct MarkdownTable {
    typealias Row = MarkdownModel.Table.Row

    enum Move {
        case select(NSRange)
        case addRow(String, at: Int, caret: Int)
    }

    let rows: [Row]
    let current: Int

    static func containing(_ text: String, location: Int) -> Self? {
        containing(MarkdownModel(text), location: location)
    }

    /// The GFM table whose rows cover `location`, with the row it is on.
    static func containing(_ model: MarkdownModel, location: Int) -> Self? {
        for table in model.tables {
            if let index = table.rows.firstIndex(where: { $0.start <= location && location <= $0.end }) { return Self(rows: table.rows, current: index) }
        }
        return nil
    }

    static func blocks(in text: String) -> [Self] { blocks(in: MarkdownModel(text)) }

    /// The text that gives the document's last table an empty paragraph under it, as Word keeps one after a table. Nil
    /// when text follows the table or the blank line is already there.
    static func trailingParagraph(in text: String) -> (location: Int, text: String)? {
        guard let table = MarkdownModel(text).tables.last else { return nil }
        let source = text as NSString
        let end = table.rows[table.rows.count - 1].end
        let tail = source.substring(from: end)
        guard tail.allSatisfy({ $0 == "\n" }), tail.count < 2 else { return nil }
        return (end, String(repeating: "\n", count: 2 - tail.count))
    }

    static func blocks(in model: MarkdownModel) -> [Self] {
        model.tables.map { Self(rows: $0.rows, current: 0) }
    }

    func move(from location: Int, backward: Bool) -> Move? {
        let row = rows[current]
        let cell = row.cells.firstIndex(where: { location <= NSMaxRange($0) }) ?? row.cells.count - 1
        if backward {
            if !row.separator, cell > 0 { return .select(row.cells[cell - 1]) }
            guard let previous = rows[..<current].last(where: { !$0.separator }) else { return .select(row.cells[0]) }
            return .select(previous.cells.last!)
        }
        if !row.separator, cell + 1 < row.cells.count { return .select(row.cells[cell + 1]) }
        if current + 1 < rows.count, let next = rows[(current + 1)...].first(where: { !$0.separator }) {
            return .select(next.cells[0])
        }
        return .addRow("\n|" + String(repeating: "  |", count: row.cells.count), at: row.end, caret: 3)
    }

    enum Edit: String, CaseIterable {
        case insertRowAbove, insertRowBelow, insertColumnLeft, insertColumnRight, deleteRow, deleteColumn

        var title: String {
            switch self {
            case .insertRowAbove: String(localized: "Insert Row Above")
            case .insertRowBelow: String(localized: "Insert Row Below")
            case .insertColumnLeft: String(localized: "Insert Column Left")
            case .insertColumnRight: String(localized: "Insert Column Right")
            case .deleteRow: String(localized: "Delete Row")
            case .deleteColumn: String(localized: "Delete Column")
            }
        }
    }

    /// A table edit as the smallest source replacement, and the cell (row index counting the delimiter row, column) the caret moves to.
    struct Change: Equatable {
        let range: NSRange
        let replacement: String
        let row: Int
        let column: Int
    }

    /// One row's line split at its unescaped pipes, keeping every character so an untouched row rebuilds exactly.
    private struct Line {
        /// Up to and including the leading pipe; empty when the row has none.
        var lead: String
        /// The text between pipes, padding included.
        var cells: [String]
        /// From the closing pipe on; empty when the row has none.
        var trail: String

        init(_ text: NSString) {
            // The same bounds as `MarkdownModel.cells(in:)`.
            var bounds: [Int] = []
            for index in 0..<text.length where text.character(at: index) == 124 {
                if index == 0 || text.character(at: index - 1) != 92 { bounds.append(index) }
            }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if !trimmed.hasPrefix("|") { bounds.insert(-1, at: 0) }
            if !trimmed.hasSuffix("|") || bounds.count < 2 { bounds.append(text.length) }
            lead = text.substring(to: bounds[0] + 1)
            cells = zip(bounds, bounds.dropFirst()).map { text.substring(with: NSRange(location: $0 + 1, length: $1 - $0 - 1)) }
            trail = text.substring(from: bounds[bounds.count - 1])
        }

        init(indent: String, cells: [String]) {
            lead = indent + "|"
            self.cells = cells
            trail = "|"
        }

        var text: String {
            // A row of one cell needs a pipe to stay a table row.
            if cells.count == 1, !lead.hasSuffix("|"), !trail.hasPrefix("|") { return lead + "|" + cells[0] + "|" + trail }
            return lead + cells.joined(separator: "|") + trail
        }

        var indent: String { String(lead.prefix { $0 == " " || $0 == "\t" }) }
    }

    /// The source change for `edit` with the caret at `location`. Nil when the edit would leave no table:
    /// deleting the header of a table without body rows, or its only column.
    ///
    /// GFM tables start with a header row and a delimiter row, and have no footer. A new row above the header becomes
    /// the header and the old header the first body row; a new row below the header goes under the delimiter; deleting
    /// the header promotes the first body row. The delimiter row acts as the header.
    func change(_ edit: Edit, in source: String, at location: Int) -> Change? {
        var lines = allLines(in: source)
        let columns = rows[0].cells.count
        let at = current == 1 ? 0 : current
        let column = rows[current].cells.firstIndex { location <= NSMaxRange($0) } ?? max(rows[current].cells.count - 1, 0)
        let empty = "  "
        let blank = Line(indent: lines[at].indent, cells: Array(repeating: empty, count: columns))
        func padded(_ line: Line, to count: Int) -> Line {
            var line = line
            while line.cells.count < count { line.cells.append(empty) }
            return line
        }
        var target = (row: at, column: column)
        switch edit {
        case .insertRowAbove where at == 0:
            lines[0] = padded(lines[0], to: columns)
            lines.insert(blank, at: 0)
            lines.swapAt(1, 2)
        case .insertRowAbove:
            lines.insert(blank, at: at)
        case .insertRowBelow:
            target.row = max(at + 1, 2)
            lines.insert(blank, at: target.row)
        case .deleteRow where at == 0:
            guard lines.count > 2 else { return nil }
            lines[0] = padded(lines.remove(at: 2), to: columns)
        case .deleteRow:
            lines.remove(at: at)
            target.row = at < lines.count ? at : at - 1
            if target.row == 1 { target.row = 0 }
        case .insertColumnLeft, .insertColumnRight:
            let index = edit == .insertColumnLeft ? column : column + 1
            target.column = index
            for row in lines.indices {
                lines[row] = padded(lines[row], to: index)
                let delimiter = row == 1
                let spaced = lines[row].cells.first?.hasPrefix(" ") ?? true
                lines[row].cells.insert(delimiter ? (spaced ? " --- " : "---") : empty, at: index)
            }
        case .deleteColumn:
            guard columns > 1 else { return nil }
            for row in lines.indices where column < lines[row].cells.count { lines[row].cells.remove(at: column) }
            target.column = min(column, columns - 2)
        }
        return replacing(lines, row: target.row, column: target.column, in: source)
    }

    /// The change that moves body row `index` (an index into `rows`, at least 2) into the gap before `slot` (an index
    /// into `rows`). The caret goes to the moved row's first cell. Nil when the row would not move.
    func moveRow(_ index: Int, to slot: Int, in source: String) -> Change? {
        guard index >= 2, index < rows.count, slot >= 2, slot <= rows.count, slot != index, slot != index + 1 else { return nil }
        var lines = allLines(in: source)
        let target = slot > index ? slot - 1 : slot
        lines.insert(lines.remove(at: index), at: target)
        return replacing(lines, row: target, column: 0, in: source)
    }

    /// The change that moves column `index` into the gap before `slot`, both counted from the first column. Every row
    /// moves with it, so each column keeps its header, cells and alignment. Nil when the column would not move.
    func moveColumn(_ index: Int, to slot: Int, in source: String) -> Change? {
        let columns = rows[0].cells.count
        guard index >= 0, index < columns, slot >= 0, slot <= columns, slot != index, slot != index + 1 else { return nil }
        let target = slot > index ? slot - 1 : slot
        let lines = allLines(in: source).map { line -> Line in
            var line = line
            while line.cells.count < columns { line.cells.append("  ") }
            line.cells.insert(line.cells.remove(at: index), at: target)
            return line
        }
        // The caret stays on the moved column's cell in the row it was in.
        return replacing(lines, row: current, column: target, in: source)
    }

    /// The change that moves the whole table so it starts at `location`, a line start outside the table, and ends its
    /// new place with a blank line. The table's blank lines below it go with it. Nil when `location` is inside the table
    /// or the blank lines after it, or the table is already there. `start` is where the table begins after the change.
    func move(to location: Int, in source: String) -> (change: Change, start: Int)? {
        let text = source as NSString
        let start = rows[0].start, end = rows[rows.count - 1].end
        var removedEnd = end
        while removedEnd < text.length, text.character(at: removedEnd) == 10 { removedEnd += 1 }
        guard location == 0 || text.character(at: location - 1) == 10, location < start || location >= removedEnd,
              location != start, location != removedEnd else { return nil }
        let block = text.substring(with: NSRange(location: start, length: end - start))
        if location < start {
            // A blank line separates the table from the text above it, unless one is already there.
            let lead = location < 2 || text.character(at: location - 2) == 10 ? "" : "\n"
            let replacement = lead + block + "\n\n" + text.substring(with: NSRange(location: location, length: start - location))
            return (Change(range: NSRange(location: location, length: removedEnd - location), replacement: replacement, row: 0, column: 0),
                    location + lead.utf16.count)
        }
        let before = text.substring(with: NSRange(location: removedEnd, length: location - removedEnd))
        let lead = before.hasSuffix("\n\n") ? "" : "\n"
        let replacement = before + lead + block + "\n\n"
        return (Change(range: NSRange(location: start, length: location - start), replacement: replacement, row: 0, column: 0),
                start + before.utf16.count + lead.utf16.count)
    }

    private func allLines(in source: String) -> [Line] {
        let text = source as NSString
        return rows.map { Line(text.substring(with: NSRange(location: $0.start, length: $0.end - $0.start)) as NSString) }
    }

    /// The smallest source change that turns this table's rows into `lines`, with the caret target.
    private func replacing(_ lines: [Line], row: Int, column: Int, in source: String) -> Change {
        let text = source as NSString
        let start = rows[0].start, end = rows[rows.count - 1].end
        let newline = rows.count > 1 ? text.substring(with: NSRange(location: rows[0].end, length: rows[1].start - rows[0].end)) : "\n"
        let change = Self.minimal(replacing: NSRange(location: start, length: end - start), in: text, with: lines.map(\.text).joined(separator: newline))
        return Change(range: change.range, replacement: change.replacement, row: row, column: column)
    }

    /// Replaces only what differs between `range` and `new`, so the rest keeps its place in the undo history.
    static func minimal(replacing range: NSRange, in text: NSString, with new: String) -> (range: NSRange, replacement: String) {
        let old = text.substring(with: range) as NSString
        let new = new as NSString
        var prefix = 0
        while prefix < old.length, prefix < new.length, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < old.length - prefix, suffix < new.length - prefix,
              old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
        return (NSRange(location: range.location + prefix, length: old.length - prefix - suffix),
                new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix)))
    }
}

struct SourceAnchor {
    let selection: NSRange
    let topLine: NSRange
    /// The first character of the visual line at the top of the page.
    let topOffset: Int

    init(source: String, selection: NSRange, topOffset: Int) {
        self.selection = selection
        let string = source as NSString
        self.topOffset = min(topOffset, string.length)
        topLine = string.lineRange(for: NSRange(location: min(topOffset, string.length), length: 0))
    }

    func selection(in source: String) -> NSRange {
        let count = (source as NSString).length
        let start = min(selection.location, count)
        return NSRange(location: start, length: min(selection.length, count - start))
    }
}

enum Callout {
    /// The title the Rendered lens draws; the `[!TYPE]` marker in the source stays as written.
    static func title(_ type: String) -> String {
        switch type.uppercased() {
        case "NOTE": String(localized: "Note", comment: "GitHub callout title")
        case "TIP": String(localized: "Tip", comment: "GitHub callout title")
        case "IMPORTANT": String(localized: "Important", comment: "GitHub callout title")
        case "WARNING": String(localized: "Warning", comment: "GitHub callout title")
        case "CAUTION": String(localized: "Caution", comment: "GitHub callout title")
        default: type.capitalized
        }
    }

    static func color(_ type: String, accent: NSColor) -> NSColor {
        switch type.uppercased() {
        case "TIP": .systemGreen
        case "WARNING": .systemOrange
        case "IMPORTANT": .systemPurple
        default: accent
        }
    }
}

/// YAML frontmatter at the top of a document, read for the rendered chip row.
struct Frontmatter {
    /// The whole block, fences included, plus its trailing newline.
    let range: NSRange
    /// The YAML between the fences.
    let body: NSRange
    let title: String?
    let tags: [String]
    let date: String?

    var displayDate: String? {
        guard let date else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let parsed = parser.date(from: String(date.prefix(10))) else { return date.isEmpty ? nil : date }
        return parsed.formatted(date: .abbreviated, time: .omitted)
    }

    private static let closingFence = try! NSRegularExpression(pattern: #"(?m)^---[ \t]*$"#)
    /// The last reading, since window updates ask for the same text's title and tags several times a pass (MARKIFY-1H).
    private static let last = OSAllocatedUnfairLock<(source: String, frontmatter: Frontmatter?)?>(initialState: nil)

    static func parse(_ source: String) -> Self? {
        guard source.hasPrefix("---\n") else { return nil }
        if let last = last.withLock({ $0 }), last.source.isSameText(as: source) { return last.frontmatter }
        let frontmatter = read(source)
        last.withLock { $0 = (source, frontmatter) }
        return frontmatter
    }

    private static func read(_ source: String) -> Self? {
        let ns = source as NSString
        guard let close = closingFence.firstMatch(in: source, range: NSRange(location: 4, length: ns.length - 4))?.range else { return nil }
        var end = NSMaxRange(close)
        if end < ns.length, ns.character(at: end) == 10 { end += 1 }
        let body = NSRange(location: 4, length: max(0, close.location - 4))
        let yaml = ns.substring(with: body)
        var tags: [String] = []
        var title: String?
        var date: String?
        var inTagList = false
        for line in yaml.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inTagList, trimmed.hasPrefix("- ") {
                tags.append(clean(String(trimmed.dropFirst(2))))
                continue
            }
            inTagList = false
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].lowercased()
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "tags" {
                if value.isEmpty { inTagList = true }
                else { tags = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",").map { clean(String($0)) } }
            } else if key == "date" {
                date = clean(value)
            } else if key == "title" {
                title = clean(value)
            }
        }
        return Self(range: NSRange(location: 0, length: end), body: body, title: title.flatMap { $0.isEmpty ? nil : $0 },
                    tags: tags.filter { !$0.isEmpty }, date: date)
    }

    private static func clean(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
}

/// An inline `$…$` formula typeset with SwaTex at the size of the text around it, drawn as vectors so it stays sharp
/// at any zoom and in PDF.
struct InlineFormula {
    let list: DisplayList
    let options: RenderOptions
    let metrics: RenderMetrics

    var width: CGFloat { metrics.width }

    init?(latex: String, size: CGFloat, dark: Bool) {
        let latex = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !latex.isEmpty, latex.utf8.count <= 8192, let list = try? SwaTexEngine.displayList(for: latex, style: .text, color: dark ? .white : .black) else { return nil }
        self.list = list
        options = RenderOptions(fontSize: size, padding: 1)
        metrics = DisplayListRenderer.metrics(for: list, options: options)
    }

    /// Draws with the formula's baseline at `baseline` in a flipped context.
    func draw(in context: CGContext, x: CGFloat, baseline: CGFloat) {
        context.saveGState()
        context.translateBy(x: x, y: baseline - metrics.baseline + metrics.height)
        context.scaleBy(x: 1, y: -1)
        DisplayListRenderer.draw(list, in: context, options: options)
        context.restoreGState()
    }
}
