import AppKit
import SwiftUI
import MarkifyMarkdown

/// Fonts, zoom and colors the editor draws with, built from Settings.
struct EditorTheme: Equatable {
    var proseFont = "New York"
    var monoFont = "SF Mono"
    var proseSize: CGFloat = 18
    var accent = NSColor.controlAccentColor
    var monochromeCode = false

    static let proseSizes: ClosedRange<CGFloat> = 14...26
    var scale: CGFloat { proseSize / 18 }

    /// `NSFontManager` weights run 0-15; 5 is Regular and 9 is Bold.
    private static let regularWeight = 5
    private static let boldWeight = 9

    /// Every installed family a person can pick besides the two built-in choices, sorted as Font Book lists them.
    static var installedFamilies: [String] {
        NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") && $0 != SharedSettings.newYork && $0 != SharedSettings.sfPro }
    }

    /// Whether a saved prose font can still be used: a built-in choice or an installed family.
    static func isAvailable(proseFont name: String) -> Bool {
        name == SharedSettings.newYork || name == SharedSettings.sfPro || NSFontManager.shared.availableFontFamilies.contains(name)
    }

    func prose(_ size: CGFloat, bold: Bool = false, italic: Bool = false) -> NSFont {
        let size = size * scale
        var font = NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        if proseFont != SharedSettings.sfPro {
            // New York is a system design, not a font that can be looked up by name. It is also where a family that is no
            // longer installed falls back to.
            if proseFont != SharedSettings.newYork, Self.isAvailable(proseFont: proseFont),
               let family = NSFontManager.shared.font(withFamily: proseFont, traits: [], weight: bold ? Self.boldWeight : Self.regularWeight, size: size) {
                font = family
            } else if let serif = font.fontDescriptor.withDesign(.serif), let design = NSFont(descriptor: serif, size: size) {
                font = design
            }
        }
        return italic ? adding(.italic, to: font) : font
    }

    /// The same font with bold and/or italic added, keeping its family and size.
    func adding(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        var result = font
        if traits.contains(.bold), !font.fontDescriptor.symbolicTraits.contains(.bold) {
            // Symbolic bold picks Semibold for system designs, so rebuild at the bold weight in the same design.
            let design: NSFontDescriptor.SystemDesign? = font.fontName.contains("NewYork") ? .serif
                : font.fontName.contains("Monospaced") ? .monospaced : font.fontName.hasPrefix(".SF") ? .default : nil
            if let design, let descriptor = NSFont.systemFont(ofSize: font.pointSize, weight: .bold).fontDescriptor.withDesign(design) {
                let italic = descriptor.symbolicTraits.union(font.fontDescriptor.symbolicTraits.intersection(.italic))
                result = NSFont(descriptor: descriptor.withSymbolicTraits(italic), size: font.pointSize) ?? font
            } else {
                result = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
        }
        if traits.contains(.italic) {
            result = NSFont(descriptor: result.fontDescriptor.withSymbolicTraits(result.fontDescriptor.symbolicTraits.union(.italic)), size: result.pointSize) ?? result
        }
        return result
    }

    func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let size = size * scale
        if monoFont == "Menlo", let font = NSFont(name: weight == .bold ? "Menlo-Bold" : "Menlo-Regular", size: size) { return font }
        return .monospacedSystemFont(ofSize: size, weight: weight)
    }

    func ui(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size * scale, weight: weight)
    }

    /// Syntax color for a code token kind, or nil when the code theme is monochrome.
    func code(_ kind: CodeToken) -> NSColor? {
        monochromeCode ? nil : kind.color
    }
}

enum CodeToken: String {
    case keyword, type, literal, comment

