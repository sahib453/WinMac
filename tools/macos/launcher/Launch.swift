import Foundation

struct Option: Identifiable {
    let id: String
    let name: String
    let choices: [(String, String)]
    let hint: String
    var defaultLabel: String {
        switch id {
        case "WINMAC_CONSOLE": "Series S (default)"
        case "WINMAC_METAL_ASPECT_16_9": "Fit 16:9 (default)"
        case "WINMAC_UPSCALER_MODE": "Balanced (58%)"
        case "WINMAC_FIDELITYFX_METALFX": "FSR 4 Lite (default)"
        case "WINMAC_OUTPUT": "Game default"
        case "RAYS": "Automatic"
        case "WINMAC_PREWARM": "Automatic (default)"
        case "WINMAC_KEYMAP": "PC (default)"
        case "WINMAC_KEYS": "On (default)"
        default: "Default"
        }
    }
    init(_ key: String, _ name: String, _ values: String = "1:On|0:Off", _ hint: String = "") {
        id = ["RAYS", "RAYS_PLUS"].contains(key) ? key : "WINMAC_" + key
        self.name = name
        self.hint = hint
        choices = values.components(separatedBy: "|").map {
            let parts = $0.components(separatedBy: ":")
            return (parts[0], parts.last!)
        }
    }
}

let quick = [
    Option("CONSOLE", "Console profile", "series-x:Series X (not tested)", "Series X needs more memory and GPU power."),
    Option("OUTPUT", "Output size", "1280x720:1280 × 720|1664x936:1664 × 936|1920x1080:1920 × 1080|2560x1440:2560 × 1440|3840x2160:3840 × 2160", "Series S normally outputs 1920 × 1080."),
    Option("RAYS", "Lighting", "0:No rays (fill)|1:Hardware rays|compute:Compute rays|hybrid:Hybrid (experimental)")
]
let renderQuality = Option("UPSCALER_MODE", "Render quality",
    "quality:Quality|" + (59...66).map { "\($0)%" }.joined(separator: "|"),
    "Balanced (58%) is the default. Quality uses the game’s original render size.")
// The "fsr4-" values are the launcher's own: the game gets the temporal path with WINMAC_FSR4 and WINMAC_FSR4_MODE
// (tools/macos/fsr4). Unset is FSR 4 Lite. Where the optional FSR 4 bridge is not installed, MetalFX temporal upscales.
let upscaler = Option("FIDELITYFX_METALFX", "Upscaler",
    "fsr4-lite-pixfix:FSR 4 Lite + pixel fix|fsr4-full:FSR 4.1.1 full model|fsr4-full-exact:FSR 4.1.1 full, exact math|fsr4-full-lossy:FSR 4.1.1 full, lossy|temporal:MetalFX temporal|spatial:MetalFX spatial|bilinear:Bilinear|0:Game",
    "FSR 4 needs its optional component (System → FSR 4 upscaler → Install) and 1920 × 1080 output. Without the bridge, MetalFX temporal upscales. The full models cost more GPU time than Lite.")
