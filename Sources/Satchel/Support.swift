import AppKit
import SatchelCore

enum Background {
    /// Runs `work` on `queue`, then hands its result to the main thread.
    static func run<T>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T,
                       then done: @escaping @MainActor (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result { try work() }
            DispatchQueue.main.async { done(result) }
        }
    }
}

enum ArchiveFiles {
    static let extensions: Set<String> = [
        "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "zst", "tzst", "lzma", "z",
        "iso", "dmg", "cab", "xar", "pkg", "jar", "war", "ipa", "apk", "epub", "cbz", "cbr", "deb", "rpm",
        "cpio", "lzh", "lha", "arj", "wim", "001",
    ]
    static func contains(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
}

@MainActor
enum Ask {
    static func password(for name: String, retry: Bool) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        return ask(title: retry ? "That password did not work" : "“\(name)” is encrypted",
                   message: "Enter the password to continue.", field: field, button: "Unlock")
    }

    static func text(title: String, message: String, value: String, button: String) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = value
        return ask(title: title, message: message, field: field, button: button)
    }

    static func confirm(title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func show(_ error: Error) {
        if let known = error as? ArchiveError, known == .cancelled { return }
        let alert = NSAlert()
        alert.messageText = "Satchel could not finish"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    private static func ask(title: String, message: String, field: NSTextField, button: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}

/// A small window with a progress bar, for work that has no browser window.
@MainActor
final class JobWindow: NSObject {
    private static var active: Set<JobWindow> = []
    private let window: NSWindow
    private let bar = NSProgressIndicator()
    private let token = CancelToken()

    static func run<T>(_ title: String, _ work: @escaping @Sendable (@escaping ProgressHandler, CancelToken) throws -> T,
                       then done: @escaping @MainActor (Result<T, Error>) -> Void) {
        let job = JobWindow(title: title)
        active.insert(job)
        let token = job.token
        let report: ProgressHandler = { value in
            DispatchQueue.main.async { job.show(value) }
        }
        Background.run(on: DispatchQueue.global(qos: .userInitiated), { try work(report, token) }) { result in
            job.window.close()
            active.remove(job)
            done(result)
        }
    }

    static var isBusy: Bool { !active.isEmpty }
    static func cancelAll() { active.forEach { $0.token.cancel() } }

    private init(title: String) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 100),
                          styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Satchel"
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingMiddle
        let button = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        let stack = NSStackView(views: [label, bar, button])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        window.contentView = stack
        bar.widthAnchor.constraint(equalToConstant: 340).isActive = true
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 340).isActive = true
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func show(_ value: Double) {
        bar.isIndeterminate = false
        bar.doubleValue = value * 100
    }

    @objc private func cancel(_ sender: Any?) { token.cancel() }
}
