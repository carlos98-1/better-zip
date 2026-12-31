import Foundation

public enum ArchiveError: LocalizedError, Equatable {
    case engineMissing
    case passwordRequired
    case wrongPassword
    case readOnly
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .engineMissing: return "The 7-Zip engine (7zz) was not found."
        case .passwordRequired: return "This archive is encrypted and needs a password."
        case .wrongPassword: return "That password is not correct."
        case .readOnly: return "This archive format can be read but not changed."
        case .cancelled: return "The operation was cancelled."
        case .failed(let message): return message
        }
    }
}

/// Lets the UI stop a running operation from another thread.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    func attach(_ newProcess: Process?) {
        lock.lock(); defer { lock.unlock() }
        process = newProcess
        if cancelled, let newProcess, newProcess.isRunning { newProcess.terminate() }
    }
}

public typealias ProgressHandler = @Sendable (Double) -> Void

/// Runs the 7zz command-line tool. Calls block, so use a background queue.
public struct SevenZip: Sendable {
    public let tool: URL

    public init(tool: URL) { self.tool = tool }

    /// The copy inside the app comes first, then Homebrew's.
    public static func locate() throws -> SevenZip {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["SATCHEL_7ZZ"] {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let bundled = Bundle.main.url(forResource: "7zz", withExtension: nil) {
            candidates.append(bundled)
        }
        candidates += ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].map { URL(fileURLWithPath: $0) }
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ArchiveError.engineMissing
        }
        return SevenZip(tool: tool)
    }

    @discardableResult
    func run(_ arguments: [String], in directory: URL? = nil, password: String? = nil,
             progress: ProgressHandler? = nil, cancel: CancelToken? = nil) throws -> String {
        if cancel?.isCancelled == true { throw ArchiveError.cancelled }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        do { try process.run() } catch {
            throw ArchiveError.failed("Could not start 7zz: \(error.localizedDescription)")
        }
        cancel?.attach(process)
        defer { cancel?.attach(nil) }

        // Drain stderr separately: a full pipe would block the tool.
        let errorBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorBox.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        var output = Data()
        while true {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            if let progress {
                if let percent = Self.lastPercent(in: String(decoding: chunk, as: UTF8.self)) { progress(percent) }
            } else {
                output.append(chunk)
            }
        }
        group.wait()
        process.waitUntilExit()

        if cancel?.isCancelled == true { throw ArchiveError.cancelled }
        let text = String(decoding: output, as: UTF8.self)
        // Exit code 1 means "finished with warnings", for example a file that
        // could not be read. Report it: silently losing a file is worse.
        guard process.terminationStatus == 0 else {
            let errors = String(decoding: errorBox.data, as: UTF8.self)
            if (errors + text).contains("Wrong password") {
                throw (password ?? "").isEmpty ? ArchiveError.passwordRequired : ArchiveError.wrongPassword
            }
            throw ArchiveError.failed(Self.summary(of: errors.isEmpty ? text : errors))
        }
        return text
    }

    static func lastPercent(in text: String) -> Double? {
        guard let end = text.lastIndex(of: "%") else { return nil }
        let digits = text[..<end].reversed().prefix(while: \.isNumber).reversed()
        return Double(String(digits)).map { min($0 / 100, 1) }
    }

    static func summary(of text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? "7-Zip could not finish the operation." : lines.prefix(6).joined(separator: "\n")
    }
}

private final class DataBox: @unchecked Sendable { var data = Data() }