let display = [
    renderQuality,
    upscaler,
    Option("METALFX_FG", "Frame generation", "1:On|0:Off", "Requires macOS 26 and MetalFX temporal."),
    Option("METALFX_FG_CLEAN", "Motion clean-up"),
    Option("FULLSCREEN", "Fullscreen", "1:On|0:Off", "Borderless over the whole display WinMac is on. Use this instead of the green window button."),
    Option("METAL_ASPECT_16_9", "Aspect ratio", "0:Stretch to fill", "Fit keeps the picture in proportion with black bars where needed. Stretch fills the window or fullscreen display."),
    Option("METAL_PRESENT_FILTER", "Scaling filter", "nearest:Nearest|linear:Linear|metalfx:MetalFX"),
    Option("METAL_RETINA", "Retina resolution", "1:On|0:Off", "Try Off if the window stays black."),
    Option("PREWARM", "Shader cache", "1:Rescan before launch|only:Prepare only|0:Off",
           "Prepare shaders before play when needed. Metal builds pipelines during gameplay."),
    Option("METAL_FPS_OVERLAY", "Frame rate and pipeline progress"),
    Option("METAL_HUD_SCALE", "Counter size", "1|2|3|4|5|6"),
    Option("SETTINGS_MENU", "In-game settings (F10)")
]
func percentages(_ low: Int) -> String {
    stride(from: low, through: 150, by: 10).map { "\(Double($0)/100):\($0)%" }.joined(separator: "|")
}
let world = [
    Option("CROWD_DENSITY", "Crowds", percentages(0)),
    Option("TRAFFIC_DENSITY", "Traffic", percentages(0)),
    Option("DRAW_SCALE", "Draw distance", percentages(20))
]
let inputOptions = [
    Option("KEYMAP", "Control layout", "pc:PC|xbox:Xbox (pre-PR #21)|legacy:Legacy",
           "Xbox restores the original controls and icons. Change layouts before launching."),
    Option("KEYS", "Press Enter on startup", ":Off", "By default, presses Enter after 20, 30 and 40 seconds."),
    Option("PROMPTS", "Button prompts", "keyboard:Keyboard|xbox:Xbox|playstation:PlayStation|nintendo:Nintendo",
           "Default uses keyboard prompts on PC and Xbox on Legacy. Custom icons require a supported game build. Keyboard icons use the PC layout."),
    Option("HOST_PADS", "Game controllers", "1:On|0:Off", "Pair a DualSense, Xbox or other SDL-compatible controller with macOS before play."),
    Option("ONE_PAD", "Combine keyboard and controllers", "1:On|0:Off", "On by default. Turn off to expose separate controllers."),
    Option("MOUSE_PAD", "Mouse look"),
    Option("MOUSE_SENS", "Mouse speed", "0.5|0.75|1|1.25|1.5|1.75|2|2.5|3"),
    Option("MOUSE_DEADZONE", "Mouse dead zone", "0|0.05|0.1|0.15|0.2|0.25|0.3"),
    Option("STEER_RAMP", "Gradual steering"),
    Option("STICK_DEADZONE", "Stick dead zone", "0|0.05|0.1|0.15|0.2|0.25|0.3"),
    Option("PAD_RUMBLE", "Controller vibration")
]
let memoryOptions = [
    Option("SET", "Memory preset", "16gb:16 GB Mac", "Use the 16 GB preset on Macs with 16 GB of memory."),
    Option("METAL_TEX_MIP_DROP", "Texture levels to skip", "0|1|2|3", "Higher values save memory and soften textures."),
    Option("METAL_BUDGET_GB", "Metal budget (GB)", (4...48).map(String.init).joined(separator: "|")),
    Option("METAL_GOVERNOR", "Release unused textures"),
    Option("METAL_NO_APP_NAP", "Prevent App Nap"),
    Option("METAL_NO_CACHE", "Bypass shader cache"),
    Option("DIAGNOSTICS", "Build with diagnostics")
]
let compute = [Option("COMPUTE_PACK", "Bundled compute helpers"), Option("BVH_BRANCH", "Traversal mode", "2:Previous|3:Standard|4:Experimental")]
let hybrid = [Option("RAYS_PLUS", "Load all replacements")]
let allOptions = quick + display + world + inputOptions + memoryOptions + compute + hybrid

struct Settings: Codable {
    var exe = ""
    var folder = ""
    var profile = ""
    var keepLog = false
    var values: [String: String] = [:]
    var extra: [String: String] = [:]

    // The switch could previously be saved as a custom Advanced override.
    mutating func migrateAspectRatio() {
        let key = "WINMAC_METAL_ASPECT_16_9"
        if let old = extra.removeValue(forKey: key), values[key] == nil, old == "0" {
            values[key] = old
        }
    }

