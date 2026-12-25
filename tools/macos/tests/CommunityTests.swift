// swiftc tools/macos/launcher/{Launch,CommunityModel}.swift tools/macos/tests/CommunityTests.swift -o target/test-community && target/test-community
import Foundation

@main
struct CommunityTests {
    static func fileTests() throws {
        let frameGeneration = Settings.frameGeneration
        Settings.frameGeneration = true
        defer { Settings.frameGeneration = frameGeneration }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("graphics.json")
        let suite = "winmac.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = try LaunchProfile()
        let output = "WINMAC_OUTPUT"
        let fg = "WINMAC_METALFX_FG"
        var local = Settings(exe: "/private/game.exe", folder: "/private", profile: "/private/game.toml", keepLog: true)
        local.values = [wineRuntime.id: "arm64-fex", "WINMAC_KEYMAP": "xbox", "WINMAC_MOUSE_SENS": "2",
                        "WINMAC_DUALSENSE": "1", "WINMAC_SETTINGS_MENU": "0", "WINMAC_PRIVATE": "secret", fg: "0"]
        local.extra = ["WINMAC_WINE_PATH": "/private/wine", "WINMAC_HOTKEY": "F2", "WINMAC_SECRET": "secret"]
        let original = try JSONEncoder().encode(local)
        defaults.set(original, forKey: profile.key)
        var source = Settings()
        source.values = [output: "1728x1080", upscaler.id: "fsr4-full", "RAYS": "compute", renderQuality.id: "55%"]
        var expected = local
        expected.values[fg] = nil
        expected.values.merge(source.values) { _, v in v }
        try ConfigFile.export(expected, to: file)
        let data = try Data(contentsOf: file)
        try ConfigFile.export(source, to: file)
        let clean = try Data(contentsOf: file)
        precondition(data == clean, "private settings leaked")
        let doc = try ConfigFile.read(file)
        func preview(_ doc: ConfigFile, fsr: Bool = true, grid: Bool = true) throws -> ConfigFile.Preview {
            try doc.preview(local, fsrInstalled: fsr, reducedGrid: grid)
        }
        let plan = try preview(doc)
        precondition(Set(plan.changes.map(\.id)) == Set(source.values.keys).union([fg]))
        // Cancelling discards this value. Opening a file and computing the diff have no side effects.
        precondition(defaults.data(forKey: profile.key) == original)
        func fails(_ block: () throws -> Void) {
            do { try block(); preconditionFailure("unexpected success") } catch {}
        }
        fails { _ = try preview(doc, fsr: false) }
        func parse(_ json: String) throws -> ConfigFile {
            try Data(json.utf8).write(to: file)
            return try ConfigFile.read(file)
        }
        func patch(_ values: String) throws -> ConfigFile {
            try parse(#"{"version":1,"values":{\#(values)}}"#)
        }
        // Disabled choices can still have old values in Settings, but cannot be set by a file.
        var dormant = local
        dormant.values["WINMAC_METALFX_FG_CLEAN"] = "1"
        dormant.values[upscaler.id] = "fsr4-lite"
        try ConfigFile.export(dormant, to: file)
        let active = try preview(ConfigFile.read(file))
        precondition(active.changes.isEmpty)
        for bad in [String(repeating: " ", count: 65536) + #"{"version":1,"values":{}}"#,
                    #"{"version":1,"version":1,"values":{}}"#, #"{"version":1,"values":{},}"#,
                    #"{"version":1.0000000000000000000001,"values":{}}"#, "{", "[]", "{}", #"{"version":1}"#, #"{"values":{}}"#, #"{"version":2,"values":{}}"#,
                    #"{"version":true,"values":{}}"#, #"{"version":1,"values":{},"exe":"x"}"#] {
            fails { _ = try parse(bad) }
        }
        for key in ConfigMapping.personal.union(ConfigMapping.machine).union(local.extra.keys)
            .union(["WINMAC_PRIVATE", "WINMAC_DIAGNOSTICS", "WINMAC_SETTINGS_MENU", "extra", "folder", "profile", "keepLog"]) {
            fails { _ = try patch("\"RAYS\":\"0\",\"\(key)\":null") }
        }
        for bad in [#""WINMAC_FIDELITYFX_METALFX":"fsr4-lite""#, #""RAYS":"0","RAYS":"1""#,
                    #""RAYS":"$(touch malicious)""#, #""RAYS":1"#, #""WINMAC_OUTPUT":"4000x1""#,
                    #""WINMAC_OUTPUT":"3840x2160""#, #""WINMAC_METALFX_FG_CLEAN":"1""#,
                    #""WINMAC_FIDELITYFX_METALFX":"fsr4-full-rg""#] {
            fails { _ = try preview(patch(bad), grid: false) }
        }
        let partial = try preview(patch(#""WINMAC_OUTPUT":"1280x720""#))
        precondition(partial.changes.map(\.id) == [output] && partial.settings.values[fg] == "0")
        var newer = local
        newer.folder = "/new/location"
        newer.extra["WINMAC_PRIVATE"] = "new"
        let checked = try plan.confirmed(newer, fsrInstalled: true, reducedGrid: true)
        precondition(checked.settings.folder == newer.folder && checked.settings.extra == newer.extra)
        newer.values[output] = "1280x720"
        fails { _ = try plan.confirmed(newer, fsrInstalled: true, reducedGrid: true) }
        fails { _ = try plan.confirmed(local, fsrInstalled: false, reducedGrid: false) }
        // Simulate a preference flush failure after setting the value.
        fails { try plan.save(to: defaults, key: profile.key, flush: { false }) }
        precondition(defaults.data(forKey: profile.key) == original)
        try plan.save(to: defaults, key: profile.key)
        let restored = profile.restore(defaults.data(forKey: profile.key))
        precondition(restored.values == expected.values && restored.extra == local.extra)
        precondition(restored.exe == local.exe && restored.folder == local.folder && restored.profile == local.profile && restored.keepLog)
        try ConfigFile.export(restored, to: file)
        let roundTrip = try Data(contentsOf: file)
        precondition(roundTrip == data)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        fails { _ = try ConfigFile.read(file) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        fails { try ConfigFile.export(local, to: file) }
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == data)
        print("Configuration file tests passed")
    }

    static func main() throws {
        try fileTests()
        // The built-in sets mirror tools/community/seed.sql: ids unique, every switch shareable and shell-safe.
        precondition(!builtinConfigs.isEmpty, "built-in configs are missing")
        precondition(Set(builtinConfigs.map(\.id)).count == builtinConfigs.count, "duplicate config id")
        for config in builtinConfigs {
            precondition(!config.name.isEmpty, "\(config.id) has no name")
            precondition(config.switches.count > 3, "\(config.id) lost its switches")
            for (key, value) in config.switches {
                precondition(SwitchLine.validKey(key), "\(config.id) has an invalid key \(key)")
                precondition(SwitchLine.safeValue(value), "\(config.id) has an unsafe value for \(key)")
                precondition(!ConfigMapping.personal.contains(key), "\(config.id) carries the player's control \(key)")
            }
            precondition(!config.line.contains(where: \.isNewline), "\(config.id) line is not one line")
        }

        // The line round-trips, and pasted text with export, double quotes and a script path still reads.
        let sample = ["RAYS": "1", "WINMAC_OUTPUT": "1920x1080", "WINMAC_UPSCALER_MODE": "55%", "WINMAC_KEYS": ""]
        precondition(SwitchLine.format(sample) == "RAYS='1' WINMAC_KEYS='' WINMAC_OUTPUT='1920x1080' WINMAC_UPSCALER_MODE='55%'")
        precondition(SwitchLine.parse(SwitchLine.format(sample)) == sample, "line does not round-trip")
        let pasted = SwitchLine.parse("export RAYS=1 \\\n WINMAC_OUTPUT=\"1280x720\"; FOO=bar tools/macos/repro-native.sh game.exe")
        precondition(pasted == ["RAYS": "1", "WINMAC_OUTPUT": "1280x720"], "pasted line: \(pasted)")
        precondition(!SwitchLine.safeValue("$(id)") && !SwitchLine.safeValue("a b") && !SwitchLine.safeValue("x'y"))
        precondition(SwitchLine.safeValue("0.5") && SwitchLine.safeValue("55%") && SwitchLine.safeValue("1920x1080"))

        // GPU families follow Apple's: M1 = 7, M2 = 8, M3/M4 = 9, M5 = 10.
        precondition(MacHardware.family(of: "M1 Max") == 7 && MacHardware.family(of: "M2") == 8)
        precondition(MacHardware.family(of: "M3 Pro") == 9 && MacHardware.family(of: "M4") == 9)
        precondition(MacHardware.family(of: "M5 Pro") == 10 && MacHardware.family(of: "Intel") == nil)

        // Matching: the same chip first, then the family, then sets for any Mac.
        let m5 = builtinConfigs.first { $0.id == "c_m5prorays1" }!
        let m1 = builtinConfigs.first { $0.id == "c_m1max32bal" }!
        let any16 = builtinConfigs.first { $0.id == "c_16gb1080bl" }!
        precondition(m5.fits(family: 10, ram: 24) && !m5.fits(family: 9, ram: 24) && !m5.fits(family: 10, ram: 16))
        precondition(any16.fits(family: 8, ram: 16) && !any16.fits(family: 8, ram: 32))
        let onM5 = builtinConfigs.sorted { $0.matchScore(chip: "M5 Pro", family: 10, ram: 24) > $1.matchScore(chip: "M5 Pro", family: 10, ram: 24) }
        precondition(onM5.first?.id == "c_m5prorays1")
        let onM1 = builtinConfigs.sorted { $0.matchScore(chip: "M1 Max", family: 7, ram: 32) > $1.matchScore(chip: "M1 Max", family: 7, ram: 32) }
        precondition(onM1.first?.id == "c_m1max32bal")
        precondition(m1.matchScore(chip: "M2", family: 8, ram: 16) < any16.matchScore(chip: "M2", family: 8, ram: 16))

        // Applying the maintainer's set: FSR 4 Lite and Balanced are the launcher's defaults, so they stay unset.
        var mine = Settings()
        mine.exe = "/game.exe"
        mine.folder = "/games"
        mine.values["WINMAC_MOUSE_SENS"] = "2"
        mine.values["WINMAC_DEPTH_OF_FIELD"] = "0"
        mine.extra["WINMAC_SOMETHING_OLD"] = "1"
        let applied = ConfigMapping.apply(m5.switches, to: mine)
        precondition(applied.exe == "/game.exe" && applied.folder == "/games", "the game must stay")
        precondition(applied.values["WINMAC_MOUSE_SENS"] == "2", "the player's controls must stay")
        precondition(applied.values["WINMAC_DEPTH_OF_FIELD"] == nil && applied.extra["WINMAC_SOMETHING_OLD"] == nil,
                     "the old launch options must go")
        precondition(applied.values["RAYS"] == "1" && applied.values["WINMAC_OUTPUT"] == "1920x1080")
        precondition(applied.values[upscaler.id] == nil && applied.values[renderQuality.id] == nil, "defaults stay unset")
        precondition(applied.extra.isEmpty, "unexpected custom switches: \(applied.extra)")
        let env = applied.environment
        precondition(env["WINMAC_FSR4"] == "412" && env["WINMAC_FSR4_MODE"] == "lite" && env[upscaler.id] == "temporal")

        // FSR 4 off becomes MetalFX temporal; unknown switches become Advanced overrides; controls are ignored.
        let off = ConfigMapping.apply(any16.switches.merging(["WINMAC_PROMPTS": "xbox"]) { $1 }, to: Settings())
        precondition(off.values[upscaler.id] == "temporal" && off.environment["WINMAC_FSR4"] == nil)
        precondition(off.values["WINMAC_SET"] == "16gb" && off.extra["WINMAC_SHADOW_26"] == "1")
        precondition(off.values["WINMAC_PROMPTS"] == nil, "a shared config must not change controls")
        let full = ConfigMapping.apply(["WINMAC_FSR4": "1", "WINMAC_FSR4_MODE": "full"], to: Settings())
        precondition(full.values[upscaler.id] == "fsr4-full")

        // Sharing the current options leaves out the game folder, the controls and what the launcher adds itself.
        var current = applied
        current.profile = "x"
        current.keepLog = true
        current.extra["WINMAC_SHADERS_DIR"] = "/Users/me/shaders"
        let shared = ConfigMapping.switches(from: current)
        for key in ["WINMAC_GAME_DIR", "WINMAC_TITLE_PROFILE", "WINMAC_METAL_HITCH_MS", "WINMAC_GPU", "RAYS_PLUS",
                    "WINMAC_SHADERS_DIR", "WINMAC_MOUSE_SENS"] {
            precondition(shared[key] == nil, "\(key) must not be shared")
        }
        precondition(shared["RAYS"] == "1" && shared["WINMAC_OUTPUT"] == "1920x1080" && shared["WINMAC_FSR4"] == "412")
        // ...and applying what was shared gives the same launch options back.
        let again = ConfigMapping.apply(shared, to: mine)
        precondition(again.values.filter { $0.key != "WINMAC_MOUSE_SENS" } == applied.values.filter { $0.key != "WINMAC_MOUSE_SENS" })

        // Saved configs: several, one backup at a time, restored as saved.
        let suite = "winmac.community.tests.\(getpid())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SavedConfigs(defaults: defaults)
        store.add(SavedConfig(name: "Mine", from: applied))
        store.add(SavedConfig(name: "Before A", from: mine, backup: true))
        store.add(SavedConfig(name: "Before B", from: mine, backup: true))
        store.add(SavedConfig(name: "Imported", switches: any16.switches))
        let reloaded = SavedConfigs(defaults: defaults)
        precondition(reloaded.items.map(\.name) == ["Imported", "Before B", "Mine"], "\(reloaded.items.map(\.name))")
        precondition(reloaded.items[2].apply(to: mine).values == applied.values)
        precondition(reloaded.items[0].switches["WINMAC_SET"] == "16gb")
        reloaded.remove(reloaded.items[1].id)
        precondition(SavedConfigs(defaults: defaults).items.count == 2)

        // The server's JSON decodes, with optional fields missing.
        let json = #"{"id":"c_abcdefghij","name":"x","hardware":{"chip":null,"ramGB":16},"switches":{"RAYS":"0"},"createdAt":"2026-12-19T10:00:00.000Z"}"#
        let decoded = try! JSONDecoder().decode(CommunityConfig.self, from: Data(json.utf8))
        precondition(decoded.chipTag == "All Macs" && decoded.ramTag == "16 GB" && decoded.prefers == 0)
        precondition(decoded.isNew(now: decoded.created!.addingTimeInterval(86400)))
        precondition(!decoded.isNew(now: decoded.created!.addingTimeInterval(5 * 86400)))

        print("Community tests passed")
    }
}
