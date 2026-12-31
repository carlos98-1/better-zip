import AppKit

@main
@MainActor
enum SatchelApp {
    // NSApplication does not keep its delegate alive, so this does.
    private static let delegate = AppDelegate()

    static func main() {
        let application = NSApplication.shared
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}
