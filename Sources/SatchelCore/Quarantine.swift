import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Passes macOS's "downloaded from the internet" mark from an archive to what
/// comes out of it, so Gatekeeper still checks apps that arrive in a download.
enum Quarantine {
    static func copy(from archive: URL, to item: URL) {
        #if canImport(Darwin)
        let key = "com.apple.quarantine"
        let length = getxattr(archive.path, key, nil, 0, 0, 0)
        guard length > 0 else { return }
        var value = [UInt8](repeating: 0, count: length)
        guard getxattr(archive.path, key, &value, length, 0, 0) == length else { return }
        func mark(_ path: String) { _ = setxattr(path, key, value, length, 0, XATTR_NOFOLLOW) }
        mark(item.path)
        guard let walker = FileManager.default.enumerator(atPath: item.path) else { return }
        while let child = walker.nextObject() as? String { mark(item.path + "/" + child) }
        #endif
    }
}
