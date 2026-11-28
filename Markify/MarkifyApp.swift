import SwiftUI
import CoreSpotlight
import AppKit
import MarkifyMarkdown

@MainActor
final class MarkifyAppDelegate: NSObject, NSApplicationDelegate {
    /// Set at launch when Settings › On launch is "Library"; the first window consumes it to open the sidebar.
    static var showsLibraryOnNextWindow = false
    static weak var startupDocument: NSDocument?
    static let libraryFolderOpened = Notification.Name("MarkifyLibraryFolderOpened")
    /// The surviving startup view must load the opened file's lens when SwiftUI delivers its new URL.
    static weak var startupDocumentNeedingLens: NSDocument?
    private static let openDocumentsKey = "openDocumentBookmarks"
    /// Tests launch the app as their host, next to any Markify the developer has open.
    private static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Another Markify already running (another copy on disk, the DMG, `open -n`). This one hands it
    /// the files and links it was launched with, and quits: only one Markify runs at a time.
    private var runningInstance: NSRunningApplication?
    private var handedOff: [URL] = []
    private var ready = false
    private var pendingURLs: [URL] = []
    private var openedReports: Set<UUID> = []
    /// Files Markify was asked to open (Finder, `open file.md`), as opposed to the ones it reopens. They stay in front
    /// even when the previous session had them open too, so they are among the reopened documents.
    private static var requested: Set<URL> = []

