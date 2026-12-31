import Foundation

public enum ArchiveFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case zip, sevenZip = "7z", tar, tarGz = "tar.gz", tarBz2 = "tar.bz2", tarXz = "tar.xz"

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }
    public var supportsPassword: Bool { self == .zip || self == .sevenZip }
    public var supportsHiddenNames: Bool { self == .sevenZip }
    public var supportsVolumes: Bool { supportsPassword }

    public var title: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZip: return "7-Zip"
        case .tar: return "TAR"
        case .tarGz: return "TAR + gzip"
        case .tarBz2: return "TAR + bzip2"
        case .tarXz: return "TAR + xz"
        }
    }

    /// The compressor wrapped around a tar file, as a 7zz type name.
    var outerType: String? {
        switch self {
        case .tarGz: return "gzip"
        case .tarBz2: return "bzip2"
        case .tarXz: return "xz"
        default: return nil
        }
    }
}

public enum CompressionLevel: Int, CaseIterable, Codable, Sendable, Identifiable {
    case store = 0, fast = 3, normal = 5, best = 9
    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .store: return "No compression"
        case .fast: return "Fast"
        case .normal: return "Normal"
        case .best: return "Smallest"
        }
    }
}

/// The password is left out of Codable on purpose, so saved defaults never hold it.
public struct CreateOptions: Codable, Equatable, Sendable {
    public var format: ArchiveFormat = .zip
    public var level: CompressionLevel = .normal
    public var password = ""
    public var hideNames = false
    /// Size of each part in megabytes; 0 makes one file.
    public var volumeMegabytes = 0
    public var skipMacFiles = true

    public init() {}
    enum CodingKeys: String, CodingKey { case format, level, hideNames, volumeMegabytes, skipMacFiles }
}

public enum MacFiles {
    /// Finder leftovers that mean nothing on other systems.
    public static func isJunk(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".DS_Store" || $0 == "__MACOSX" || $0.hasPrefix("._") }
    }
}