    static func validCustomKey(_ name: String) -> Bool {
        name.range(of: #"^WINMAC_[A-Z0-9_]+$"#, options: .regularExpression) != nil && !name.contains("\n")
    }

    func supportsOutput(_ size: String) -> Bool {
        values["WINMAC_CONSOLE"] == "series-x" || !["2560x1440", "3840x2160"].contains(size)
    }

    var hardwareRays: Bool { values["RAYS"] == "1" }

    /// The Upscaler menu says what will run: without the optional FSR 4 component, MetalFX temporal upscales
    /// whatever FSR 4 choice is saved, so the default is named for it and the FSR 4 choices cannot be picked.
    func upscalerDefault(fsrInstalled: Bool) -> String {
        fsrInstalled ? upscaler.defaultLabel : "MetalFX temporal (default)"
    }

    func upscalerLabel(_ value: String, _ label: String, fsrInstalled: Bool) -> String {
        !fsrInstalled && value.hasPrefix("fsr4-") ? label + " (not installed)" : label
    }

    func upscalerHint(fsrInstalled: Bool) -> String {
        if fsrInstalled { return upscaler.hint }
        let saved = values[upscaler.id]?.hasPrefix("fsr4-") == true
        return (saved ? "FSR 4 is not installed, so MetalFX temporal upscales instead of this choice. " : "MetalFX temporal upscales. ")
            + "To use FSR 4, which keeps thin details steady in motion, install it on System → FSR 4 upscaler."
    }

    /// The FSR 4 model asked for (a `WINMAC_FSR4_MODE`), or nil for another upscaler. Unset is FSR 4 Lite.
    var fsrMode: String? {
        let choice = values[upscaler.id] ?? "fsr4-lite"
        return choice.hasPrefix("fsr4-") ? String(choice.dropFirst(5)) : nil
    }

    var lightingHint: String {
        switch values["RAYS"] {
        case "0": "Usually fastest overall. Even fill lighting without ray tracing."
        case "1": "Usually the fastest ray tracing on supported Macs. Uses Metal ray queries."
        case "compute": "Slower ray tracing without hardware ray queries. Try 1280 × 720 for better performance."
        case "hybrid": "Experimental. Combines hardware and compute rays and runs both builders."
        default: "Normally uses fill lighting. Choose No rays for speed or Hardware rays for fast ray tracing."
        }
    }

    // Let rays.sh discover the full pack even when a saved override or a parent
    // shell specifies a partial list, an external folder or disabled tracing.
    var ignoredOverrides: [String] {
        hardwareRays ? ["WINMAC_SHADER_REPLACE", "WINMAC_SHADER_REPLACE_DIR", "WINMAC_METAL_RT",
                        "WINMAC_RAY_SKIP", "WINMAC_AMBIENT", "WINMAC_ALPHA_LIGHT"] : []
    }

    /// MetalFX frame generation needs macOS 26. A variable so that the launcher test covers both cases on any Mac.
    static var frameGeneration = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        .init(majorVersion: 26, minorVersion: 0, patchVersion: 0))

    var xboxLayout: Bool { values["WINMAC_KEYMAP"] == "xbox" }

    var active: [Option] {
        var options = quick + display + world + inputOptions + memoryOptions
        if xboxLayout {
            options.removeAll { ["WINMAC_PROMPTS", "WINMAC_ONE_PAD"].contains($0.id) }
        }
        switch values["RAYS"] {
        case "compute": options += compute
        case "hybrid": options += hybrid
        default: break
        }
        if !Self.frameGeneration
            || (fsrMode == nil && values[upscaler.id] != "temporal") {
            options.removeAll { $0.id.hasPrefix("WINMAC_METALFX_FG") }
        }
        if values["WINMAC_METALFX_FG"] == "0" { options.removeAll { $0.id == "WINMAC_METALFX_FG_CLEAN" } }
        return options
    }

    /// The centre of the display the launcher's window is on, as a Wine desktop point "x,y" (the main display's top
    /// left at 0,0, y down, in points). Set by the app; nil in the launcher test.
    static var launcherDisplayPoint: () -> String? = { nil }

    var environment: [String: String] {
        let keys = Set(active.map(\.id))
        var result = values.filter { keys.contains($0.key) }
        // Fullscreen covers the display WinMac.app is on, not the main one.
        if result["WINMAC_FULLSCREEN"] == "1", let point = Self.launcherDisplayPoint() {
            result["WINMAC_FULLSCREEN_AT"] = point
        }
        if !profile.isEmpty { result["WINMAC_TITLE_PROFILE"] = profile }
        if !folder.isEmpty { result["WINMAC_GAME_DIR"] = "Z:" + folder.replacingOccurrences(of: "/", with: "\\") }
        if keepLog { result["WINMAC_METAL_HITCH_MS"] = "100" }
        result.merge(extra.filter { $0.key == "WINEMSYNC" || Self.validCustomKey($0.key) }) { _, new in new }
        // FSR 4 takes MetalFX temporal's place on the same inputs, and frame generation works from them as before.
        if let mode = fsrMode {
            result[upscaler.id] = "temporal"
            result["WINMAC_FSR4"] = "412"
            result["WINMAC_FSR4_MODE"] = mode
        }
        if xboxLayout {
            result["WINMAC_PROMPTS"] = "xbox"
            result["WINMAC_ONE_PAD"] = "0"
        }
        result["WINMAC_GPU"] = "metal"
        if hardwareRays {
            result["RAYS_PLUS"] = "1"
            for key in ignoredOverrides { result.removeValue(forKey: key) }
        }
        return result
    }

