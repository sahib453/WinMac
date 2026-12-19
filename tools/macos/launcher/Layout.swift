import Foundation

/// The game folder checked against the package's own file list, as `winmac_core::layout` does at start.
///
/// An Xbox package keeps the layout it was built from (`layout_*.xml` next to the executable). A dump that
/// misses some of its files still starts, with stand-in data where they are used, so the files are named
/// here before play. The layout lists names only: a damaged file with the right name is not found. The check
/// only warns. `WINMAC_LAYOUT_CHECK=0` in Advanced turns it off.
struct PackageLayout {
    struct Entry { let chunk: String?; let path: String }

    let listed: Int
    let missing: [Entry]

    /// The check of `folder`. Nil when the folder has no layout or cannot be read.
    static func check(folder: String) -> PackageLayout? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: folder)
        guard let names = try? fm.contentsOfDirectory(atPath: folder) else { return nil }
        let layouts = names.filter {
            let name = $0.lowercased()
            return name.hasPrefix("layout_") && name.hasSuffix(".xml")
        }.sorted()
        guard !layouts.isEmpty else { return nil }
        // With several layouts a file counts only when every one lists it, so a layout left over from an older
        // version of the package cannot name a file an update removed.
        var lists: [[Entry]] = []
        for name in layouts {
            let reader = Reader()
            guard let parser = XMLParser(contentsOf: root.appendingPathComponent(name)) else { return nil }
            parser.delegate = reader
            parser.parse()
            lists.append(reader.entries)
        }
        var count: [String: Int] = [:]
        for list in lists {
            for key in Set(list.map { $0.path.lowercased() }) { count[key, default: 0] += 1 }
        }
        var seen = Set<String>()
        let entries = lists[0].filter {
            let key = $0.path.lowercased()
            return count[key] == lists.count && seen.insert(key).inserted
        }
        var folder = Folder(root: root)
        return PackageLayout(listed: entries.count, missing: entries.filter { !folder.has($0.path) })
    }

    /// The alert text for missing files, or nil when every file is there.
    var message: String? {
        guard !missing.isEmpty else { return nil }
        let chunks = Array(Set(missing.compactMap(\.chunk))).sorted()
        let from = chunks.isEmpty ? "" : chunks.count == 1 ? " (chunk \(chunks[0]))" : " (chunks \(chunks.joined(separator: ", ")))"
        var list = missing.prefix(8).map { "• " + $0.path }
        if missing.count > 8 { list.append("… and \(missing.count - 8) more") }
        return """
        \(missing.count) of \(listed) files listed in the game’s package layout are missing\(from):
        \(list.joined(separator: "\n"))

        The game starts without them but shows stand-in data, such as checkered fallback textures, where they are used. Copy the missing files from your console again.
        """
    }

    /// The `<FileGroup>` entries of one layout, with the `<Chunk>` that holds each.
    private final class Reader: NSObject, XMLParserDelegate {
        var entries: [Entry] = []
        private var chunk: String?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let value = { (key: String) in attributes.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value }
            if name.caseInsensitiveCompare("Chunk") == .orderedSame {
                chunk = value("Id")
            } else if name.caseInsensitiveCompare("FileGroup") == .orderedSame, let include = value("Include") {
                let parts = ((value("DestinationPath") ?? "") + "\\" + include)
                    .split(whereSeparator: { $0 == "\\" || $0 == "/" })
                    .filter { $0 != "." }
                if !parts.isEmpty { entries.append(Entry(chunk: chunk, path: parts.joined(separator: "/"))) }
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name.caseInsensitiveCompare("Chunk") == .orderedSame { chunk = nil }
        }
    }

    /// The folder, looked up without case; each directory is listed once.
    private struct Folder {
        let root: URL
        private var listings: [String: [String: String]?] = [:]

        init(root: URL) { self.root = root }

        mutating func has(_ path: String) -> Bool {
            var parts = path.split(separator: "/").map(String.init)
            guard let last = parts.popLast() else { return false }
            var actual = root
            var key = ""
            for dir in parts {
                guard let name = listing(key, actual)?[dir.lowercased()] else { return false }
                actual.appendPathComponent(name)
                key += "/" + dir.lowercased()
            }
            guard let listing = listing(key, actual) else { return false }
            let names = last.contains(where: { $0 == "*" || $0 == "?" })
                ? listing.values.filter { fnmatch(last, $0, FNM_CASEFOLD) == 0 }
                : listing[last.lowercased()].map { [$0] } ?? []
            return names.contains { name in
                var dir: ObjCBool = false
                return FileManager.default.fileExists(atPath: actual.appendingPathComponent(name).path, isDirectory: &dir) && !dir.boolValue
            }
        }

        private mutating func listing(_ key: String, _ actual: URL) -> [String: String]? {
            if let known = listings[key] { return known }
            let names = try? FileManager.default.contentsOfDirectory(atPath: actual.path)
            let listing = names.map { Dictionary($0.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }) }
            listings[key] = .some(listing)
            return listing
        }
    }
}
