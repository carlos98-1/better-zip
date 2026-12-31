import AppKit
import Quartz
import UniformTypeIdentifiers
import SatchelCore

/// Sends key presses that AppKit does not turn into actions.
final class FileOutlineView: NSOutlineView {
    var onSpace: (() -> Void)?
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case " ": onSpace?()
        case "\u{7F}": onDelete?()
        default: super.keyDown(with: event)
        }
    }

    /// Right-clicking a row outside the selection selects it, as in Finder.
    override func menu(for event: NSEvent) -> NSMenu? {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        if clicked >= 0, !isRowSelected(clicked) { selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false) }
        return super.menu(for: event)
    }
}

/// Writes one dragged item to where Finder asks for it.
final class DragOut: NSObject, NSFilePromiseProviderDelegate {
    private let archive: Archive
    private let path: String
    private let queue: DispatchQueue
    private let operations = OperationQueue()

    init(archive: Archive, path: String, queue: DispatchQueue) {
        self.archive = archive
        self.path = path
        self.queue = queue
        operations.maxConcurrentOperationCount = 1
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (path as NSString).lastPathComponent
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { operations }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        do {
            let holding = FileManager.default.temporaryDirectory.appendingPathComponent("Satchel-drag-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: holding) }
            let made = try queue.sync { try archive.extract([path], to: holding) }
            guard let item = made.first else { throw ArchiveError.failed("The item could not be extracted.") }
            try FileManager.default.moveItem(at: item, to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

@MainActor
final class BrowserController: NSWindowController, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate,
                               NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation, NSSearchFieldDelegate {
    let url: URL
    var onClose: ((BrowserController) -> Void)?
    private(set) var isBusy = false

    private let archive: Archive
    private let queue = DispatchQueue(label: "Satchel.archive", qos: .userInitiated)
    private let previewFolder = FileManager.default.temporaryDirectory.appendingPathComponent("Satchel-preview-\(UUID().uuidString)")
    private var cancelToken = CancelToken()
    private var nodes: [Node] = []
    private var previewRequest = 0

    private let outline = FileOutlineView()
    private let split = NSSplitView()
    private let previewPane = NSView()
    private let previewView = QLPreviewView(frame: .zero, style: .normal)
    private let status = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let stopButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let searchItem = NSSearchToolbarItem(itemIdentifier: NSToolbarItem.Identifier("search"))

    init(archive: Archive) {
        self.archive = archive
        self.url = archive.url
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.title = url.lastPathComponent
        window.representedURL = url
        window.minSize = NSSize(width: 560, height: 320)
        window.delegate = self
        buildContent(in: window)
        let toolbar = NSToolbar(identifier: "browser")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    // MARK: Layout

    private func buildContent(in window: NSWindow) {
        let columns: [(String, String, CGFloat)] = [
            ("name", "Name", 320), ("size", "Size", 90), ("packed", "Packed", 90), ("modified", "Modified", 150), ("method", "Method", 120),
        ]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            outline.addTableColumn(column)
            if id == "name" { outline.outlineTableColumn = column }
        }
        outline.dataSource = self
        outline.delegate = self
        outline.allowsMultipleSelection = true
        outline.usesAlternatingRowBackgroundColors = true
        outline.rowSizeStyle = .default
        outline.target = self
        outline.doubleAction = #selector(openItem(_:))
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.onSpace = { [weak self] in self?.togglePreview(nil) }
        outline.onDelete = { [weak self] in self?.deleteItems(nil) }
        outline.menu = contextMenu()

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true

        if let previewView {
            previewView.autoresizingMask = [.width, .height]
            previewView.frame = previewPane.bounds
            previewPane.addSubview(previewView)
        }
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(scroll)
        split.addArrangedSubview(previewPane)
        previewPane.isHidden = true

        bar.style = .bar
        bar.isHidden = true
        stopButton.target = self
        stopButton.action = #selector(cancelWork(_:))
        stopButton.isHidden = true
        stopButton.controlSize = .small
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let footer = NSStackView(views: [status, bar, stopButton])
        footer.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        bar.widthAnchor.constraint(equalToConstant: 160).isActive = true

        let content = NSView()
        for view in [split, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.topAnchor.constraint(equalTo: split.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 30),
        ])
        window.contentView = content
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("Open", #selector(openItem(_:))), ("Preview", #selector(togglePreview(_:))), ("Extract Selected…", #selector(extractSelected(_:))),
            ("Rename…", #selector(renameItem(_:))), ("Delete…", #selector(deleteItems(_:))),
        ]
        for (title, action) in items {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    // MARK: Loading

    func start() {
        window?.makeKeyAndOrderFront(nil)
        load(password: nil)
    }

    private func load(password: String?) {
        let archive = self.archive
        perform("Opening…", { _, token in try archive.open(password: password, cancel: token) }, failed: { [weak self] error in
            self?.askAgain(after: error, otherwise: { self?.window?.close() }) { self?.load(password: $0) }
        }) { [weak self] in
            guard let self else { return }
            self.reload()
            if self.archive.isEncrypted, password == nil { self.enterPassword(nil) }
        }
    }

    /// For password errors asks once more; shows anything else.
    private func askAgain(after error: Error, otherwise: () -> Void, retry: (String) -> Void) {
        guard let known = error as? ArchiveError, known == .passwordRequired || known == .wrongPassword else {
            Ask.show(error)
            otherwise()
            return
        }
        if let entered = Ask.password(for: url.lastPathComponent, retry: known == .wrongPassword) { retry(entered) } else { otherwise() }
    }

    private func unlock(_ password: String) {
        let archive = self.archive
        perform("Checking password…", { _, token in try archive.unlock(with: password, cancel: token) }, failed: { [weak self] error in
            self?.askAgain(after: error, otherwise: {}) { self?.unlock($0) }
        }) { [weak self] in self?.reload() }
    }

    private var needsPassword: Bool { archive.isEncrypted && (archive.password ?? "").isEmpty }

    private func reload() {
        let expanded = Set((0..<outline.numberOfRows).compactMap { row -> String? in
            guard let node = outline.item(atRow: row) as? Node, outline.isItemExpanded(node) else { return nil }
            return node.path
        })
        let filter = searchItem.searchField.stringValue
        nodes = sorted(Node.tree(from: archive.entries, matching: filter))
        outline.reloadData()
        func expand(_ list: [Node]) {
            for node in list where node.isFolder && (!filter.isEmpty || expanded.contains(node.path)) {
                outline.expandItem(node)
                expand(node.children)
            }
        }
        expand(nodes)
        showSummary()
    }

    private func sorted(_ list: [Node]) -> [Node] {
        let descriptor = outline.sortDescriptors.first
        let key = Node.SortKey(rawValue: descriptor?.key ?? "name") ?? .name
        return Node.sort(list, by: key, ascending: descriptor?.ascending ?? true)
    }

    private func showSummary() {
        let files = archive.entries.filter { !$0.isFolder }
        let size = ByteCountFormatter.string(fromByteCount: files.reduce(0) { $0 + $1.size }, countStyle: .file)
        var parts = ["\(files.count) \(files.count == 1 ? "file" : "files")", size]
        if archive.isEncrypted { parts.append(needsPassword ? "Locked" : "Encrypted") }
        if !archive.canEdit { parts.append("Read only") }
        status.stringValue = parts.joined(separator: "  ·  ")
    }

    // MARK: Running work

    private func perform<T>(_ title: String, _ work: @escaping @Sendable (@escaping ProgressHandler, CancelToken) throws -> T,
                            failed: (@MainActor (Error) -> Void)? = nil, then done: @escaping @MainActor (T) -> Void) {
        guard !isBusy else { NSSound.beep(); return }
        isBusy = true
        let token = CancelToken()
        cancelToken = token
        status.stringValue = title
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        bar.isHidden = false
        stopButton.isHidden = false
        let report: ProgressHandler = { [weak self] value in
            DispatchQueue.main.async { [weak self] in
                self?.bar.isIndeterminate = false
                self?.bar.doubleValue = value * 100
            }
        }
        Background.run(on: queue, { try work(report, token) }) { [weak self] result in
            guard let self else { return }
            self.isBusy = false
            self.bar.stopAnimation(nil)
            self.bar.isHidden = true
            self.stopButton.isHidden = true
            self.showSummary()
            self.window?.toolbar?.validateVisibleItems()
            switch result {
            case .success(let value): done(value)
            case .failure(let error): if let failed { failed(error) } else { Ask.show(error) }
            }
        }
    }

    @objc func cancelWork(_ sender: Any?) { cancelToken.cancel() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isBusy else { return true }
        guard Ask.confirm(title: "Stop and close?", message: "The current task will be cancelled. The archive stays as it was.", button: "Stop") else { return false }
        cancelToken.cancel()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        previewView?.close()
        try? FileManager.default.removeItem(at: previewFolder)
        onClose?(self)
    }

    // MARK: Selection

    private var selected: [Node] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Node }
    }

    /// The folder that new items go into: the selected folder, or the one around the selected file.
    private var currentFolder: String {
        guard selected.count == 1, let node = selected.first else { return "" }
        return node.isFolder ? node.path : ((node.path as NSString).deletingLastPathComponent)
    }

    // MARK: Actions

    @objc func enterPassword(_ sender: Any?) {
        if let password = Ask.password(for: url.lastPathComponent, retry: false) { unlock(password) }
    }

    @objc func extractAll(_ sender: Any?) { extract(nil) }
    @objc func extractSelected(_ sender: Any?) { extract(selected.map(\.path)) }

    private func extract(_ paths: [String]?) {
        if needsPassword { enterPassword(nil); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.prompt = "Extract"
        panel.message = "Choose where to put the files"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let archive = self.archive
        perform("Extracting…", { report, token in try archive.extract(paths, to: folder, progress: report, cancel: token) }) { items in
            NSWorkspace.shared.activateFileViewerSelecting(items)
        }
    }

    @objc func openItem(_ sender: Any?) {
        guard let node = selected.first else { return }
        if node.isFolder {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
            return
        }
        extractForViewing(node) { NSWorkspace.shared.open($0) }
    }

    private func extractForViewing(_ node: Node, then use: @escaping @MainActor (URL) -> Void) {
        if needsPassword { enterPassword(nil); return }
        let archive = self.archive, path = node.path
        // A fresh folder each time keeps the file's real name.
        let folder = previewFolder.appendingPathComponent(UUID().uuidString)
        perform("Reading “\(node.name)”…", { _, token in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try archive.extract([path], to: folder, cancel: token)
        }) { items in
            if let item = items.first { use(item) }
        }
    }

    @objc func togglePreview(_ sender: Any?) {
        previewPane.isHidden.toggle()
        if !previewPane.isHidden { split.setPosition(split.bounds.width * 0.6, ofDividerAt: 0) }
        split.adjustSubviews()
        updatePreview()
    }

    private func updatePreview() {
        previewRequest += 1
        guard !previewPane.isHidden, !needsPassword, selected.count == 1, let node = selected.first, !node.isFolder else {
            previewView?.previewItem = nil
            return
        }
        // Wait a moment, so holding an arrow key does not extract every file.
        let request = previewRequest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.previewRequest == request else { return }
            if self.isBusy { self.updatePreview(); return }
            self.extractForViewing(node) { [weak self] file in
                guard let self, self.previewRequest == request else { return }
                self.previewView?.previewItem = file as NSURL
            }
        }
    }

    @objc func addFiles(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        if panel.runModal() == .OK { add(panel.urls, into: currentFolder) }
    }

    private func add(_ files: [URL], into folder: String) {
        if needsPassword { enterPassword(nil); return }
        let clashes = archive.existingNames(adding: files, into: folder)
        if !clashes.isEmpty {
            guard Ask.confirm(title: clashes.count == 1 ? "Replace “\(clashes[0])”?" : "Replace \(clashes.count) items?",
                              message: "The archive already has items with these names. Folders are merged.", button: "Replace") else { return }
        }
        let archive = self.archive
        perform("Adding…", { report, token in try archive.add(files, into: folder, progress: report, cancel: token) }) { [weak self] in self?.reload() }
    }

    @objc func newFolder(_ sender: Any?) {
        guard let name = Ask.text(title: "New folder", message: "Name of the folder:", value: "", button: "Create") else { return }
        let archive = self.archive, parent = currentFolder
        perform("Creating folder…", { _, _ in try archive.makeFolder(named: name, in: parent) }) { [weak self] in self?.reload() }
    }

    @objc func renameItem(_ sender: Any?) {
        guard let node = selected.first,
              let name = Ask.text(title: "Rename “\(node.name)”", message: "New name:", value: node.name, button: "Rename") else { return }
        let archive = self.archive, path = node.path
        perform("Renaming…", { _, _ in try archive.rename(path, to: name) }) { [weak self] in self?.reload() }
    }

    @objc func deleteItems(_ sender: Any?) {
        let paths = selected.map(\.path)
        guard !paths.isEmpty, archive.canEdit else { NSSound.beep(); return }
        guard Ask.confirm(title: paths.count == 1 ? "Delete “\(selected[0].name)” from the archive?" : "Delete \(paths.count) items from the archive?",
                          message: "This cannot be undone.", button: "Delete") else { return }
        remove(paths)
    }

    @objc func removeJunk(_ sender: Any?) {
        let paths = archive.junkPaths
        guard Ask.confirm(title: "Remove \(paths.count) Mac-only \(paths.count == 1 ? "file" : "files")?",
                          message: "These are .DS_Store files, __MACOSX folders and “._” files. They are not needed on other systems.", button: "Remove") else { return }
        remove(paths)
    }

    private func remove(_ paths: [String]) {
        let archive = self.archive
        perform("Deleting…", { _, token in try archive.delete(paths, cancel: token) }) { [weak self] in self?.reload() }
    }

    @objc func testArchive(_ sender: Any?) {
        if needsPassword { enterPassword(nil); return }
        let archive = self.archive
        perform("Testing…", { report, token in try archive.test(progress: report, cancel: token) }) { [weak self] in
            self?.status.stringValue = "No problems found"
        }
    }

    @objc func convert(_ sender: Any?) {
        if needsPassword { enterPassword(nil); return }
        let archive = self.archive
        CreateFlow.begin(heading: "Convert “\(url.lastPathComponent)”", name: Archive.baseName(of: url),
                         folder: url.deletingLastPathComponent()) { [weak self] destination, options in
            self?.perform("Converting…", { report, token in
                try archive.convert(to: destination, options: options, progress: report, cancel: token)
            }) { made in NSWorkspace.shared.activateFileViewerSelecting([made]) }
        }
    }

    @objc func focusSearch(_ sender: Any?) { searchItem.beginSearchInteraction() }
    func controlTextDidChange(_ notification: Notification) { reload() }

    // MARK: Enabling

    private func allows(_ action: Selector?) -> Bool {
        if isBusy { return action == #selector(focusSearch(_:)) || action == #selector(cancelWork(_:)) }
        switch action {
        case #selector(addFiles(_:)), #selector(newFolder(_:)): return archive.canEdit
        case #selector(deleteItems(_:)): return archive.canEdit && !selected.isEmpty
        case #selector(renameItem(_:)): return archive.canEdit && selected.count == 1
        case #selector(removeJunk(_:)): return archive.canEdit && !archive.junkPaths.isEmpty
        case #selector(extractSelected(_:)), #selector(openItem(_:)): return !selected.isEmpty
        case #selector(enterPassword(_:)): return needsPassword
        default: return true
        }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { allows(menuItem.action) }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { allows(item.action) }

    // MARK: Toolbar

    private static let buttons: [(id: String, label: String, symbol: String, action: Selector)] = [
        ("extract", "Extract All", "tray.and.arrow.up", #selector(extractAll(_:))),
        ("add", "Add", "plus", #selector(addFiles(_:))),
        ("delete", "Delete", "trash", #selector(deleteItems(_:))),
        ("preview", "Preview", "eye", #selector(togglePreview(_:))),
        ("test", "Test", "checkmark.seal", #selector(testArchive(_:))),
        ("convert", "Convert", "arrow.triangle.2.circlepath", #selector(convert(_:))),
    ]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.buttons.map { NSToolbarItem.Identifier($0.id) } + [.flexibleSpace, searchItem.itemIdentifier]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == searchItem.itemIdentifier {
            searchItem.searchField.delegate = self
            return searchItem
        }
        guard let button = Self.buttons.first(where: { $0.id == identifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = button.label
        item.toolTip = button.label
        item.image = NSImage(systemSymbolName: button.symbol, accessibilityDescription: button.label)
        item.isBordered = true
        item.target = self
        item.action = button.action
        return item
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? nodes.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children[index] ?? nodes[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.isFolder ?? false }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        nodes = sorted(nodes)
        outline.reloadData()
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        window?.toolbar?.validateVisibleItems()
        updatePreview()
    }

    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node, let id = tableColumn?.identifier else { return nil }
        let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
        func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
        var text = ""
        switch id.rawValue {
        case "name":
            text = node.name
            let type: UTType = node.isFolder ? .folder : (UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data)
            cell.imageView?.image = NSWorkspace.shared.icon(for: type)
        case "size": text = bytes(node.totalSize)
        case "packed": if !node.isFolder, let packed = node.entry?.packedSize { text = bytes(packed) }
        case "modified": if let date = node.entry?.modified { text = Self.dates.string(from: date) }
        default: text = node.entry?.method ?? ""
        }
        cell.textField?.stringValue = text
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var leading = text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
        if id.rawValue == "name" {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
            ])
            leading = text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6)
        } else if id.rawValue == "size" || id.rawValue == "packed" {
            text.alignment = .right
        }
        NSLayoutConstraint.activate([
            leading,
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // MARK: Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? Node, !isBusy, !needsPassword else { return nil }
        let type: UTType = node.isFolder ? .folder : (UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data)
        let source = DragOut(archive: archive, path: node.path, queue: queue)
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: source)
        provider.userInfo = source // the delegate is weak, so keep it alive here
        return provider
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard archive.canEdit, !isBusy, (info.draggingSource as? NSOutlineView) !== outline else { return [] }
        var target = item as? Node
        if let node = target, !node.isFolder { target = outline.parent(forItem: node) as? Node }
        outline.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let found = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        guard let files = found as? [URL], !files.isEmpty else { return false }
        let folder = (item as? Node)?.path ?? ""
        // Let the drag finish before any question appears.
        DispatchQueue.main.async { self.add(files, into: folder) }
        return true
    }
}