    func application(_ application: NSApplication, open urls: [URL]) {
        guard runningInstance == nil else { return }
        for url in urls {
            guard url.isFileURL else { continue }
            Self.requested.insert(url.standardizedFileURL)
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in Self.front() }
        }
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return false }
        Task { @MainActor in
            let search = LibrarySearch.shared
            search.start()
            // Yield so the queued initial indexing task can publish its pending state.
            await Task.yield()
            for _ in 0..<1200 {
                if let note = search.snapshot.notes.first(where: { $0.id == identifier }) { Knowledge.open(note.url); return }
                if !search.indexing {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "This note is no longer available to Markify.")
                    alert.informativeText = String(localized: "Its folder may have been removed or need access. Check Settings › Search.")
                    alert.runModal()
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return true
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // markify:// links, used by the help to open the Welcome tour. A URL handler leaves document opening alone.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        runningInstance = Self.isTesting ? nil : NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first { $0 != .current && !$0.isTerminated }
        if runningInstance != nil {
            // Files this copy was asked to open arrive before didFinishLaunching; they go to the running instance.
            NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handOffDocuments(_:withReply:)),
                                                         forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments))
        }
    }

    @objc private func handOffDocuments(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        // One file comes as a single descriptor, several as a 1-based list; each is a bookmark carrying this copy's sandbox access.
        let items = list.numberOfItems == 0 ? [list] : (1...list.numberOfItems).compactMap(list.atIndex)
        handedOff += items.compactMap(\.fileURLValue)
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text), url.scheme == "markify" else { return }
        openURL(url)
    }

    func openURL(_ url: URL) {
        guard url.scheme == "markify" else { return }
        if runningInstance != nil { return handedOff.append(url) }
        guard ready else { pendingURLs.append(url); return }
        receive(url)
    }

    private func receive(_ url: URL) {
        switch url.host() {
        case "welcome": Self.openWelcome()
        case "view":
            do {
                let id = try ReportInbox.id(from: url)
                guard openedReports.insert(id).inserted else { return }
                do { try Self.consumeReport(url) }
                catch { openedReports.remove(id); throw error }
            } catch { Self.reportError(error) }
        default: break
        }
    }

    @discardableResult static func consumeReport(_ url: URL, inbox: ReportInbox = ReportInbox()) throws -> NSDocument {
        let id = try ReportInbox.id(from: url)
        let document = try openUntitled(report: inbox.read(id))
        try inbox.remove(id)
        return document
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let running = runningInstance { return handOff(to: running) }
        BundleAccess.restore()
        if !Self.isTesting { LibrarySearch.shared.start() }
        _ = Updates.controller
        // Registered up front so Help menu items that open a page by anchor work on their first use.
        NSHelpManager.shared.registerBooks(in: .main)
        HelpBook.watchViewer()
        DispatchQueue.main.async {
            self.ready = true
            let requests = self.pendingURLs
            self.pendingURLs.removeAll()
            requests.forEach(self.receive)
            // Tests create their own documents; a delayed Welcome or reopen can claim their startup window.
            guard !Self.isTesting else { return }
            let startup = UserDefaults.standard.string(forKey: "startup") ?? "Reopen last documents"
            let urls = startup == "Reopen last documents" ? Self.lastOpenDocuments() : []
            guard !urls.isEmpty else { return Self.openInitialDocument(startup: startup) }
            // A file the user launched Markify with opens on its own schedule, before or between the reopened ones;
            // whichever finishes last must not leave it covered. Documents outside the reopened set are those.
            let restored = Set(urls.map(\.standardizedFileURL))
            var remaining = urls.count
            for url in urls {
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in
                    remaining -= 1
                    Self.front(documentsNotIn: restored)
                    guard remaining == 0 else { return }
                    Self.openInitialDocument(startup: startup)
                }
            }
        }
    }

    @discardableResult static func openUntitled(report: MarkifyReport) throws -> NSDocument {
        try report.validate()
        let document = try MarkifyDocument.makeUntitled(report: report, display: true)
        NSApp.activate()
        return document
    }

    static func newFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        do { try openUntitled(report: .init(text: text)) }
        catch { reportError(error) }
    }

    private static func reportError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Could not open report")
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    /// Brings the running Markify forward with this launch's files and quits without touching saved state.
    private func handOff(to running: NSRunningApplication) {
        let quit: @Sendable () -> Void = { DispatchQueue.main.async { NSApp.terminate(nil) } }
        guard !handedOff.isEmpty, let app = running.bundleURL else {
            running.activate()
            return quit()
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(handedOff, withApplicationAt: app, configuration: configuration) { _, _ in quit() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A copy that handed off never opened anything; the running instance's documents stay the ones to reopen.
        if runningInstance != nil { return .terminateNow }
        let bookmarks = NSDocumentController.shared.documents.compactMap(\.fileURL).compactMap {
            try? $0.bookmarkData(options: .withSecurityScope)
        }
        UserDefaults.standard.set(bookmarks, forKey: Self.openDocumentsKey)
        HelpBook.closeViewer()
        return .terminateNow
    }

    private static func openInitialDocument(startup: String) {
        guard NSDocumentController.shared.documents.isEmpty else { return }
        if !UserDefaults.standard.bool(forKey: "didShowWelcome") {
            UserDefaults.standard.set(true, forKey: "didShowWelcome")
            if openWelcome() { return }
        }
        showsLibraryOnNextWindow = startup == "Library"
        do { startupDocument = try NSDocumentController.shared.openUntitledDocumentAndDisplay(true) }
        catch { NSApp.presentError(error) }
    }

    /// All file-opening paths reach the document window's configuration, including Finder and File › Open.
    @discardableResult
    static func replaceStartupDocument(with opened: NSDocument) -> Bool {
        guard let startup = startupDocument, startup !== opened,
              let url = opened.fileURL, let type = opened.fileType,
              startup.fileURL == nil, !startup.isDocumentEdited,
              let data = try? startup.fileWrapper(ofType: type).regularFileContents, data.isEmpty,
              let window = startup.windowControllers.first?.window, window.isVisible else { return false }
        // Read successfully before closing either document; a failed open leaves both windows intact.
        do { try startup.revert(toContentsOf: url, ofType: type) }
        catch { return false }
        startupDocument = nil
        opened.close()
        startup.fileType = type
        startupDocumentNeedingLens = startup
        startup.fileURL = url
        startup.updateChangeCount(.changeCleared)
        window.makeKeyAndOrderFront(nil)
        return true
    }

    static func takeStartupOpening(in window: NSWindow?) -> URL? {
        guard let document = startupDocumentNeedingLens, let window,
              document.windowControllers.contains(where: { $0.window === window }),
              let url = document.fileURL else { return nil }
        startupDocumentNeedingLens = nil
        return url
    }

    /// Copies the bundled Welcome tour into the library (once), with the image it shows, and opens it.
    @discardableResult
    static func openWelcome() -> Bool {
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Markify"),
              let target = try? installWelcome(in: folder) else { return false }
        // A tour replaced while it was open shows the new text.
        if let open = NSDocumentController.shared.document(for: target), let type = open.fileType {
            try? open.revert(toContentsOf: target, ofType: type)
        }
        NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, _ in }
        return true
    }

    static func openLibraryFolder() {
        let window = NSApp.keyWindow
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose a folder to show in the Library sidebar.")
        panel.prompt = String(localized: "Open Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url,
              let bookmark = try? url.bookmarkData(options: .withSecurityScope) else { return }
        UserDefaults.standard.set(bookmark, forKey: "libraryBookmark")
        if let window {
            NotificationCenter.default.post(name: libraryFolderOpened, object: window)
        } else {
            showsLibraryOnNextWindow = true
            NSDocumentController.shared.newDocument(nil)
        }
    }

    /// Writes the tour into `folder` unless the user has made it their own, and returns its file.
    static func installWelcome(in folder: URL, bundle: Bundle = .main) throws -> URL {
        guard let bundled = bundle.url(forResource: "Welcome", withExtension: "md") else { throw CocoaError(.fileNoSuchFile) }
        let target = folder.appendingPathComponent("Welcome to Markify.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.copyItem(at: bundled, to: target)
        } else if let data = try? Data(contentsOf: target), previousWelcomes.contains(data.sha256Hex) {
            // An untouched copy of an older tour is replaced by the current one; an edited copy is left alone.
            _ = try FileManager.default.replaceItemAt(target, withItemAt: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).copying(bundled))
        }
        // The tour shows an image the way pasted images are stored: in assets/ beside the document.
        let image = folder.appendingPathComponent("assets/welcome-lenses.webp")
        if let bundledImage = bundle.url(forResource: "welcome-lenses", withExtension: "webp"), !FileManager.default.fileExists(atPath: image.path) {
            try? FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: bundledImage, to: image)
        }
        return target
    }

    /// SHA-256 of every Welcome.md shipped before the current one. Add the old hash when the tour changes:
    /// `git show HEAD:Markify/Resources/Welcome.md | shasum -a 256`.
    static let previousWelcomes: Set<String> = [
        "4c71c72b97d8f69142e6cfe64f0d865c93d27a2d836f69cbcca75a16807a83f3",
        "cef259e416db6f8237f20e12c46b8215f93912890e3a2b344471ecd697072c9e",
    ]

    /// Brings forward the documents that are not among `restored`: files Markify was asked to open.
    private static func front(documentsNotIn restored: Set<URL> = []) {
        for document in NSDocumentController.shared.documents {
            guard let file = document.fileURL?.standardizedFileURL, !restored.contains(file) || requested.contains(file) else { continue }
            document.windowControllers.first?.window?.makeKeyAndOrderFront(nil)
        }
    }

    private static func lastOpenDocuments() -> [URL] {
        let bookmarks = UserDefaults.standard.array(forKey: openDocumentsKey) as? [Data] ?? []
        let open = Set(NSDocumentController.shared.documents.compactMap(\.fileURL))
        return bookmarks.compactMap { data in
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
                  !open.contains(url), url.startAccessingSecurityScopedResource() else { return nil }
            return url
        }
    }
}

