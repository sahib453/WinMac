import Foundation

struct Bindings {
    let file: URL
    let actions: [String]
    let defaults: [String: String]
    let original: String
    let saved: [String: String]
    var values: [String: String]

    static func entry(_ line: String) -> (String, String)? {
        let parts = line.prefix { $0 != ";" }.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return (parts[0].trimmingCharacters(in: .whitespaces).lowercased(),
                parts[1].trimmingCharacters(in: .whitespaces).uppercased())
    }

    static func read(_ file: URL) throws -> String {
        do { return try String(contentsOf: file, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return "" }
    }

    init(root: URL, environment: [String: String]) throws {
        let prefix = environment["WINEPREFIX"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent("target/wineprefix-play")
        if let custom = environment["WINMAC_CONTROLS_FILE"] {
            let path = custom.replacingOccurrences(of: "\\", with: "/")
            if path.lowercased().hasPrefix("z:/") {
                file = URL(fileURLWithPath: String(path.dropFirst(2)))
            } else if path.lowercased().hasPrefix("c:/") {
                file = prefix.appendingPathComponent("drive_c/" + path.dropFirst(3))
            } else if path.hasPrefix("/") {
                file = URL(fileURLWithPath: path)
            } else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
        } else {
            file = prefix.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data/controls.ini")
        }
        let source = root.appendingPathComponent("crates/winmac-hle/src/modules/controls-defaults.txt")
        let entries = try String(contentsOf: source, encoding: .utf8).components(separatedBy: .newlines).compactMap(Self.entry)
        actions = entries.map { $0.0 }
        defaults = Dictionary(uniqueKeysWithValues: entries)
        original = try Self.read(file)
        var current = defaults
        for (key, value) in original.components(separatedBy: .newlines).compactMap(Self.entry)
            where current[key] != nil && !value.isEmpty {
            current[key] = value
        }
        saved = current
        values = current
    }

    static let keys: Set<String> = {
        var names = "BACKSPACE TAB ENTER SHIFT CTRL ALT CAPSLOCK ESC SPACE PAGEUP PAGEDOWN END HOME LEFT UP RIGHT DOWN INSERT DELETE LSHIFT RSHIFT LCTRL RCTRL LALT RALT NUMMULTIPLY NUMADD NUMSUBTRACT NUMDECIMAL NUMDIVIDE"
            .components(separatedBy: " ")
        names += (0...9).map { "NUM\($0)" }
        names += (1...5).map { "MOUSE\($0)" }
        names += (1...12).map { "F\($0)" }
        names += "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".map(String.init)
        return Set(names)
    }()

    var buttons: [String] { actions.filter { $0.hasPrefix("pad_") }.compactMap { defaults[$0] } }
    var changed: [String] { actions.filter { values[$0] != saved[$0] } }
    /// Keyboard and mouse actions the file binds to something other than today's default. A later release's new
    /// defaults never replace these; the launcher offers to reset them instead.
    var customized: [String] { actions.filter { !$0.hasPrefix("pad_") && !Self.same(saved[$0], defaults[$0]) } }

    static func same(_ a: String?, _ b: String?) -> Bool {
        let keys = { (v: String?) in (v ?? "").uppercased().components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        return keys(a) == keys(b)
    }

    func valid(_ action: String) -> Bool {
        let value = (values[action] ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        if value == "NONE" { return true }
        if action.hasPrefix("pad_") { return buttons.contains(value) }
        return value.components(separatedBy: ",").allSatisfy { Self.keys.contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    // Treat CRLF as one newline and preserve each separator in mixed files.
    private var fileLines: [String] {
        original.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    private func writeLines(_ lines: [String]) throws {
        var endings = original.lazy.filter(\.isNewline).makeIterator()
        let fallback = original.contains("\r\n") ? "\r\n" : "\n"
        var output = ""
        for (index, line) in lines.enumerated() {
            if index > 0 { output += endings.next().map(String.init) ?? fallback }
            output += line
        }
        try output.write(to: file, atomically: true, encoding: .utf8)
    }

    func save() throws {
        guard changed.allSatisfy(valid) else { throw CocoaError(.fileWriteInvalidFileName) }
        guard try Self.read(file) == original else { throw CocoaError(.fileWriteFileExists) }
        // Preserve comments, tuning options and any bindings we didn't edit.
        var lines = fileLines
        for key in changed {
            // A binding put back to its default is written commented out, so later defaults reach it.
            let value = values[key]!.trimmingCharacters(in: .whitespaces).uppercased()
            let isDefault = Self.same(value, defaults[key])
            let line = key + " = " + value
            if isDefault {
                // Every line for it, or an earlier one would take over.
                for index in lines.indices where Self.entry(lines[index])?.0 == key { lines[index] = "; " + lines[index] }
            } else if let index = lines.lastIndex(where: { Self.entry($0)?.0 == key }) {
                let comment = lines[index].firstIndex(of: ";").map { " " + lines[index][$0...] } ?? ""
                lines[index] = line + comment
            } else {
                lines.insert(line, at: lines.last == "" ? lines.count - 1 : lines.count)
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeLines(lines)
    }

    /// Comments out every keyboard and mouse binding in the file, so each key follows the current default.
    /// Options (sensitivity and the rest) and controller mappings stay as they are.
    func resetKeys() throws {
        guard try Self.read(file) == original else { throw CocoaError(.fileWriteFileExists) }
        guard !original.isEmpty else { return }
        let lines = fileLines.map { line in
            guard let key = Self.entry(line)?.0, !key.hasPrefix("pad_"), defaults[key] != nil else { return line }
            return "; " + line
        }
        try writeLines(lines)
    }
}