    var arguments: [String] { ["tools/macos/repro-native.sh", exe] }

    var command: String {
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let unset = ignoredOverrides.isEmpty ? [] : ["env"] + ignoredOverrides.flatMap { ["-u", $0] }
        return (unset + environment.sorted { $0.key < $1.key }.map { $0.key + "=" + quote($0.value) }
            + arguments.map(quote)).joined(separator: " ")
    }

    func problem(root: URL) -> String? {
        let fm = FileManager.default
        let base = root.resolvingSymlinksInPath().path.lowercased()
        for file in [exe, folder, profile] where !file.isEmpty {
            let path = URL(fileURLWithPath: file).resolvingSymlinksInPath().path.lowercased()
            if path == base || path.hasPrefix(base + "/") { return "Keep game files and profiles outside the WinMac folder." }
            var dir: ObjCBool = false
            if !fm.fileExists(atPath: file, isDirectory: &dir) || !fm.isReadableFile(atPath: file) || dir.boolValue != (file == folder) {
                return "Choose a readable path for \(file)."
            }
        }
        if !fm.isExecutableFile(atPath: root.appendingPathComponent(arguments[0]).path) {
            return "Keep WinMac.app in the main WinMac folder next to setup.sh."
        }
        if exe.isEmpty || !exe.lowercased().hasSuffix(".exe") { return "Choose your game’s .exe file." }
        if folder.isEmpty { return "Choose your game folder." }
        return nil
    }

    func process(root: URL, prepareRecent: Bool = false) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = root.appendingPathComponent(arguments[0])
        p.arguments = Array(arguments.dropFirst())
        var base = Self.baseEnvironment
        for key in ignoredOverrides { base.removeValue(forKey: key) }
        var launch = base.merging(environment) { _, new in new }
        if prepareRecent { launch["WINMAC_PREWARM"] = "recent" }
        p.environment = launch
        return p
    }

    static var baseEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.cargo/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        return env
    }

    /// Where tools/macos/fsr4/install.sh puts the FSR 4 runtime.
    static let fsrRuntime = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/fsr4-native-macos")

    /// Whether the optional FSR 4 upscaler is ready: its bridge in the checkout and its runtime folder.
    static func fsrInstalled(root: URL, runtime: URL = fsrRuntime) -> Bool {
        let fm = FileManager.default
        // A bridge older than its sources is refused by repro-native.sh, so it does not count as installed.
        let dll = root.appendingPathComponent("target/metal-fsr4/x86_64-windows/winmac_metal.dll")
        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        if let built = modified(dll) {
            for source in ["tools/macos/metal-bridge.sh", "tools/macos/fsr4/build.sh"] {
                if let changed = modified(root.appendingPathComponent(source)), changed > built { return false }
            }
        }
        return fm.fileExists(atPath: dll.path)
            && fm.fileExists(atPath: root.appendingPathComponent("target/metal-fsr4/x86_64-unix/winmac_metal.so").path)
            && fm.fileExists(atPath: runtime.appendingPathComponent("build/fsr412_native_1080").path)
    }

    /// The optional FSR 4 install (System page): downloads the port's release, compiles its graphs, builds its bridge.
    static func fsrProcess(root: URL) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [root.appendingPathComponent("tools/macos/fsr4/install.sh").path]
        var env = baseEnvironment
        env.removeValue(forKey: "WINMAC_FSR4_ROOT")
        p.environment = env
        return p
    }

    static func setupProcess(root: URL, dmg: URL?) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [root.appendingPathComponent("setup.sh").path]
        var env = baseEnvironment
        env["WINMAC_SKIP_LAUNCHER_BUILD"] = "1"
        if let dmg { env["GPTK_DMG"] = dmg.path }
        p.environment = env
        return p
    }
}
