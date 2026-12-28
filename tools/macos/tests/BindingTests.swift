import Foundation

@main
struct BindingTests {
    static func main() throws {
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        func load() throws -> Bindings {
            try Bindings(root: root, environment: ["WINEPREFIX": prefix.path, "WINMAC_SUPPORT_DIR": prefix.path, "WINMAC_CONFIG": "/nonexistent"])
        }
        // controls.ini is in the saves folder that every Wine runtime shares, unless saves are kept elsewhere.
        precondition(try! load().file.path == prefix.appendingPathComponent("Saves/controls.ini").path)
        let pointer = prefix.appendingPathComponent("saves-folder")
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try "/Volumes/Games/WinMac Saves\n".write(to: pointer, atomically: true, encoding: .utf8)
        precondition(try! load().file.path == "/Volumes/Games/WinMac Saves/controls.ini")
        try FileManager.default.removeItem(at: pointer)
        let own = try Bindings(root: root, environment: ["WINEPREFIX": prefix.path, "WINMAC_SAVES_FOLDER": "0"])
        precondition(own.file.path.hasSuffix("drive_c/users/crossover/AppData/Local/winmac/data/controls.ini"))
        var map = try load()
        precondition(map.actions.count > 60 && map.buttons.count == 14)
        precondition(map.actions.allSatisfy(map.valid))
        precondition(map.values["cancel"] == "BACKSPACE" && map.values["reload"] == "CTRL")
        for action in ["drive_gas", "drive_brake", "drive_left", "drive_right"] {
            precondition(map.values[action] == "NONE")
        }
        map.values["shoot_key"] = "F13"
        precondition(!map.valid("shoot_key"))
        map.values["shoot_key"] = "J, MOUSE4"
        map.values["pad_a"] = "B"
        map.values["pad_b"] = "A"
        try map.save()
        let saved = try load()
        precondition(saved.values == map.values)
        let fixture = "; comment\r\nsensitivity = 2\r\nMOVE_UP = R ; kept\r\npad_b = none\r\n"
        try fixture.write(to: map.file, atomically: true, encoding: .utf8)
        do { try map.save(); fatalError("Overwrote external changes") }
        catch CocoaError.fileWriteFileExists {}
        map = try load()
        precondition(map.values["pad_b"] == "NONE")
        map.values["move_up"] = map.defaults["move_up"]
        try map.save()
        let updated = try load()
        // Put back to its default, the line is commented out so a later default reaches it.
        precondition(updated.original == fixture.replacingOccurrences(of: "MOVE_UP = R", with: "; MOVE_UP = R"))
        precondition(updated.values["move_up"] == "W" && updated.customized.isEmpty)

        // A user's own keys are kept over the defaults and reported; Reset keys comments them out only.
        let custom = "sensitivity = 2\njump = X\nlook_behind = n\npad_b = none\naim_key = mouse2\n"
        try custom.write(to: map.file, atomically: true, encoding: .utf8)
        let mine = try load()
        precondition(mine.values["jump"] == "X" && mine.customized == ["jump", "look_behind"])
        try mine.resetKeys()
        let reset = try load()
        precondition(reset.customized.isEmpty && reset.values["pad_b"] == "NONE" && reset.values["jump"] == "B")
        precondition(reset.original == "sensitivity = 2\n; jump = X\n; look_behind = n\npad_b = none\n; aim_key = mouse2\n")
        precondition(!SavesFolder.used(by: ["WINMAC_DATA_DIR": "Z:\\saves"], root: root))
        // Effective saves folder follows live pointers, explicit WINMAC_DATA_DIR, winmac.toml data_dir and prefix fallback.
        let envBase = ["WINEPREFIX": prefix.path, "WINMAC_SUPPORT_DIR": prefix.path, "WINMAC_CONFIG": "/nonexistent"]
        precondition(SavesFolder.effective(environment: envBase, root: root)?.path == prefix.appendingPathComponent("Saves").path)
        try "/Volumes/Games/Live Saves\n".write(to: pointer, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: envBase, root: root)?.path == "/Volumes/Games/Live Saves")
        try FileManager.default.removeItem(at: pointer)
        precondition(SavesFolder.effective(environment: ["WINMAC_DATA_DIR": "Z:\\Volumes\\Games\\Explicit"], root: root)?.path == "/Volumes/Games/Explicit")
        precondition(SavesFolder.effective(environment: ["WINEPREFIX": prefix.path, "WINMAC_DATA_DIR": "C:\\saves"], root: root)?.path
                     == prefix.appendingPathComponent("drive_c/saves").path)
        let cfg = prefix.appendingPathComponent("winmac.toml")
        try "data_dir = '/Volumes/Games/From Toml'\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/Games/From Toml")
        try "data_dir = \"Z:\\\\Volumes\\\\Games\\\\Quoted\"\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/Games/Quoted")
        try "data_dir = '''Z:\\Volumes\\Store\\Saves'''\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/Store/Saves")
        try "data_dir = \"/Volumes/Caf\\u00e9/\\U0001F3AE/Saves\"\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/Café/🎮/Saves")
        try "data_dir = \"\"\"\n/Volumes/Multi\\\n  Line/Caf\\u00e9\"\"\"\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/MultiLine/Café")
        // CRLF TOML files with section headers, Unicode escapes and multiline strings decode identically.
        try "[paths]\r\ndata_dir = \"/Volumes/Caf\\u00e9/CRLF\"\r\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/Café/CRLF")
        try "[paths]\r\ndata_dir = '''\r\n/Volumes/CRLF/Literal'''\r\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/CRLF/Literal")
        try "[paths]\r\ndata_dir = \"\"\"\r\n/Volumes/CRLF/Multi\\\r\n  Line\"\"\"\r\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": cfg.path], root: root)?.path == "/Volumes/CRLF/MultiLine")
        // Relative WINMAC_CONFIG resolves against root rather than falling back to root/winmac.toml.
        let fakeRoot = prefix.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: fakeRoot, withIntermediateDirectories: true)
        try "data_dir = '/Volumes/Games/Relative'\n".write(to: prefix.appendingPathComponent("player.toml"), atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": "../player.toml"], root: fakeRoot)?.path == "/Volumes/Games/Relative")
        precondition(!SavesFolder.used(by: ["WINMAC_CONFIG": "../player.toml"], root: fakeRoot))
        // Wine Z: WINMAC_CONFIG resolves for Play, while benchmark mode matches benchmark.py's literal Path fallback.
        let wineCfg = "Z:" + cfg.path.replacingOccurrences(of: "/", with: "\\")
        try "[paths]\ndata_dir = '/Volumes/Games/WineCfg'\n".write(to: cfg, atomically: true, encoding: .utf8)
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": wineCfg, "WINMAC_SUPPORT_DIR": prefix.path], root: fakeRoot)?.path
                     == "/Volumes/Games/WineCfg")
        precondition(SavesFolder.effective(environment: ["WINMAC_CONFIG": wineCfg, "WINMAC_SUPPORT_DIR": prefix.path], root: fakeRoot, includePrefixFallback: false)?.path
                     == prefix.appendingPathComponent("Saves").path)
        // Default prefix follows WINMAC_WINE_ARM64=1 (and crossarch/fex selection) or an explicit arm64 WINE binary.
        let fakeArm64Wine = fakeRoot.appendingPathComponent("target/wine-arm64/bin/wine")
        try FileManager.default.createDirectory(at: fakeArm64Wine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fakeArm64Wine.path, withDestinationPath: "/usr/bin/true")
        let arm64Cross = fakeRoot.appendingPathComponent("target/wineprefix-arm64-play-crossarch")
        let arm64Default = fakeRoot.appendingPathComponent("target/wineprefix-arm64-play")
        try FileManager.default.createDirectory(at: arm64Default, withIntermediateDirectories: true)
        precondition(SavesFolder.effective(environment: ["WINMAC_WINE_ARM64": "1", "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Default.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        precondition(SavesFolder.effective(environment: ["WINE": fakeArm64Wine.path, "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Default.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        precondition(SavesFolder.effective(environment: ["WINMAC_WINE_ARM64": "1", "WINMAC_DATA_DIR": "C:\\saves"], root: fakeRoot)?.path
                     == arm64Default.appendingPathComponent("drive_c/saves").path)
        try FileManager.default.createDirectory(at: arm64Cross, withIntermediateDirectories: true)
        precondition(SavesFolder.effective(environment: ["WINMAC_WINE_ARM64": "1", "WINMAC_ARM64_TRANSLATOR": "crossarch", "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Cross.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        precondition(SavesFolder.effective(environment: ["WINMAC_WINE_ARM64": "1", "WINMAC_ARM64_TRANSLATOR": "fex", "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Default.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        let crossDll = fakeRoot.appendingPathComponent("target/wine-arm64/lib/wine/aarch64-windows/libcrossarchitecture.dll")
        try FileManager.default.createDirectory(at: crossDll.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: crossDll)
        precondition(SavesFolder.effective(environment: ["WINMAC_WINE_ARM64": "1", "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Cross.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        precondition(SavesFolder.effective(environment: ["WINE": fakeArm64Wine.path, "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot)?.path
                     == arm64Cross.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        // Benchmarks snapshot from the shared-saves pointer even when WINMAC_SAVES_FOLDER=0.
        precondition(SavesFolder.effective(environment: ["WINEPREFIX": prefix.path, "WINMAC_SUPPORT_DIR": prefix.path, "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: fakeRoot, includePrefixFallback: false)?.path
                     == prefix.appendingPathComponent("Saves").path)
        precondition(SavesFolder.effective(environment: ["WINEPREFIX": prefix.path, "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "/nonexistent"], root: root)?.path
                     == prefix.appendingPathComponent("drive_c/users/crossover/AppData/Local/winmac/data").path)
        print("Binding editor tests passed")
    }
}
