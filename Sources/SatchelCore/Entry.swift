import Foundation

public struct Entry: Equatable, Sendable {
    public var path: String
    public var isFolder: Bool
    public var size: Int64
    public var packedSize: Int64?
    public var modified: Date?
    public var isEncrypted: Bool
    public var method: String

    public var name: String { (path as NSString).lastPathComponent }
}

struct Listing {
    var type = ""
    var entries: [Entry] = []

    /// Parses `7zz l -slt`: archive properties, a dashed line, then one block per entry.
    init(_ text: String) {
        var fields: [String: String] = [:]
        var inEntries = false

        func date(_ value: String?) -> Date? {
            guard let value, value.count >= 19 else { return nil }
            return Self.formatter.date(from: String(value.prefix(19)))
        }
        func flush() {
            defer { fields = [:] }
            guard inEntries, let path = fields["Path"], !path.isEmpty else { return }
            let folder = fields["Folder"] == "+" || (fields["Attributes"] ?? "").hasPrefix("D")
            entries.append(Entry(path: path, isFolder: folder,
                                 size: Int64(fields["Size"] ?? "") ?? 0,
                                 packedSize: Int64(fields["Packed Size"] ?? ""),
                                 modified: date(fields["Modified"]),
                                 isEncrypted: fields["Encrypted"] == "+",
                                 method: fields["Method"] ?? ""))
        }
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if !inEntries {
                if line == "----------" { inEntries = true; fields = [:] }
                // Nested containers print several types; the last one owns the entries.
                else if line.hasPrefix("Type = ") { type = String(line.dropFirst(7)) }
                continue
            }
            if line.isEmpty { flush(); continue }
            guard let separator = line.range(of: " = ") else { continue }
            fields[String(line[..<separator.lowerBound])] = String(line[separator.upperBound...])
        }
        flush()
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

/// A file or folder in the outline. Folders that an archive only implies
/// ("a/b.txt" without an entry for "a") get a node as well.
public final class Node {
    public let path: String
    public let name: String
    public private(set) var entry: Entry?
    public private(set) var children: [Node] = []
    public private(set) var isFolder: Bool
    public private(set) var totalSize: Int64 = 0

    init(path: String, entry: Entry?, isFolder: Bool) {
        self.path = path
        self.name = (path as NSString).lastPathComponent
        self.entry = entry
        self.isFolder = isFolder
    }

    public enum SortKey: String, Sendable { case name, size, packed, modified, method }

    public static func tree(from entries: [Entry], matching filter: String = "") -> [Node] {
        let root = Node(path: "", entry: nil, isFolder: true)
        var folders: [String: Node] = ["": root]

        func folder(_ path: String) -> Node {
            if let known = folders[path] { return known }
            let node = Node(path: path, entry: nil, isFolder: true)
            folders[path] = node
            folder(parent(of: path)).children.append(node)
            return node
        }
        for entry in entries {
            if !filter.isEmpty, entry.name.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) == nil { continue }
            if entry.isFolder {
                folder(entry.path).entry = entry
            } else {
                folder(parent(of: entry.path)).children.append(Node(path: entry.path, entry: entry, isFolder: false))
            }
        }
        root.addUpSizes()
        return root.children
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    @discardableResult
    private func addUpSizes() -> Int64 {
        totalSize = isFolder ? children.reduce(0) { $0 + $1.addUpSizes() } : (entry?.size ?? 0)
        return totalSize
    }

    /// Folders always come before files.
    public static func sort(_ nodes: [Node], by key: SortKey, ascending: Bool) -> [Node] {
        for node in nodes where node.isFolder {
            node.children = sort(node.children, by: key, ascending: ascending)
        }
        func order(_ a: Node, _ b: Node) -> ComparisonResult {
            func compare<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
                x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            }
            switch key {
            case .name: return .orderedSame
            case .size: return compare(a.totalSize, b.totalSize)
            case .packed: return compare(a.entry?.packedSize ?? 0, b.entry?.packedSize ?? 0)
            case .modified: return compare(a.entry?.modified ?? .distantPast, b.entry?.modified ?? .distantPast)
            case .method: return compare(a.entry?.method ?? "", b.entry?.method ?? "")
            }
        }
        return nodes.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            var result = order(a, b)
            if result == .orderedSame {
                result = a.name.compare(b.name, options: [.caseInsensitive, .numeric])
            }
            return result == (ascending ? .orderedAscending : .orderedDescending)
        }
    }
}
