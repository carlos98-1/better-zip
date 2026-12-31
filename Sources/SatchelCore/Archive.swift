import Foundation

/// One archive on disk. All methods block; use one serial queue per archive.
public final class Archive: @unchecked Sendable {
    public let url: URL
    public private(set) var password: String?
    public private(set) var type = ""
    public private(set) var entries: [Entry] = []

    private let engine: SevenZip
    private let scratch: URL
    /// For .tar.gz and friends: the unpacked tar that every operation works on.
    private var innerTar: URL?
    private var outerType: String?

    public init(url: URL, engine: SevenZip) throws {
        self.url = url
        self.engine = engine
        scratch = try Self.makeTemporaryFolder()
    }

    deinit { try? FileManager.default.removeItem(at: scratch) }

    public var canEdit: Bool {
        if innerTar != nil { return ["gzip", "bzip2", "xz"].contains(outerType ?? "") }
        return ["zip", "7z", "tar"].contains(type) && !isSplit
    }
    public var isEncrypted: Bool { entries.contains(where: \.isEncrypted) }
    public var canUsePassword: Bool { innerTar == nil && ["zip", "7z"].contains(type) }
    private var isSplit: Bool { url.pathExtension.count == 3 && Int(url.pathExtension) != nil }
    private var target: URL { innerTar ?? url }

    // MARK: Reading

