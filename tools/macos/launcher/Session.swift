// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import SwiftUI
import UniformTypeIdentifiers

let root = Bundle.main.bundleURL.deletingLastPathComponent()
let fm = FileManager.default
let logs = root.appendingPathComponent("bench-logs")
let shaderAdvice = """
WinMac translates shaders from the game’s shader pack before play, pre-warming Metal IR and standalone compute pipelines. The first scan can take a few minutes; later starts skip it when the pack and settings match.

To avoid in-game pipeline stutters altogether, use Settings → Speed and memory → Prepare all (or select All pipelines before launch) to prebuild the full Metal pipeline archive outside the game.
"""

@MainActor
final class Session: ObservableObject {
    private let defaults: UserDefaults
    let profile: LaunchProfile
    @Published var settings: Settings {
        didSet {
            defaults.set(try? JSONEncoder().encode(settings), forKey: profile.key)
            let environmentProfile = ProcessInfo.processInfo.environment["WINMAC_SET"]
            if !profile.isolated, environmentProfile?.isEmpty != false,
               oldValue.values["WINMAC_SET"] != settings.values["WINMAC_SET"] {
                Self.writeLauncherProfile(settings.values["WINMAC_SET"] ?? "default")
            }
        }
    }
    @Published var running = false
    @Published var settingUp = false
    @Published var dmg: URL?
    @Published var arm64Dmg: URL?
    @Published var arm64Loader: URL?
    @Published var arm64Profile: URL?
    @Published var status = "Idle"
    @Published var output = ""
    @Published var error: String?
    @Published var preflightWarning: String?
    @Published var log: URL?
    private var task: Process?
    private var temporary = false
    private var timer: Timer?
    private var pendingPrewarmMode: String?
    private var pendingAirBenchmark = false
    @Published private(set) var airBenchmarkRunning = false
    private var airBenchmarkStopped = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        do {
            profile = try LaunchProfile(path: ProcessInfo.processInfo.environment["WM_LAUNCHER_PRESET"])
        } catch {
            FileHandle.standardError.write(Data("Cannot open launcher preset. Check its path and settings.\n".utf8))
            exit(EXIT_FAILURE)
        }
        var restored = profile.restore(defaults.data(forKey: profile.key))
        let processProfile = ProcessInfo.processInfo.environment["WINMAC_SET"]
        if !profile.isolated && (processProfile == nil || processProfile?.isEmpty == true) {
            if let saved = Self.readLauncherProfile() {
                restored.values["WINMAC_SET"] = saved == "default" ? nil : saved
            } else if let saved = restored.values["WINMAC_SET"] {
                Self.writeLauncherProfile(saved)
            } else if restored.values["WINMAC_SET"] == nil,
                      let suggested = Settings.suggestedSet(chip: MacHardware.chipName, model: MacHardware.model,
                                                            ramGB: MacHardware.ramGB) {
                restored.values["WINMAC_SET"] = suggested
                Self.writeLauncherProfile(suggested)
            }
        }
        settings = restored
        // Bring the Wine prefixes' saves and controls into the saves folder before the Controls page reads them.
        if savesShared { SavesFolder.run(root: root, ["prepare"], environment: launchEnvironment) }
        savesFolder = SavesFolder.current(environment: launchEnvironment)
        readF10()
    }

    // MARK: Choices made in the game

    /// What is saved with F10 (settings.ini), without the entries at default.
    @Published private(set) var f10: [String: String] = [:]
    /// What `clearF10` took out, for Undo.
    @Published private(set) var f10Cleared: [String: String] = [:]

    /// Only the shared saves folder is looked at: elsewhere the app does not know which file the game reads.
    private var f10File: URL? { savesShared ? F10.file(in: savesFolder) : nil }

    func readF10() {
        let now = f10File.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(F10.read) ?? [:]
        if now != f10 { f10 = now }
    }

    /// Puts these choices back to default, so that the settings of the app count. Every other line of the file stays.
    func clearF10(_ list: [F10Win]) {
        let old = f10.filter { entry in list.contains { $0.key == entry.key } }
        if writeF10(old.mapValues { _ in "default" }) { f10Cleared.merge(old) { _, new in new } }
    }

    func undoF10() { if writeF10(f10Cleared) { f10Cleared = [:] } }
    func forgetF10() { f10Cleared = [:] }

    private func writeF10(_ values: [String: String]) -> Bool {
        // The game keeps its own copy of the choices while it runs.
        guard !running, let file = f10File?.resolvingSymlinksInPath() else { return false }
        do {
            try F10.setting(String(contentsOf: file, encoding: .utf8), values).write(to: file, atomically: true, encoding: .utf8)
        } catch {
            self.error = "The choices saved in the game could not be changed.\n\n" + error.localizedDescription
            return false
        }
        readF10()
        return true
    }

    /// The saved choices that the game takes in place of these settings.
    func f10Wins(over other: Settings? = nil) -> [F10Win] { F10.wins(f10, over: other ?? settings, in: .app) }

    @Published var savesFolder = SavesFolder.current()
    private var launchEnvironment: [String: String] { settings.process(root: root).environment ?? [:] }
    /// False when WINMAC_SAVES_FOLDER=0, WINMAC_DATA_DIR or data_dir in winmac.toml keep saves elsewhere.
    var savesShared: Bool { SavesFolder.used(by: launchEnvironment, root: root) }
    var savesDefault: Bool {
        savesFolder.resolvingSymlinksInPath() == SavesFolder.defaultFolder(environment: launchEnvironment).resolvingSymlinksInPath()
    }

    /// Copies the saves folder into one the player picks (tools/macos/saves-folder.sh set) and uses it from then on.
    func chooseSavesFolder() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Your saves, in-game settings and controls are copied here. The current folder is left as it is."
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        moveSaves(["set", url.path])
    }

    func resetSavesFolder() {
        guard !running else { return }
        moveSaves(["reset"])
    }

    private func moveSaves(_ arguments: [String]) {
        if let problem = SavesFolder.run(root: root, arguments, environment: launchEnvironment) {
            error = "Your saves stay where they were.\n\n" + problem
        }
        savesFolder = SavesFolder.current(environment: launchEnvironment)
        f10Cleared = [:]
        readF10()
    }

    var checks: [(String, Bool)] {
        let list = [
            ("WinMac source folder", "setup.sh"),
            ("Launch scripts", "tools/macos/repro-native.sh"),
            ("CrossOver Wine", "target/wine-cx/bin/wine"),
            ("Game Porting Toolkit components", "target/wine-cx/lib/external/D3DMetal.framework"),
            ("Native Metal bridge", "target/metal/x86_64-windows/winmac_metal.dll")
        ]
        return list.map { ($0.0, fm.fileExists(atPath: root.appendingPathComponent($0.1).path)) }
    }

    var arm64Installed: Bool { Settings.arm64Installed(root: root) }
    var arm64CrossArch: Bool { Settings.arm64CrossArchInstalled(root: root) }
    var arm64Outdated: Bool { Settings.arm64WineOutdated(root: root) }

    /// The engine under Rosetta, whichever Wine the settings name.
    var engineReady: Bool { !engineOutdated && !checks.contains { !$0.1 } }
    var needsSetup: Bool { settings.wineArm64 ? !arm64Installed : !engineReady }

    /// The ready-built engine, or nil for one built from source.
    var engine: EngineInfo? { EngineInfo.installed(root: root) }
    /// A ready-built engine belongs to one version of WinMac: an update of the app brings its own.
    var engineOutdated: Bool {
        guard let engine, let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return false }
        return engine.version != version
    }
    @Published var installingEngine = false
    @Published var benchmarking = false
    @Published var engineFailure: String?

    /// Plays a scene with the settings of the app (tools/macos/benchmark.py), which closes the game itself.
    func startBenchmark(scene: URL, name: String) {
        guard !running else { return }
        if let issue = settings.problem(root: root) { error = issue; return }
        if needsSetup { error = "Missing components. See Setup for what is left to do."; return }
        // Apple's Python comes with the command line tools; without them this path only offers to install them.
        let tools = Process()
        tools.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        tools.arguments = ["-p"]
        tools.standardOutput = FileHandle.nullDevice
        tools.standardError = FileHandle.nullDevice
        guard (try? tools.run()) != nil else { return }
        tools.waitUntilExit()
        guard tools.terminationStatus == 0 else {
            error = "Benchmarks need Apple’s command line tools, for the Python in them. Run xcode-select --install in Terminal, then try again."
            return
        }
        benchmarking = true
        benchmarkStopped = false
        run(settings.benchmarkProcess(root: root, scene: scene, name: name), setup: false)
        if !running { benchmarking = false }
    }

    /// The runner closes the game when it is asked to stop, as at the end of a scene.
    func stopBenchmark() {
        guard benchmarking else { return }
        benchmarkStopped = true
        task?.interrupt()
    }
    private(set) var benchmarkStopped = false

    /// Installs the ready-built engine (tools/macos/install-engine.sh). Its log is kept in bench-logs like setup's.
    func installEngine(dmg: URL?, replace: Bool) {
        guard !running else { return }
        engineFailure = nil
        installingEngine = true
        run(Settings.engineProcess(root: root, dmg: dmg, replace: replace), setup: true)
        if !running { installingEngine = false }
    }

    func choose(_ kind: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = kind == "folder"
        panel.canChooseFiles = !panel.canChooseDirectories
        if kind == "loader" {
            panel.allowedContentTypes = [.applicationBundle, .zip]
            panel.treatsFilePackagesAsDirectories = false
        } else if panel.canChooseFiles {
            let ext = kind == "arm64dmg" ? "dmg" : kind
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
        }
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        switch kind {
        case "dmg": dmg = url
        case "arm64dmg": arm64Dmg = url
        case "loader": arm64Loader = url
        case "provisionprofile": arm64Profile = url
        case "folder": settings.folder = url.path
        case "toml": settings.profile = url.path
        default:
            settings.exe = url.path
            settings.folder = url.deletingLastPathComponent().path
        }
    }

    func refresh() {
        guard let log, let file = try? FileHandle(forReadingFrom: log) else { return }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd() else { return }
        try? file.seek(toOffset: end > 12000 ? end - 12000 : 0)
        if let data = try? file.read(upToCount: 12000) {
            let tail = String(decoding: data, as: UTF8.self)
            if output != tail { output = tail }
        }
    }

    func cleanUp() {
        if temporary, !running, let log { try? fm.removeItem(at: log) }
    }

    func start(prepareRecent: Bool = false, prewarmMode: String? = nil) {
        guard !running else { return }
        cancelPreflightWarning()
        if let issue = settings.problem(root: root) { error = issue; return }
        if needsSetup { error = "Missing components. See Setup for what is left to do."; return }
        if !preflight(acceptLowSpace: false) {
            if preflightWarning != nil {
                pendingPrewarmMode = prewarmMode ?? (prepareRecent ? "recent" : nil)
            }
            return
        }
        run(settings.process(root: root, prepareRecent: prepareRecent, prewarmMode: prewarmMode), setup: false)
    }

    var effectiveSet: String? {
        Settings.resolvedSet(saved: settings.values["WINMAC_SET"],
                             environment: ProcessInfo.processInfo.environment["WINMAC_SET"])
    }

    var setIsEnvironmentLocked: Bool {
        guard let value = ProcessInfo.processInfo.environment["WINMAC_SET"] else { return false }
        return !value.isEmpty
    }

    func selectSet(_ value: String) {
        guard !running, !setIsEnvironmentLocked else { return }
        settings.values["WINMAC_SET"] = value.isEmpty ? nil : value
    }

    private static var launcherProfileFile: URL {
        SavesFolder.support().appendingPathComponent("launcher-profile")
    }

    private static func readLauncherProfile() -> String? {
        guard let value = try? String(contentsOf: launcherProfileFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              ["default", "16gb", "air-m5-16gb", "m4max-seriesx"].contains(value) else { return nil }
        return value
    }

    private static func writeLauncherProfile(_ value: String) {
        do {
            try fm.createDirectory(at: launcherProfileFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (value + "\n").write(to: launcherProfileFile, atomically: true, encoding: .utf8)
        } catch {
            FileHandle.standardError.write(Data("Could not save launcher profile: \(error.localizedDescription)\n".utf8))
        }
    }

    private func preflight(acceptLowSpace: Bool) -> Bool {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [root.appendingPathComponent("tools/macos/launcher/preflight.sh").path, "check"]
        p.currentDirectoryURL = root
        var environment = settings.process(root: root).environment ?? ProcessInfo.processInfo.environment
        environment["WINMAC_PREFLIGHT_ROOT"] = root.path
        environment["WINMAC_PREFLIGHT_GAME_DIR"] = settings.folder
        environment["WINMAC_PREFLIGHT_EXE"] = settings.exe
        p.environment = environment
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch {
            self.error = "Could not run the launcher preflight. Check that tools/macos/launcher/preflight.sh is present and executable.\n\n\(error.localizedDescription)"
            return false
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        if p.terminationStatus == 3 {
            if !acceptLowSpace { preflightWarning = output; return false }
            return true
        }
        guard p.terminationStatus == 0 else {
            error = output.isEmpty ? "Preflight failed (exit \(p.terminationStatus)). Check game_dir, cache_dir, data_dir and the Wine runtime." : output
            return false
        }
        return true
    }

    func continueAfterSpaceWarning() {
        let air = pendingAirBenchmark
        let mode = pendingPrewarmMode
        cancelPreflightWarning()
        guard !running else { return }
        if let issue = settings.problem(root: root) { error = issue; return }
        if needsSetup { error = "Missing components. See Setup for what is left to do."; return }
        if air {
            runAirBenchmark(acceptLowSpace: true)
            return
        }
        if preflight(acceptLowSpace: true) {
            run(settings.process(root: root, prewarmMode: mode), setup: false)
        }
    }

    func cancelPreflightWarning() {
        preflightWarning = nil
        pendingPrewarmMode = nil
        pendingAirBenchmark = false
    }

    func prewarmShaders() { start(prewarmMode: "only") }

    func pruneCache() {
        guard !running else { return }
        let p = actionProcess(["tools/macos/winmac.sh", "cache-prune", "--max-gib", "8"])
        p.environment?["WINMAC_CACHE_LOCK"] = "1"
        p.environment?["WINMAC_PREWARM"] = "0"
        run(p, setup: false)
    }

    func runAirBenchmark(acceptLowSpace: Bool = false) {
        guard !running else { return }
        cancelPreflightWarning()
        guard Settings.suggestedSet(chip: MacHardware.chipName, model: MacHardware.model,
                                    ramGB: MacHardware.ramGB) == "air-m5-16gb" else {
            error = "The Air M5 comparison must run on a real 16 GB MacBook Air with M5."
            return
        }
        guard !settings.exe.isEmpty else { error = "Choose the game's .exe before starting the Air M5 benchmark."; return }
        if !preflight(acceptLowSpace: acceptLowSpace) {
            pendingAirBenchmark = preflightWarning != nil
            return
        }
        let p = actionProcess(["tools/macos/bench-air-m5.sh", settings.exe, "930"])
        airBenchmarkStopped = false
        run(p, setup: false)
        airBenchmarkRunning = running
    }

    func stopAirBenchmark() {
        guard airBenchmarkRunning, let task, task.isRunning else { return }
        airBenchmarkStopped = true
        task.terminate()
    }

    func openUsefulFolder(_ folder: String) {
        let url: URL
        switch folder {
        case "saves": url = savesFolder
        case "logs": url = logs
        case "cache":
            let p = actionProcess(["tools/macos/launcher/preflight.sh", "path", "cache"])
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { errorMessage("Could not resolve cache_dir: \(error.localizedDescription)"); return }
            let value = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            p.waitUntilExit()
            guard p.terminationStatus == 0, !value.isEmpty else { errorMessage("Could not resolve cache_dir. Check WINMAC_CACHE_DIR or winmac.toml."); return }
            url = URL(fileURLWithPath: value)
        default: return
        }
        do { try fm.createDirectory(at: url, withIntermediateDirectories: true); NSWorkspace.shared.open(url) }
        catch { errorMessage("Could not open \(folder): \(error.localizedDescription)") }
    }

    private func actionProcess(_ arguments: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = arguments
        p.currentDirectoryURL = root
        p.environment = settings.process(root: root).environment
        return p
    }

    private func errorMessage(_ message: String) { error = message }

    func setup() {
        guard !running else { return }
        run(Settings.setupProcess(root: root, dmg: dmg), setup: true)
    }

    /// For the Wine that plays. While the native one is chosen but not there, that is the engine's.
    var fsrInstalled: Bool { Settings.fsrInstalled(root: root, arm64: settings.wineArm64 && arm64Installed) }
    var fsrReducedGrid: Bool { Settings.fsrReducedGrid(root: root) }

    /// The optional FSR 4 upscaler, from the Setup page. Its log is kept in bench-logs like setup's.
    func installFSR() {
        guard !running else { return }
        run(Settings.fsrProcess(root: root), setup: true)
    }

    /// The optional Native ARM64 Wine runtime, from the Setup page. Its log is kept in bench-logs like setup's.
    func installARM64() {
        guard !running else { return }
        run(Settings.arm64SetupProcess(root: root, dmg: arm64Dmg ?? dmg, signedLoader: arm64Loader, profile: arm64Profile), setup: true)
    }

    private func run(_ p: Process, setup: Bool) {
        cancelPreflightWarning()
        cleanUp()
        do {
            temporary = !setup && !settings.keepLog
            let dir = temporary ? fm.temporaryDirectory : logs
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("winmac-\(UUID().uuidString).log")
            try Data().write(to: file, options: .withoutOverwriting)
            log = file
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            p.standardOutput = writer
            p.standardError = writer
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { [weak self] proc in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.timer?.invalidate()
                    self.refresh()
                    self.running = false
                    self.readF10()
                    self.task = nil
                    self.settingUp = false
                    if self.airBenchmarkRunning {
                        self.airBenchmarkRunning = false
                        if self.airBenchmarkStopped {
                            self.status = "Air comparison stopped"
                            return
                        }
                    }
                    if self.benchmarking {
                        self.benchmarking = false
                        // The Benchmarks page shows the result, or why there is none.
                        self.status = proc.terminationStatus == 0 ? "Benchmark finished" : "Benchmark without a score"
                        return
                    }
                    if self.installingEngine {
                        self.installingEngine = false
                        // Said in the step itself, where the button to try again is.
                        self.engineFailure = proc.terminationStatus == 0 ? nil
                            : EngineProgress.failure(log: self.output) ?? "The engine could not be installed. The log says more."
                        self.status = proc.terminationStatus == 0 ? "Engine installed" : "Engine not installed"
                        return
                    }
                    self.status = proc.terminationStatus == 0 ? (setup ? "Setup complete" : "Session ended") : "Exit code \(proc.terminationStatus)"
                    if proc.terminationStatus != 0 { self.error = "WinMac stopped. See Log for details.\n\n" + String(self.output.suffix(450)) }
                }
            }
            try p.run()
            task = p
            output = ""
            running = true
            settingUp = setup
            status = setup ? "Setting up" : "Running"
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } catch { self.error = error.localizedDescription }
    }
}
