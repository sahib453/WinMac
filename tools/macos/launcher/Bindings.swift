import Foundation

/// The saves folder of tools/macos/saves-folder.sh: saves, F10 settings and controls.ini in one folder outside every
/// Wine prefix, so Rosetta 2 and native ARM64 Wine share them. winmac.sh points the game at it.
enum SavesFolder {
    static func support(_ environment: [String: String] = [:]) -> URL {
        environment["WINMAC_SUPPORT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/WinMac")
    }

    static func defaultFolder(environment: [String: String] = [:]) -> URL {
        support(environment).appendingPathComponent("Saves")
    }

    static func current(environment: [String: String] = [:]) -> URL {
        let pointer = support(environment).appendingPathComponent("saves-folder")
        if let line = (try? String(contentsOf: pointer, encoding: .utf8))?.split(separator: "\n").first, line.hasPrefix("/") {
            return URL(fileURLWithPath: String(line))
        }
        return defaultFolder(environment: environment)
    }

    private static func isArm64Binary(at path: String) -> Bool {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/file")
        p.arguments = ["-bL", path]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return false }
        let firstLine = String(decoding: data, as: UTF8.self).split(separator: "\n", maxSplits: 1).first ?? ""
        return firstLine.contains("arm64")
    }

    /// Matches tools/macos/winmac.sh's WINEPREFIX selection (Rosetta vs native ARM64 Wine).
    static func defaultPrefix(environment: [String: String], root: URL) -> URL {
        if let explicit = environment["WINEPREFIX"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit)
        }
        let fm = FileManager.default
        let arm64Cache = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/winmac-macos-arm64/target")
        let explicitWine = environment["WINE"].flatMap { value -> String? in
            guard !value.isEmpty else { return nil }
            if value.hasPrefix("/") { return value }
            let base = URL(fileURLWithPath: root.path, isDirectory: true)
            return URL(fileURLWithPath: value, relativeTo: base).standardizedFileURL.path
        }
        let isArm64: Bool
        if environment["WINMAC_WINE_ARM64"] == "1" {
            isArm64 = true
        } else if let explicitWine {
            isArm64 = isArm64Binary(at: explicitWine)
        } else {
            isArm64 = false
        }
        guard isArm64 else {
            return root.appendingPathComponent("target/wineprefix-play")
        }
        let winePath: String? = explicitWine ?? [
            root.appendingPathComponent("target/wine-arm64/bin/wine").path,
            arm64Cache.appendingPathComponent("wine-arm64/bin/wine").path
        ].first { fm.isExecutableFile(atPath: $0) }
        let translator = environment["WINMAC_ARM64_TRANSLATOR"].flatMap { $0.isEmpty ? nil : $0 } ?? "auto"
        let hasCrossArch = winePath.map {
            let dll = URL(fileURLWithPath: $0).deletingLastPathComponent()
                .appendingPathComponent("../lib/wine/aarch64-windows/libcrossarchitecture.dll")
                .standardizedFileURL.path
            return fm.fileExists(atPath: dll)
        } ?? false
        func existingDir(_ url: URL) -> URL? {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue ? url : nil
        }
        if translator != "fex" && (translator == "crossarch" || hasCrossArch) {
            if let dir = existingDir(root.appendingPathComponent("target/wineprefix-arm64-play-crossarch")) { return dir }
            if let dir = existingDir(arm64Cache.appendingPathComponent("wineprefix-arm64-play-crossarch")) { return dir }
        }
        if let dir = existingDir(root.appendingPathComponent("target/wineprefix-arm64-play")) { return dir }
        if let dir = existingDir(arm64Cache.appendingPathComponent("wineprefix-arm64-play")) { return dir }
        if translator == "crossarch" {
            return root.appendingPathComponent("target/wineprefix-arm64-play-crossarch")
        }
        return root.appendingPathComponent("target/wineprefix-arm64-play")
    }

    static func configFileURL(environment: [String: String], root: URL, allowWindowsPath: Bool = true) -> URL {
        guard let raw = environment["WINMAC_CONFIG"] else { return root.appendingPathComponent("winmac.toml") }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return root.appendingPathComponent("winmac.toml") }
        if allowWindowsPath, let resolved = resolveHostPath(raw, environment: environment, root: root) { return resolved }
        let base = URL(fileURLWithPath: root.path, isDirectory: true)
        let exact = URL(fileURLWithPath: allowWindowsPath ? raw.replacingOccurrences(of: "\\", with: "/") : raw,
                        relativeTo: base).standardizedFileURL
        if FileManager.default.fileExists(atPath: exact.path) { return exact }
        return URL(fileURLWithPath: allowWindowsPath ? trimmed.replacingOccurrences(of: "\\", with: "/") : trimmed,
                   relativeTo: base).standardizedFileURL
    }

    private static func decodeTOMLString(from source: Substring) -> String? {
        func skipLeadingNewline(_ s: Substring) -> Substring {
            s.hasPrefix("\n") ? s.dropFirst() : s
        }
        func decodeHex(_ chars: Substring, from idx: String.Index, count: Int) -> (Character, String.Index)? {
            var end = idx
            for _ in 0..<count {
                guard end < chars.endIndex else { return nil }
                end = chars.index(after: end)
            }
            guard let code = UInt32(chars[idx..<end], radix: 16), let scalar = UnicodeScalar(code) else { return nil }
            return (Character(scalar), end)
        }
        func decodeBasic(_ body: Substring, multiline: Bool) -> String? {
            var out = ""
            var i = body.startIndex
            while i < body.endIndex {
                let ch = body[i]
                if ch == "\"" {
                    if multiline {
                        var quotes = 0
                        var q = i
                        while q < body.endIndex && body[q] == "\"" { quotes += 1; q = body.index(after: q) }
                        if quotes >= 3 && quotes <= 5 {
                            for _ in 0..<(quotes - 3) { out.append("\"") }
                            return out
                        }
                        if quotes > 5 { return nil }
                        out.append(contentsOf: body[i..<q])
                        i = q
                        continue
                    }
                    return out
                }
                if !multiline && (ch == "\n" || ch == "\r") { return nil }
                if ch == "\\" {
                    let next = body.index(after: i)
                    guard next < body.endIndex else { return nil }
                    let esc = body[next]
                    if multiline && (esc == " " || esc == "\t" || esc == "\n" || esc == "\r") {
                        var k = next
                        while k < body.endIndex && (body[k] == " " || body[k] == "\t") { k = body.index(after: k) }
                        guard k < body.endIndex && (body[k] == "\n" || body[k] == "\r") else { return nil }
                        while k < body.endIndex && (body[k] == " " || body[k] == "\t" || body[k] == "\n" || body[k] == "\r") {
                            k = body.index(after: k)
                        }
                        i = k
                        continue
                    }
                    let afterEsc = body.index(after: next)
                    switch esc {
                    case "b": out.append("\u{0008}"); i = afterEsc
                    case "t": out.append("\t"); i = afterEsc
                    case "n": out.append("\n"); i = afterEsc
                    case "f": out.append("\u{000C}"); i = afterEsc
                    case "r": out.append("\r"); i = afterEsc
                    case "\"": out.append("\""); i = afterEsc
                    case "\\": out.append("\\"); i = afterEsc
                    case "u":
                        guard let (char, end) = decodeHex(body, from: afterEsc, count: 4) else { return nil }
                        out.append(char); i = end
                    case "U":
                        guard let (char, end) = decodeHex(body, from: afterEsc, count: 8) else { return nil }
                        out.append(char); i = end
                    default: return nil
                    }
                    continue
                }
                out.append(ch)
                i = body.index(after: i)
            }
            return nil
        }

        if source.hasPrefix("'''") {
            let body = skipLeadingNewline(source.dropFirst(3))
            var out = ""
            var i = body.startIndex
            while i < body.endIndex {
                if body[i] == "'" {
                    var quotes = 0
                    var q = i
                    while q < body.endIndex && body[q] == "'" { quotes += 1; q = body.index(after: q) }
                    if quotes >= 3 && quotes <= 5 {
                        for _ in 0..<(quotes - 3) { out.append("'") }
                        return out
                    }
                    if quotes > 5 { return nil }
                    out.append(contentsOf: body[i..<q])
                    i = q
                    continue
                }
                out.append(body[i])
                i = body.index(after: i)
            }
            return nil
        }
        if source.hasPrefix("'") {
            let body = source.dropFirst()
            var i = body.startIndex
            while i < body.endIndex {
                if body[i] == "'" { return String(body[..<i]) }
                if body[i] == "\n" || body[i] == "\r" { return nil }
                i = body.index(after: i)
            }
            return nil
        }
        if source.hasPrefix("\"\"\"") {
            return decodeBasic(skipLeadingNewline(source.dropFirst(3)), multiline: true)
        }
        if source.hasPrefix("\"") {
            return decodeBasic(source.dropFirst(), multiline: false)
        }
        return nil
    }

    /// The `data_dir` value in winmac.toml (or WINMAC_CONFIG), if set.
    static func configDataDir(environment: [String: String], root: URL, allowWindowsPath: Bool = true) -> String? {
        let config = configFileURL(environment: environment, root: root, allowWindowsPath: allowWindowsPath)
        guard let rawText = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var text = rawText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        var i = text.startIndex
        while i < text.endIndex {
            let lineStart = i
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            var cursor = lineStart
            while cursor < lineEnd && (text[cursor] == " " || text[cursor] == "\t") { cursor = text.index(after: cursor) }
            if text[cursor..<lineEnd].hasPrefix("data_dir") {
                var afterKey = text.index(cursor, offsetBy: 8)
                while afterKey < lineEnd && (text[afterKey] == " " || text[afterKey] == "\t") {
                    afterKey = text.index(after: afterKey)
                }
                if afterKey < lineEnd && text[afterKey] == "=" {
                    var rhs = text.index(after: afterKey)
                    while rhs < lineEnd && (text[rhs] == " " || text[rhs] == "\t") { rhs = text.index(after: rhs) }
                    if let decoded = decodeTOMLString(from: text[rhs...]) { return decoded }
                }
            }
            i = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        return nil
    }

    static func resolveHostPath(_ raw: String, environment: [String: String], root: URL) -> URL? {
        func convert(_ value: String) -> URL? {
            if value.hasPrefix("/") { return URL(fileURLWithPath: value) }
            let normalized = value.replacingOccurrences(of: "\\", with: "/")
            if normalized.lowercased().hasPrefix("z:/") {
                return URL(fileURLWithPath: String(normalized.dropFirst(2)))
            }
            if normalized.lowercased().hasPrefix("c:/") {
                let prefix = defaultPrefix(environment: environment, root: root)
                return prefix.appendingPathComponent("drive_c/" + normalized.dropFirst(3))
            }
            return nil
        }
        if let exact = convert(raw), FileManager.default.fileExists(atPath: exact.path) { return exact }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return convert(trimmed)
    }

    /// The effective saves directory winmac.sh / winmac.exe will use for this environment, read live.
    /// Pass `includePrefixFallback: false` for benchmark runs, which snapshot from the shared-saves pointer rather than Play's prefix.
    static func effective(environment: [String: String], root: URL, includePrefixFallback: Bool = true) -> URL? {
        if let explicit = environment["WINMAC_DATA_DIR"], !explicit.isEmpty {
            return resolveHostPath(explicit, environment: environment, root: root)
        }
        if let configured = configDataDir(environment: environment, root: root, allowWindowsPath: includePrefixFallback),
           !configured.isEmpty {
            return resolveHostPath(configured, environment: environment, root: root)
        }
        if includePrefixFallback && environment["WINMAC_SAVES_FOLDER"] == "0" {
            let prefix = defaultPrefix(environment: environment, root: root)
            return prefix.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data")
        }
        return current(environment: environment)
    }

    /// Whether winmac.sh uses the folder: WINMAC_SAVES_FOLDER=0, WINMAC_DATA_DIR or data_dir in winmac.toml opt out.
    static func used(by environment: [String: String], root: URL) -> Bool {
        if environment["WINMAC_SAVES_FOLDER"] == "0" || !(environment["WINMAC_DATA_DIR"] ?? "").isEmpty { return false }
        let config = configFileURL(environment: environment, root: root)
        let text = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        return !text.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("data_dir") && line.dropFirst(8).trimmingCharacters(in: .whitespaces).hasPrefix("=")
        }
    }

    /// Runs tools/macos/saves-folder.sh (prepare, set <folder> or reset). Returns its message when it fails.
    @discardableResult
    static func run(root: URL, _ arguments: [String], environment: [String: String]? = nil) -> String? {
        let p = Process()
        let err = Pipe()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [root.appendingPathComponent("tools/macos/saves-folder.sh").path] + arguments
        if let environment { p.environment = environment }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do { try p.run() } catch { return error.localizedDescription }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus != 0 else { return nil }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "The saves folder could not be changed (exit \(p.terminationStatus))." : message
    }
}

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
        } else if SavesFolder.used(by: environment, root: root) {
            file = SavesFolder.current(environment: environment).appendingPathComponent("controls.ini")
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

    func save() throws {
        guard changed.allSatisfy(valid) else { throw CocoaError(.fileWriteInvalidFileName) }
        guard try Self.read(file) == original else { throw CocoaError(.fileWriteFileExists) }
        // Preserve comments, tuning options and any bindings we didn't edit.
        let newline = original.contains("\r\n") ? "\r\n" : "\n"
        var lines = original.components(separatedBy: newline)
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
        try lines.joined(separator: newline).write(to: file, atomically: true, encoding: .utf8)
    }

    /// Comments out every keyboard and mouse binding in the file, so each key follows the current default.
    /// Options (sensitivity and the rest) and controller mappings stay as they are.
    func resetKeys() throws {
        guard try Self.read(file) == original else { throw CocoaError(.fileWriteFileExists) }
        guard !original.isEmpty else { return }
        let newline = original.contains("\r\n") ? "\r\n" : "\n"
        let lines = original.components(separatedBy: newline).map { line in
            guard let key = Self.entry(line)?.0, !key.hasPrefix("pad_"), defaults[key] != nil else { return line }
            return "; " + line
        }
        try lines.joined(separator: newline).write(to: file, atomically: true, encoding: .utf8)
    }
}