    public func open(password: String? = nil, cancel: CancelToken? = nil) throws {
        let outer = try list(url, password: password, cancel: cancel)
        if Self.wrappers.contains(outer.type), outer.entries.count <= 1, Self.looksLikeTar(url, inner: outer.entries.first?.path) {
            let folder = scratch.appendingPathComponent("outer-\(UUID().uuidString)")
            try engine.run(["x", "-y", "-bso0", "-o" + folder.path, "--", url.path], cancel: cancel)
            guard let tar = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first else {
                throw ArchiveError.failed("The compressed file is empty.")
            }
            let inner = try list(tar, password: nil, cancel: cancel)
            if let old = innerTar { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
            innerTar = tar
            outerType = outer.type
            (type, entries) = (inner.type, inner.entries)
        } else {
            (type, entries) = (outer.type, outer.entries)
        }
        self.password = password
    }

    /// Checks a password against the contents, since ZIP lists its names without one.
    public func unlock(with password: String, cancel: CancelToken? = nil) throws {
        if let probe = entries.filter({ $0.isEncrypted && !$0.isFolder }).min(by: { $0.size < $1.size }) {
            try engine.run(["t", "-bso0", "-spd", "-p" + password, "-i!" + probe.path, "--", target.path],
                           password: password, cancel: cancel)
        }
        self.password = password
    }

    public func test(progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws {
        try requirePasswordIfEncrypted()
        // For .tar.gz the outer file holds the checksum.
        try engine.run(["t", "-bso0", "-bsp1", passwordSwitch, "--", url.path],
                       password: password, progress: progress ?? { _ in }, cancel: cancel)
    }

    // MARK: Extracting

    /// Extracts into `folder` and returns the new top-level items. Nothing that
    /// exists is overwritten: a clash gets a number, as in Finder.
    @discardableResult
    public func extract(_ paths: [String]? = nil, to folder: URL, wrapInFolder: Bool = true,
                        progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws -> [URL] {
        let files = FileManager.default
        let staging = try Self.makeTemporaryFolder(near: folder)
        defer { try? files.removeItem(at: staging) }
        try unpack(paths, to: staging, progress: progress, cancel: cancel)

        var items = try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        if let paths {
            // Hand back the chosen items themselves, not their parent folders.
            items = Self.outermost(paths).map { staging.appendingPathComponent($0) }.filter { Self.exists($0) }
        } else if wrapInFolder, items.count > 1 {
            let wrapper = staging.appendingPathComponent(UUID().uuidString)
            try files.createDirectory(at: wrapper, withIntermediateDirectories: false)
            for item in items { try files.moveItem(at: item, to: wrapper.appendingPathComponent(item.lastPathComponent)) }
            Quarantine.copy(from: url, to: wrapper)
            let destination = Self.freeName(Self.baseName(of: url), in: folder)
            try files.moveItem(at: wrapper, to: destination)
            return [destination]
        }
        return try items.map { item in
            Quarantine.copy(from: url, to: item)
            let destination = Self.freeName(item.lastPathComponent, in: folder)
            try files.moveItem(at: item, to: destination)
            return destination
        }
    }

    private func unpack(_ paths: [String]?, to folder: URL, progress: ProgressHandler?, cancel: CancelToken?) throws {
        var arguments = ["x", "-y", "-bso0", "-bsp1", "-spd", passwordSwitch, "-o" + folder.path]
        if let paths {
            guard !paths.isEmpty else { return }
            arguments.append("-i@" + (try writeList(paths)).path)
        }
        try engine.run(arguments + ["--", target.path], password: password, progress: progress ?? { _ in }, cancel: cancel)
    }

    // MARK: Changing

    public func existingNames(adding files: [URL], into folder: String) -> [String] {
        let present = Set(Node.tree(from: entries).flatMap(Self.allPaths))
        return files.map(\.lastPathComponent).filter { present.contains(Self.join(folder, $0)) }
    }

    public func add(_ files: [URL], into folder: String = "", skipMacFiles: Bool = true,
                    progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws {
        try requireEditable()
        try requirePasswordIfEncrypted()
        guard !files.isEmpty else { return }
        // Work on a copy laid out as it should appear in the archive (instant on APFS).
        let staging = try Self.makeTemporaryFolder(near: files[0].deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: staging) }
        let parent = folder.isEmpty ? staging : staging.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        for file in files {
            try FileManager.default.copyItem(at: file, to: parent.appendingPathComponent(file.lastPathComponent))
        }
        let names = files.map { Self.join(folder, $0.lastPathComponent) }
        try change(progress: progress, cancel: cancel) { archive in
            try engine.run(["a", "-y", "-bso0", "-bsp1", "-spd", "-snl", "-t" + type] + encryptionSwitches
                           + (try selection(names, in: staging, skipMacFiles: skipMacFiles)) + ["--", archive.path],
                           in: staging, password: password, progress: progress ?? { _ in }, cancel: cancel)
        }
    }

    public func makeFolder(named name: String, in folder: String = "") throws {
        try requireEditable()
        try Self.validate(name: name)
        let path = Self.join(folder, name)
        guard !entries.contains(where: { $0.path == path || $0.path.hasPrefix(path + "/") }) else {
            throw ArchiveError.failed("“\(name)” already exists.")
        }
        let staging = try Self.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: staging.appendingPathComponent(path), withIntermediateDirectories: true)
        try change { archive in
            try engine.run(["a", "-y", "-bso0", "-spd", "-t" + type] + encryptionSwitches
                           + ["-i!" + path, "--", archive.path], in: staging, password: password)
        }
    }

    public func delete(_ paths: [String], cancel: CancelToken? = nil) throws {
        try requireEditable()
        guard !paths.isEmpty else { return }
        let list = try writeList(paths)
        try change(cancel: cancel) { archive in
            try engine.run(["d", "-y", "-bso0", "-spd"] + encryptionSwitches + ["-i@" + list.path, "--", archive.path],
                           password: password, cancel: cancel)
        }
    }

    public func rename(_ path: String, to name: String) throws {
        try requireEditable()
        try Self.validate(name: name)
        let newPath = Self.join(Node.parent(of: path), name)
        guard newPath != path else { return }
        guard !entries.contains(where: { $0.path == newPath || $0.path.hasPrefix(newPath + "/") }) else {
            throw ArchiveError.failed("“\(name)” already exists.")
        }
        // Rename every entry below the folder too, so this does not depend on
        // whether the archive has an entry for the folder itself.
        let affected = entries.map(\.path).filter { $0 == path || $0.hasPrefix(path + "/") }
        let pairs = affected.flatMap { [$0, newPath + $0.dropFirst(path.count)] }
        let list = try writeList(pairs)
        try change { archive in
            // 7zz reads "@list" only without "--"; the archive path is absolute, so it cannot look like a switch.
            try engine.run(["rn", "-y", "-bso0", "-spd", "-scsUTF-8"] + encryptionSwitches + [archive.path, "@" + list.path], password: password)
        }
    }

    public var junkPaths: [String] { entries.map(\.path).filter(MacFiles.isJunk) }

    // MARK: Creating

    /// Creates a new archive and returns its first file.
    @discardableResult
    public static func create(at destination: URL, from files: [URL], options: CreateOptions, engine: SevenZip,
                              progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws -> URL {
        guard let parent = files.first?.deletingLastPathComponent() else { throw ArchiveError.failed("Choose something to compress.") }
        guard files.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL }) else {
            throw ArchiveError.failed("The chosen items must be in the same folder.")
        }
        if options.format == .zip, !options.password.allSatisfy(\.isASCII) {
            throw ArchiveError.failed("ZIP passwords can only use plain letters, digits and symbols. Use 7-Zip format for accents or emoji.")
        }
        let manager = FileManager.default
        // Build beside the destination and move at the end, so a failure or a
        // cancel never leaves half an archive or damages an old one.
        let staging = try makeTemporaryFolder(near: destination.deletingLastPathComponent())
        defer { try? manager.removeItem(at: staging) }
        let worker = try Archive(url: destination, engine: engine)
        let report = progress ?? { _ in }
        let chosen = try worker.selection(files.map(\.lastPathComponent), in: parent, skipMacFiles: options.skipMacFiles)
        let output = staging.appendingPathComponent(destination.lastPathComponent)
        let level = "-mx=\(options.level.rawValue)"

        if let outer = options.format.outerType {
            let tar = staging.appendingPathComponent(baseName(of: destination) + ".tar")
            try engine.run(["a", "-y", "-bso0", "-bsp1", "-spd", "-snl", "-ttar"] + chosen + ["--", tar.path],
                           in: parent, progress: { report($0 / 2) }, cancel: cancel)
            try engine.run(["a", "-y", "-bso0", "-bsp1", "-t" + outer, gentle(level, for: outer), "--", output.path, tar.path],
                           progress: { report(0.5 + $0 / 2) }, cancel: cancel)
            try manager.removeItem(at: tar)
        } else {
            var arguments = ["a", "-y", "-bso0", "-bsp1", "-spd", "-snl", "-t" + options.format.rawValue]
            if options.format != .tar { arguments.append(level) }
            if options.format == .zip { arguments.append("-mcu=on") }
            if options.format.supportsPassword, !options.password.isEmpty {
                arguments.append("-p" + options.password)
                if options.format == .zip { arguments.append("-mem=AES256") }
                else if options.hideNames { arguments.append("-mhe=on") }
            }
            if options.format.supportsVolumes, options.volumeMegabytes > 0 { arguments.append("-v\(options.volumeMegabytes)m") }
            try engine.run(arguments + chosen + ["--", output.path], in: parent, password: options.password,
                           progress: report, cancel: cancel)
        }

        let results = try manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !results.isEmpty else { throw ArchiveError.failed("No archive was created.") }
        let folder = destination.deletingLastPathComponent()
        if results.count > 1 || results[0].lastPathComponent != destination.lastPathComponent {
            // Mixing new parts with old ones would make a broken archive.
            for part in results where exists(folder.appendingPathComponent(part.lastPathComponent)) {
                throw ArchiveError.failed("“\(part.lastPathComponent)” already exists. Choose another name.")
            }
        }
        let finals = try results.map { try replace(folder.appendingPathComponent($0.lastPathComponent), with: $0) }
        return finals[0]
    }

    /// Writes the contents to a new archive in another format.
    @discardableResult
    public func convert(to destination: URL, options: CreateOptions,
                        progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws -> URL {
        let staging = try Self.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let report = progress ?? { _ in }
        try unpack(nil, to: staging, progress: { report($0 / 2) }, cancel: cancel)
        let items = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        return try Self.create(at: destination, from: items, options: options, engine: engine,
                               progress: { report(0.5 + $0 / 2) }, cancel: cancel)
    }

    // MARK: Helpers

    private static let wrappers: Set<String> = ["gzip", "bzip2", "xz", "zstd", "lzma", "Z"]

    private static func looksLikeTar(_ url: URL, inner: String?) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return (inner ?? "").lowercased().hasSuffix(".tar")
            || ["tgz", "tbz", "tbz2", "txz", "tzst", "taz", "tlz"].contains(url.pathExtension.lowercased())
            || (name as NSString).deletingPathExtension.hasSuffix(".tar")
    }

    /// Level 9 for gzip and bzip2 is many times slower for a tiny gain.
    private static func gentle(_ level: String, for outer: String) -> String {
        outer != "xz" && level == "-mx=9" ? "-mx=7" : level
    }

    private var passwordSwitch: String { "-p" + (password ?? "") }

    /// For commands that change the archive. They stop to ask when "-p" is empty.
    private var encryptionSwitches: [String] {
        guard let password, !password.isEmpty, canUsePassword else { return [] }
        return ["-p" + password] + (type == "zip" ? ["-mem=AES256"] : [])
    }

    private func requireEditable() throws { if !canEdit { throw ArchiveError.readOnly } }

    /// Without this, new files would go unencrypted into an encrypted archive.
    private func requirePasswordIfEncrypted() throws {
        if isEncrypted, (password ?? "").isEmpty { throw ArchiveError.passwordRequired }
    }

    private func list(_ file: URL, password: String?, cancel: CancelToken?) throws -> Listing {
        Listing(try engine.run(["l", "-slt", "-sccUTF-8", "-p" + (password ?? ""), "--", file.path],
                               password: password, cancel: cancel))
    }

    /// Changes a copy and swaps it in, then reads the archive again.
    private func change(progress: ProgressHandler? = nil, cancel: CancelToken? = nil, _ body: (URL) throws -> Void) throws {
        let staging = try Self.makeTemporaryFolder(near: url.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(target.lastPathComponent)
        try FileManager.default.copyItem(at: target, to: copy)
        try body(copy)
        if let outerType {
            let packed = staging.appendingPathComponent("packed-" + url.lastPathComponent)
            try engine.run(["a", "-y", "-bso0", "-bsp1", "-t" + outerType, "--", packed.path, copy.path],
                           progress: progress ?? { _ in }, cancel: cancel)
            _ = try Self.replace(url, with: packed)
        } else {
            _ = try Self.replace(url, with: copy)
        }
        try open(password: password)
    }

    /// Switches that pick exactly `names` (relative to `folder`), without wildcards.
    private func selection(_ names: [String], in folder: URL, skipMacFiles: Bool) throws -> [String] {
        var switches = ["-i@" + (try writeList(names)).path]
        guard skipMacFiles else { return switches }
        var junk = names.filter(MacFiles.isJunk)
        for name in names {
            guard let walker = FileManager.default.enumerator(atPath: folder.appendingPathComponent(name).path) else { continue }
            while let item = walker.nextObject() as? String {
                if MacFiles.isJunk(item) { junk.append(name + "/" + item) }
            }
        }
        if !junk.isEmpty { switches.append("-x@" + (try writeList(junk)).path) }
        return switches
    }

    private func writeList(_ paths: [String]) throws -> URL {
        guard !paths.contains(where: { $0.contains(where: \.isNewline) }) else {
            throw ArchiveError.failed("Names that contain a line break are not supported.")
        }
        let file = scratch.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(paths.joined(separator: "\n").utf8).write(to: file)
        return file
    }

    private static func validate(name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains(where: \.isNewline) {
            throw ArchiveError.failed("“\(name)” is not a valid name.")
        }
    }

    private static func allPaths(_ node: Node) -> [String] { [node.path] + node.children.flatMap(allPaths) }
    private static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    /// Drops paths that sit inside another chosen folder.
    public static func outermost(_ paths: [String]) -> [String] {
        let chosen = Set(paths)
        return paths.filter { path in
            var parent = Node.parent(of: path)
            while !parent.isEmpty {
                if chosen.contains(parent) { return false }
                parent = Node.parent(of: parent)
            }
            return true
        }
    }

    public static func baseName(of url: URL) -> String {
        var name = url.lastPathComponent as NSString
        if Int(name.pathExtension) != nil { name = name.deletingPathExtension as NSString }
        name = name.deletingPathExtension as NSString
        if name.pathExtension.lowercased() == "tar" { name = name.deletingPathExtension as NSString }
        return name as String
    }

    /// Sees broken symbolic links too, which fileExists does not.
    private static func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    public static func freeName(_ name: String, in folder: URL) -> URL {
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var number = 2
        while exists(candidate) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return candidate
    }

    private static func replace(_ destination: URL, with file: URL) throws -> URL {
        if exists(destination) {
            #if os(macOS)
            // Atomic, and keeps Finder tags and dates.
            return try FileManager.default.replaceItemAt(destination, withItemAt: file) ?? destination
            #else
            try FileManager.default.removeItem(at: destination)
            #endif
        }
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    /// A folder on the same volume as `place` when possible, so moves are instant.
    static func makeTemporaryFolder(near place: URL? = nil) throws -> URL {
        #if os(macOS)
        if let place, let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                                appropriateFor: place, create: true) { return folder }
        #endif
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Satchel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