    private static let patterns: [(NSRegularExpression, CodeToken)] = ([
        (#"\b(func|let|var|if|else|return|class|struct|import|guard|private|def|const|function|for|while|in|true|false|nil|null)\b"#, .keyword),
        (#"\b[A-Z][A-Za-z0-9_]*\b"#, .type),
        (#""[^"\n]*"|\b[0-9]+(\.[0-9]+)?\b"#, .literal),
        (#"(//|#)[^\n]*"#, .comment)
    ] as [(String, CodeToken)]).map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Token ranges in `code`, in order of kind; a later range wins where they overlap (a comment over a keyword).
    static func tokens(in code: String) -> [(NSRange, CodeToken)] {
        let whole = NSRange(location: 0, length: (code as NSString).length)
        return patterns.flatMap { regex, kind in regex.matches(in: code, range: whole).map { ($0.range, kind) } }
    }

    // One object per kind: two dynamic colors never compare equal, so fresh ones would make every token look changed (#168).
    private static let keywordColor = NSColor.token(light: 0xAD3DA4, dark: 0xFF7AB2)
    private static let typeColor = NSColor.token(light: 0x3F6E74, dark: 0x78C2B3)
    private static let literalColor = NSColor.token(light: 0xC41A16, dark: 0xD9C97C)
    private static let commentColor = NSColor.token(light: 0x8A8F96, dark: 0x7F8C98)

    var color: NSColor {
        switch self {
        case .keyword: Self.keywordColor
        case .type: Self.typeColor
        case .literal: Self.literalColor
        case .comment: Self.commentColor
        }
    }
}

extension NSColor {
    /// A color that switches between light and dark hex values with the appearance.
    static func token(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }

    static let findMatch = token(light: 0xFFD60A, dark: 0xFFD60A, lightAlpha: 0.40, darkAlpha: 0.30)
    static let findCurrent = token(light: 0xFF9F0A, dark: 0xFF9F0A, lightAlpha: 0.70, darkAlpha: 0.65)
    static let codeFill = token(light: 0xF3F1ED, dark: 0x2A2A2D)

    @MainActor private static var calloutFills: [NSColor: NSColor] = [:]

    /// The callout fill for a type's color, one object per color. Two dynamic colors never compare equal, so a fresh
    /// one on each style pass would make every callout look changed and throw away the layout around it (#168).
    @MainActor static func calloutFill(_ color: NSColor) -> NSColor {
        if let fill = calloutFills[color] { return fill }
        let fill = makeCalloutFill(color)
        calloutFills[color] = fill
        return fill
    }

    /// The callout fill recipe: the type's color at a low alpha. Not actor-isolated, because AppKit may resolve it while drawing.
    private nonisolated static func makeCalloutFill(_ color: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            color.withAlphaComponent(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.14 : 0.07)
        }
    }
}

/// Settings › Appearance › Accent color.
enum AccentChoice {
    static let all = ["Multicolor", "Blue", "Purple", "Pink", "Orange", "Green", "Graphite"]

    static func nsColor(_ name: String) -> NSColor {
        switch name {
        case "Blue": .systemBlue
        case "Purple": .systemPurple
        case "Pink": .systemPink
        case "Orange": .systemOrange
        case "Green": .systemGreen
        case "Graphite": .systemGray
        default: .controlAccentColor
        }
    }

    static func color(_ name: String) -> Color { Color(nsColor: nsColor(name)) }
}

/// Settings › Appearance › Page color.
enum PageColor {
    static func color(_ name: String, dark: Bool) -> Color {
        switch name {
        case "White": dark ? Color(red: 22/255, green: 22/255, blue: 24/255) : .white
        case "System": Color(nsColor: .textBackgroundColor)
        default: dark ? Color(red: 30/255, green: 30/255, blue: 32/255) : Color(red: 252/255, green: 251/255, blue: 249/255)
        }
    }
}

/// Liquid Glass for the floating controls, following Settings › Glass style and Reduce Transparency.
struct ChromeGlass<S: Shape>: ViewModifier {
    let shape: S
    var interactive = false
    @AppStorage("glassStyle") private var glassStyle = "System"
    @AppStorage("accentColor") private var accentColor = "Multicolor"
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 1))
        } else if #available(macOS 26, *) {
            content.glassEffect(glass.interactive(interactive), in: shape)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 1))
        }
    }

    @available(macOS 26, *)
    private var glass: Glass {
        switch glassStyle {
        case "Clear": .clear
        case "Tinted": .regular.tint(AccentChoice.color(accentColor).opacity(0.3))
        default: .regular
        }
    }
}

struct ChromeGlassContainer<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer { content }
        } else {
            content
        }
    }
}

extension View {
    func chromeGlass(in shape: some Shape, interactive: Bool = false) -> some View {
        modifier(ChromeGlass(shape: shape, interactive: interactive))
    }
}
