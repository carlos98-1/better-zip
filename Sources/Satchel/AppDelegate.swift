import AppKit
import SwiftUI
import SatchelCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var browsers: Set<BrowserController> = []
    private var welcome: NSWindow?
    private let recentMenu = NSMenu(title: "Open Recent")

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        // Files opened from Finder arrive just before or after this call.
        DispatchQueue.main.async { if NSApp.windows.allSatisfy({ !$0.isVisible }) { self.showWelcome(nil) } }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWelcome(nil) }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) { handle(urls) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard JobWindow.isBusy || browsers.contains(where: { $0.isBusy }) else { return .terminateNow }
        guard Ask.confirm(title: "Quit while work is running?", message: "Unfinished work will be cancelled. Your original files stay as they are.",
                          button: "Quit") else { return .terminateCancel }
        JobWindow.cancelAll()
        browsers.forEach { $0.cancelWork(nil) }
        return .terminateNow
    }

    // MARK: Opening

    private func handle(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if files.isEmpty { return }
        if files.allSatisfy(ArchiveFiles.contains) { files.forEach(open) } else { CreateFlow.compress(files) }
    }

    private func open(_ url: URL) {
        if let existing = browsers.first(where: { $0.url == url }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        do {
            let controller = BrowserController(archive: try Archive(url: url, engine: try SevenZip.locate()))
            controller.onClose = { [weak self] closed in self?.browsers.remove(closed) }
            browsers.insert(controller)
            welcome?.close()
            controller.start()
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch { Ask.show(error) }
    }

    @objc func showWelcome(_ sender: Any?) {
        if welcome == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Satchel"
            window.contentViewController = NSHostingController(rootView: WelcomeView(
                model: WelcomeModel(),
                onFiles: { [weak self] in self?.handle($0) },
                onOpen: { [weak self] in self?.openArchive(nil) },
                onCompress: { [weak self] in self?.newArchive(nil) }))
            window.center()
            welcome = window
        }
        welcome?.makeKeyAndOrderFront(nil)
    }

    @objc func openArchive(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.message = "Choose archives to open"
        if panel.runModal() == .OK { panel.urls.forEach(open) }
    }

    @objc func newArchive(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Choose the files and folders to compress"
        panel.prompt = "Compress"
        if panel.runModal() == .OK { CreateFlow.compress(panel.urls) }
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { open(url) }
    }

    // MARK: Finder services (right-click a file, then Services)

    @objc func compressService(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        CreateFlow.compress(Self.files(on: pasteboard))
    }

    @objc func extractService(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        Self.files(on: pasteboard).forEach { extractHere($0, password: nil) }
    }

    private static func files(on pasteboard: NSPasteboard) -> [URL] {
        let found = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (found as? [URL]) ?? []
    }

    private func extractHere(_ url: URL, password: String?) {
        JobWindow.run("Extracting “\(url.lastPathComponent)”…", { report, token in
            let archive = try Archive(url: url, engine: try SevenZip.locate())
            try archive.open(password: password, cancel: token)
            return try archive.extract(to: url.deletingLastPathComponent(), progress: report, cancel: token)
        }) { result in
            switch result {
            case .success(let items): NSWorkspace.shared.activateFileViewerSelecting(items)
            case .failure(let error):
                guard let known = error as? ArchiveError, known == .passwordRequired || known == .wrongPassword else {
                    Ask.show(error)
                    return
                }
                if let entered = Ask.password(for: url.lastPathComponent, retry: known == .wrongPassword) {
                    self.extractHere(url, password: entered)
                }
            }
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        for url in NSDocumentController.shared.recentDocumentURLs {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            menu.addItem(item)
        }
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach { menu.addItem($0) }
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            bar.addItem(holder)
            return menu
        }
        // No target: the action goes to the front window first, then to this delegate.
        func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        _ = add("Satchel", [
            item("About Satchel", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(), servicesItem, .separator(),
            item("Hide Satchel", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(), item("Quit Satchel", #selector(NSApplication.terminate(_:)), "q"),
        ])
        recentMenu.delegate = self
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.submenu = recentMenu
        _ = add("File", [
            item("New Archive…", #selector(newArchive(_:)), "n"), item("Open…", #selector(openArchive(_:)), "o"), recent, .separator(),
            item("Extract All…", #selector(BrowserController.extractAll(_:)), "e"),
            item("Extract Selected…", #selector(BrowserController.extractSelected(_:)), "e", [.command, .shift]),
            item("Convert…", #selector(BrowserController.convert(_:)), "s", [.command, .shift]), .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        _ = add("Edit", [
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"), .separator(),
            item("Find", #selector(BrowserController.focusSearch(_:)), "f"),
        ])
        _ = add("Archive", [
            item("Add Files…", #selector(BrowserController.addFiles(_:)), "a", [.command, .shift]),
            item("New Folder…", #selector(BrowserController.newFolder(_:)), "n", [.command, .shift]),
            item("Rename…", #selector(BrowserController.renameItem(_:)), "r"),
            item("Delete…", #selector(BrowserController.deleteItems(_:)), "\u{8}"), .separator(),
            item("Show or Hide Preview", #selector(BrowserController.togglePreview(_:)), "y"),
            item("Remove Mac-only Files…", #selector(BrowserController.removeJunk(_:))),
            item("Test Archive", #selector(BrowserController.testArchive(_:)), "t"),
            item("Enter Password…", #selector(BrowserController.enterPassword(_:))),
        ])
        NSApp.windowsMenu = add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Welcome", #selector(showWelcome(_:)), "0"),
        ])
        return bar
    }
}
