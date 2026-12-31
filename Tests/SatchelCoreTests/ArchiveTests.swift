import XCTest
@testable import SatchelCore

final class ArchiveTests: XCTestCase {
    var root: URL!
    var engine: SevenZip!
    let files = FileManager.default

    override func setUpWithError() throws {
        engine = try SevenZip.locate()
        root = try Archive.makeTemporaryFolder()
        // Names chosen to trip up wildcards, switches, list files and encodings.
        try write("in/a.txt", "alpha")
        try write("in/docs/a.txt", "nested alpha")
        try write("in/docs/ünï = b.txt", "bravo")
        try write("in/docs/star*.txt", "star")
        try write("in/docs/starfish.txt", "fish")
        try write("in/docs/.DS_Store", "junk")
        try write("in/docs/._a.txt", "junk")
        try write("in/-dash.txt", "dash")
        try write("in/@at.txt", "at")
        try write("in/run.sh", "#!/bin/sh\n")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path + "/in/run.sh")
        try files.createSymbolicLink(atPath: root.path + "/in/docs/link", withDestinationPath: "a.txt")
        try files.createDirectory(at: root.appendingPathComponent("in/empty"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? files.removeItem(at: root) }

    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    var inputs: [URL] {
        ["a.txt", "docs", "-dash.txt", "@at.txt", "run.sh", "empty"].map { root.appendingPathComponent("in/" + $0) }
    }
    func make(_ format: ArchiveFormat, name: String = "x", _ edit: (inout CreateOptions) -> Void = { _ in }) throws -> Archive {
        var options = CreateOptions(); options.format = format; edit(&options)
        let made = try Archive.create(at: root.appendingPathComponent(name + "." + format.fileExtension),
                                      from: inputs, options: options, engine: engine)
        return try Archive(url: made, engine: engine)
    }
    func paths(_ archive: Archive) -> Set<String> { Set(archive.entries.map(\.path)) }

    func testRoundTripEveryFormat() throws {
        for format in ArchiveFormat.allCases {
            let archive = try make(format, name: "round")
            try archive.open()
            XCTAssertEqual(paths(archive), ["a.txt", "docs", "docs/a.txt", "docs/ünï = b.txt", "docs/star*.txt",
                "docs/starfish.txt", "docs/link", "-dash.txt", "@at.txt", "run.sh", "empty"], format.rawValue)
            try archive.test()
            let out = root.appendingPathComponent("out-" + format.rawValue)
            try files.createDirectory(at: out, withIntermediateDirectories: true)
            let made = try archive.extract(to: out)
            XCTAssertEqual(made.map(\.lastPathComponent), ["round"])
            XCTAssertEqual(try read(made[0].appendingPathComponent("docs/ünï = b.txt")), "bravo")
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: made[0].path + "/docs/link"), "a.txt")
            XCTAssertTrue(files.isExecutableFile(atPath: made[0].path + "/run.sh"), format.rawValue)
            XCTAssertEqual(try archive.extract(to: out).map(\.lastPathComponent), ["round 2"])
        }
    }

    func testEditEveryFormat() throws {
        try write("more/new.txt", "new"); try write("more/a.txt", "replaced")
        let new = root.appendingPathComponent("more/new.txt"), clash = root.appendingPathComponent("more/a.txt")
        for format in ArchiveFormat.allCases {
            let archive = try make(format, name: "edit")
            try archive.open()
            XCTAssertTrue(archive.canEdit)
            XCTAssertEqual(archive.existingNames(adding: [new, clash], into: "docs"), ["a.txt"])
            try archive.add([new, clash], into: "docs")
            XCTAssertTrue(paths(archive).contains("docs/new.txt"), format.rawValue)
            // Deleting "star*.txt" must not take "starfish.txt"; "a.txt" must not take "docs/a.txt".
            try archive.delete(["docs/star*.txt", "a.txt", "-dash.txt", "@at.txt"])
            try archive.rename("docs", to: "@papers")
            try archive.makeFolder(named: "fresh", in: "@papers")
            XCTAssertThrowsError(try archive.rename("run.sh", to: "@papers"))
            XCTAssertThrowsError(try archive.rename("run.sh", to: "../x"))
            let reopened = try Archive(url: archive.url, engine: engine)
            try reopened.open()
            XCTAssertEqual(paths(reopened), ["@papers", "@papers/a.txt", "@papers/ünï = b.txt", "@papers/starfish.txt",
                "@papers/link", "@papers/new.txt", "@papers/fresh", "run.sh", "empty"], format.rawValue)
            let out = try reopened.extract(["@papers/a.txt"], to: root)
            XCTAssertEqual(try read(out[0]), "replaced")
            try files.removeItem(at: out[0])
        }
    }

    func testExtractSelection() throws {
        let archive = try make(.zip); try archive.open()
        let out = root.appendingPathComponent("sel"); try files.createDirectory(at: out, withIntermediateDirectories: true)
        let made = try archive.extract(["docs", "docs/a.txt", "a.txt"], to: out)
        XCTAssertEqual(Set(made.map(\.lastPathComponent)), ["docs", "a.txt"])
        XCTAssertEqual(try read(out.appendingPathComponent("a.txt")), "alpha")
        XCTAssertEqual(try archive.extract([], to: out), [])
    }

    func testPasswords() throws {
        XCTAssertThrowsError(try make(.zip) { $0.password = "€" })
        for (format, password) in [(ArchiveFormat.zip, "s3 cret"), (.sevenZip, "s3 cret€")] {
            let archive = try make(format, name: "pw") { $0.password = password }
            try archive.open()
            XCTAssertTrue(archive.isEncrypted)
            XCTAssertThrowsError(try archive.extract(to: root)) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired) }
            XCTAssertThrowsError(try archive.add([inputs[0]], into: "docs")) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired) }
            XCTAssertThrowsError(try archive.unlock(with: "nope")) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword) }
            try archive.unlock(with: password)
            try archive.test()
            try write("more/late.txt", "late")
            try archive.add([root.appendingPathComponent("more/late.txt")])
            XCTAssertTrue(archive.entries.first { $0.path == "late.txt" }!.isEncrypted)
            XCTAssertEqual(try read(try archive.extract(["late.txt"], to: root)[0]), "late")
            try files.removeItem(at: root.appendingPathComponent("late.txt"))
        }
    }

    func testHiddenNamesSurviveEditing() throws {
        let archive = try make(.sevenZip) { $0.password = "pw"; $0.hideNames = true }
        XCTAssertThrowsError(try archive.open()) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired) }
        XCTAssertThrowsError(try archive.open(password: "no")) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword) }
        try archive.open(password: "pw")
        try archive.delete(["a.txt"])
        try archive.rename("run.sh", to: "go.sh")
        try write("more/z.txt", "z"); try archive.add([root.appendingPathComponent("more/z.txt")])
        let reopened = try Archive(url: archive.url, engine: engine)
        XCTAssertThrowsError(try reopened.open(), "names must stay hidden after an edit")
    }

    func testVolumes() throws {
        let noise = Data((0..<2_500_000).map { _ in UInt8.random(in: 0...255) })
        try noise.write(to: root.appendingPathComponent("in/docs/noise.bin"))
        let archive = try make(.sevenZip, name: "split") { $0.volumeMegabytes = 1 }
        XCTAssertEqual(archive.url.lastPathComponent, "split.7z.001")
        try archive.open()
        XCTAssertFalse(archive.canEdit)
        XCTAssertThrowsError(try archive.delete(["a.txt"])) { XCTAssertEqual($0 as? ArchiveError, .readOnly) }
        let made = try archive.extract(to: root)
        XCTAssertEqual(made[0].lastPathComponent, "split")
        XCTAssertEqual(try Data(contentsOf: made[0].appendingPathComponent("docs/noise.bin")), noise)
        XCTAssertThrowsError(try make(.sevenZip, name: "split") { $0.volumeMegabytes = 1 })
    }

    func testConvertAndJunk() throws {
        let archive = try make(.zip) { $0.skipMacFiles = false }; try archive.open()
        XCTAssertEqual(Set(archive.junkPaths), ["docs/.DS_Store", "docs/._a.txt"])
        try archive.delete(archive.junkPaths)
        XCTAssertEqual(archive.junkPaths, [])
        var options = CreateOptions(); options.format = .tarXz
        let converted = try Archive(url: try archive.convert(to: root.appendingPathComponent("c.tar.xz"), options: options), engine: engine)
        try converted.open()
        XCTAssertEqual(paths(converted), paths(archive))
    }

    func testFailureLeavesOriginalAlone() throws {
        let archive = try make(.zip); try archive.open()
        let before = try Data(contentsOf: archive.url)
        let token = CancelToken(); token.cancel()
        XCTAssertThrowsError(try archive.add([inputs[0]], into: "docs", cancel: token)) { XCTAssertEqual($0 as? ArchiveError, .cancelled) }
        XCTAssertThrowsError(try Archive.create(at: archive.url, from: inputs, options: CreateOptions(), engine: engine, cancel: token))
        XCTAssertEqual(try Data(contentsOf: archive.url), before)
        try write("bad.zip", "not an archive")
        XCTAssertThrowsError(try Archive(url: root.appendingPathComponent("bad.zip"), engine: engine).open())
    }

    func testTreeAndHelpers() throws {
        func entry(_ path: String, _ size: Int64) -> Entry {
            Entry(path: path, isFolder: false, size: size, packedSize: nil, modified: nil, isEncrypted: false, method: "")
        }
        let nodes = Node.sort(Node.tree(from: [entry("z.txt", 1), entry("b/c/d.txt", 5), entry("b/e10.txt", 2), entry("b/e9.txt", 3)]), by: .name, ascending: true)
        XCTAssertEqual(nodes.map(\.path), ["b", "z.txt"])
        XCTAssertEqual(nodes[0].totalSize, 10)
        XCTAssertEqual(nodes[0].children.map(\.name), ["c", "e9.txt", "e10.txt"])
        XCTAssertEqual(Node.tree(from: [entry("b/c.txt", 1), entry("d.txt", 1)], matching: "C.T").map(\.path), ["b"])
        XCTAssertEqual(Archive.baseName(of: URL(fileURLWithPath: "/q/my.v1.tar.gz")), "my.v1")
        XCTAssertEqual(SevenZip.lastPercent(in: " 12% 4\u{8}\u{8} 57% 9 + file"), 0.57)
        var options = CreateOptions(); options.password = "hidden"
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(options), as: UTF8.self).contains("hidden"))
    }
}
