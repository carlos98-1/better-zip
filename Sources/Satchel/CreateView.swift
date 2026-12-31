import AppKit
import SwiftUI
import SatchelCore

/// SwiftUI's @State is a macro in newer SDKs, and its plugin only comes with
/// full Xcode. An observable object also builds with the Command Line Tools.
@MainActor
final class CreateModel: ObservableObject {
    @Published var options: CreateOptions
    @Published var confirmation = ""
    init(options: CreateOptions) { self.options = options }
}

struct CreateView: View {
    @ObservedObject var model: CreateModel
    let heading: String
    let onCancel: () -> Void
    let onContinue: (CreateOptions) -> Void

    private var options: CreateOptions { model.options }

    private var problem: String? {
        guard options.format.supportsPassword else { return nil }
        if options.password != model.confirmation { return "The passwords do not match." }
        if options.format == .zip && !options.password.allSatisfy({ $0.isASCII }) {
            return "ZIP passwords cannot use accents or emoji. Choose 7-Zip for those."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading).font(.headline).lineLimit(2)
            Form {
                Picker("Format", selection: $model.options.format) {
                    ForEach(ArchiveFormat.allCases) { format in Text(format.title).tag(format) }
                }
                Picker("Compression", selection: $model.options.level) {
                    ForEach(CompressionLevel.allCases) { level in Text(level.title).tag(level) }
                }
                .disabled(options.format == .tar)
                Picker("Split into parts", selection: $model.options.volumeMegabytes) {
                    Text("No").tag(0)
                    Text("10 MB").tag(10)
                    Text("25 MB (email)").tag(25)
                    Text("100 MB").tag(100)
                    Text("1 GB").tag(1024)
                    Text("4 GB").tag(4096)
                }
                .disabled(!options.format.supportsVolumes)
                SecureField("Password", text: $model.options.password).disabled(!options.format.supportsPassword)
                SecureField("Repeat password", text: $model.confirmation).disabled(!options.format.supportsPassword)
                Toggle("Hide file names too", isOn: $model.options.hideNames)
                    .disabled(!options.format.supportsHiddenNames || options.password.isEmpty)
                Toggle("Leave out .DS_Store and other Mac-only files", isOn: $model.options.skipMacFiles)
            }
            if let problem { Text(problem).font(.callout).foregroundColor(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Continue…") { onContinue(options) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Asks for the options, then for the place to save.
@MainActor
enum CreateFlow {
    private static let key = "createOptions"
    private static var windows: Set<NSWindow> = []

    static func begin(heading: String, name: String, folder: URL?, then start: @escaping @MainActor (URL, CreateOptions) -> Void) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "New Archive"
        func close() { window.close(); windows.remove(window) }

        let view = CreateView(model: CreateModel(options: load()), heading: heading, onCancel: { close() }, onContinue: { chosen in
            var options = chosen
            if !options.format.supportsPassword { options.password = "" }
            close()
            let panel = NSSavePanel()
            // A fixed ending avoids "name.tar.gz.gz" from the panel's own handling.
            panel.nameFieldStringValue = name + "." + options.format.fileExtension
            panel.directoryURL = folder
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, var url = panel.url else { return }
            if !url.lastPathComponent.lowercased().hasSuffix("." + options.format.fileExtension) {
                // The panel did not ask about this changed name, so never replace it.
                url = Archive.freeName(url.lastPathComponent + "." + options.format.fileExtension, in: url.deletingLastPathComponent())
            }
            save(options)
            start(url, options)
        })
        let host = NSHostingController(rootView: view)
        window.contentViewController = host
        windows.insert(window)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func compress(_ files: [URL]) {
        guard let first = files.first else { return }
        let folder = first.deletingLastPathComponent()
        let name = files.count == 1 ? Archive.baseName(of: first) : folder.lastPathComponent
        let heading = files.count == 1 ? "Compress “\(first.lastPathComponent)”" : "Compress \(files.count) items"
        begin(heading: heading, name: name, folder: folder) { destination, options in
            JobWindow.run("Creating “\(destination.lastPathComponent)”…", { report, token in
                try Archive.create(at: destination, from: files, options: options, engine: try SevenZip.locate(),
                                   progress: report, cancel: token)
            }) { result in
                switch result {
                case .success(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
                case .failure(let error): Ask.show(error)
                }
            }
        }
    }

    private static func load() -> CreateOptions {
        guard let data = UserDefaults.standard.data(forKey: key),
              let options = try? JSONDecoder().decode(CreateOptions.self, from: data) else { return CreateOptions() }
        return options
    }
    private static func save(_ options: CreateOptions) {
        if let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: key) }
    }
}