@main
struct MarkifyApp: App {
    init() {
        // The Quick Look extension reads the prose font from the App Group, so carry over an earlier choice.
        SharedSettings.migrateProseFont()
        // Crash reports and a sample of performance traces go to Sentry while the user is enrolled in the program
        // (Settings › Privacy). See Telemetry.
        Telemetry.startIfEnabled()
    }
    @NSApplicationDelegateAdaptor(MarkifyAppDelegate.self) private var appDelegate

    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        DocumentGroup(newDocument: MarkifyDocument.newDocument()) { file in
            ContentView(document: file.$document, fileURL: file.fileURL)
        }
        // A default, not a resize after the window opens: a new tab takes its group's size, and one
        // opened in full screen fills the screen (#82).
        .defaultSize(width: 980, height: 660)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            DocumentCopyCommands()
            CommandGroup(replacing: .appInfo) {
                AboutButton()
                CheckForUpdatesButton()
            }
            CommandGroup(after: .newItem) {
                Button("New from Clipboard") { MarkifyAppDelegate.newFromClipboard() }
                    .keyboardShortcut("v", modifiers: [.command, .option, .control])
                    .disabled(NSPasteboard.general.string(forType: .string) == nil)
                Button("Open URL…") { openWindow(id: "open-url") }
                Button("Open Folder…") { MarkifyAppDelegate.openLibraryFolder() }
                Button("Open Bundle Folder…") { BundleAccess.chooseAndOpen() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(after: .help) {
                Button("Keyboard Shortcuts") { HelpBook.open("shortcuts") }
                Button("Markdown Guide") { HelpBook.open("markdown") }
                Button("Coding Agents") { HelpBook.open("coding-agents") }
                Button("Frequently Asked Questions") { HelpBook.open("faq") }
                Divider()
                Button("Welcome to Markify") { MarkifyAppDelegate.openWelcome() }
                Button("Release Notes") { HelpBook.openWeb("https://github.com/spaquet/markify/releases") }
                Button("Markify Website") { HelpBook.openWeb("https://spaquet.github.io/markify/") }
                Button("Report an Issue…") { HelpBook.openWeb("https://github.com/spaquet/markify/issues/new") }
            }
        }
        Window("Open URL", id: "open-url") {
            OpenURLView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultPosition(.center)
        .commandsRemoved()
        Window("About Markify", id: "about") {
            AboutView()
                .containerBackground(.thickMaterial, for: .window)
                .toolbar(removing: .title)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .windowBackgroundDragBehavior(.enabled)
        .restorationBehavior(.disabled)
        .defaultPosition(.center)
        .commandsRemoved()
        Settings {
            SettingsView()
        }
    }
}

/// Markify Help, the Apple Help Book built from help/*.md by scripts/build-help.sh. The Help menu's own
/// "Markify Help" item and its search field come from `CFBundleHelpBookName` in Info.plist.
@MainActor enum HelpBook {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String ?? "com.stephanepaquet.Markify.help"

    /// Opens a help page by its anchor, the page's file name in help/ without `.md`.
    static func open(_ anchor: String) {
        NSHelpManager.shared.openHelpAnchor(anchor, inBook: name)
    }

    static func openWeb(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    /// Help opens in Tips, which keeps running after Markify quits. A Tips that started launching while
    /// Markify was active was launched for Markify's help (the Help menu, its search, `open(_:)`) and quits
    /// with Markify; a Tips that was already running is left alone. Quitting it needs the Apple Events
    /// exception for com.apple.helpviewer in Markify.entitlements.
    private static let viewerIdentifier = "com.apple.helpviewer"
    private static var launchedViewer: NSRunningApplication?
    /// Tips takes focus before its launch is announced, so the launch is compared with when Markify last lost it.
    private static var resignedActive = Date.distantPast

    static func watchViewer() {
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { resignedActive = .now }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                guard app.bundleIdentifier == viewerIdentifier else { return }
                if NSApp.isActive || (app.launchDate ?? .distantPast) <= resignedActive { launchedViewer = app }
            }
        }
    }

    static func closeViewer() {
        guard let viewer = launchedViewer, !viewer.isTerminated else { return }
        viewer.terminate()
    }
}

private extension URL {
    /// Copies `source` to this URL and returns it.
    func copying(_ source: URL) throws -> URL {
        try FileManager.default.copyItem(at: source, to: self)
        return self
    }
}
