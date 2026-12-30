// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// What the first two steps look at. Read away from the main thread, again every few seconds while a step waits.
private struct MacCheck: Equatable, Sendable {
    var rosetta = false
    var freeGB: Int?
    var toolkit: URL?

    static func look() -> MacCheck {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        p.arguments = ["-x86_64", "/usr/bin/true"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let ran = (try? p.run()) != nil
        if ran { p.waitUntilExit() }
        let downloads = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        // A download that still runs has another ending, so a .dmg here is complete.
        let toolkit = ((try? FileManager.default.contentsOfDirectory(at: downloads, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Game_Porting_Toolkit") && $0.pathExtension == "dmg" }
            .max { date($0) < date($1) }
        let bytes = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        return MacCheck(rosetta: ran && p.terminationStatus == 0, freeGB: bytes.map { Int($0 >> 30) }, toolkit: toolkit)
    }
}

/// Setup as five steps. The first one that is not done is open, and goes on by itself when it can.
struct SetupSteps: View {
    @ObservedObject var s: Session
    let open: (Page) -> Void
    @State private var mac: MacCheck?
    @State private var replace = false
    @State private var fromSource = false
    @State private var gameProblem: String?
    @State private var dropping = false
    private let clock = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    private var toolkit: URL? { s.dmg ?? mac?.toolkit }
    private var macReady: Bool { mac.map { $0.rosetta && ($0.freeGB ?? 99) >= 4 } ?? false }
    private var engineReady: Bool { s.engineReady }
    private var hasToolkit: Bool { toolkit != nil || engineReady }
    private var gameReady: Bool { !s.settings.exe.isEmpty && s.settings.problem(root: root) == nil }
    /// Everything is there but the Wine that the settings name, for example after moving to a new folder.
    private var runtimeMissing: Bool { current == 4 && s.settings.wineArm64 && !s.arm64Installed }
    /// The step that is open: 0 to 3, or 4 when all is done.
    private var current: Int { !engineReady && !macReady ? 0 : !hasToolkit ? 1 : !engineReady ? 2 : !gameReady ? 3 : 4 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if root.path.contains("/AppTranslocation/") || !fm.isReadableFile(atPath: root.appendingPathComponent("setup.sh").path) {
                SetupGuide(s: s, part: .source) { open(.log) }
            } else {
                Text(runtimeMissing ? L("Native ARM64 Wine is missing") : current == 4 ? L("Everything is ready") : engineReady ? L("One thing is left") : L("Set up your Mac")).font(.title2.bold())
                Text(current == 4 ? L("You can change any part below.")
                     : L("You can stop at any point. WinMac goes on where you were.")).foregroundStyle(.secondary)
                step(0, L("Check this Mac"), done: engineReady || macReady, note: macNote) { macStep }
                step(1, L("Get Apple’s Game Porting Toolkit"), done: hasToolkit, note: engineReady ? L("Its files are in the engine") : toolkit?.lastPathComponent ?? L("You download it from Apple")) { toolkitStep }
                step(2, L("Install the engine"), done: engineReady, note: engineNote) { engineStep }
                step(3, L("Choose your game"), done: gameReady, note: gameReady ? s.settings.exe : L("Your own copy")) { gameStep }
                if runtimeMissing {
                    Panel(spacing: 10) {
                        line(L("Your settings use Native ARM64 Wine, and it is not installed in this folder"), false)
                        Text(L("Install it under Optional parts below, or play with Rosetta 2, which is ready.")).foregroundStyle(.secondary).wraps()
                        Button(L("Play with Rosetta 2")) { s.settings.values[wineRuntime.id] = nil }.buttonStyle(Primary())
                    }
                } else if current == 4 {
                    HStack {
                        Button(L("Go to Play")) { open(.play) }.buttonStyle(Primary())
                        Button(L("Install the engine again…")) { replace = true }.disabled(s.running)
                    }.padding(.top, 4)
                }
                if fromSource && !engineReady { SetupGuide(s: s, part: .source) { open(.log) } }
            }
        }
        .task { await look() }
        .onReceive(clock) { _ in if current < 2 { Task { await look() } } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await look() } }
        .alert(L("Install the ready-built engine?"), isPresented: $replace) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Install")) { s.installEngine(dmg: toolkit, replace: true) }
        } message: {
            Text(s.engine == nil ? L("The engine that was built from source here is kept in the target folder. Your settings and saves stay.")
                 : L("Your settings and saves stay."))
        }
    }

    private func look() async {
        let now = await Task.detached { MacCheck.look() }.value
        if now != mac { mac = now }
    }

    // MARK: One step

    private func step<Content: View>(_ n: Int, _ title: String, done: Bool, note: String, @ViewBuilder content: () -> Content) -> some View {
        let on = n == current
        return HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(done || on ? AnyShapeStyle(mint) : AnyShapeStyle(Color.primary.opacity(0.12))).frame(width: 28, height: 28)
                if done { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(onMint) }
                else { Text("\(n + 1)").font(.callout.bold()).foregroundStyle(on ? AnyShapeStyle(onMint) : AnyShapeStyle(.primary)) }
            }.accessibilityLabel(done ? L("Done") : LF("Step %@", String(n + 1)))
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if !on { Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                if on { content() }
            }
            Spacer(minLength: 0)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).card(selected: on)
    }

    private func line(_ text: String, _ good: Bool) -> some View {
        Label { Text(text).wraps() } icon: {
            Image(systemName: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(good ? mint : warning)
        }
    }

    // MARK: The steps

    private var macNote: String { "\(MacHardware.chipName), \(MacHardware.ramGB) GB, macOS \(MacHardware.macOS)" }

    @ViewBuilder private var macStep: some View {
        if let mac {
            line(LF("%@ with %@ GB of memory", MacHardware.chipName, String(MacHardware.ramGB)), MacHardware.ramGB >= 16)
            if MacHardware.ramGB < 16 { Text(L("WinMac is made for Macs with 16 GB or more, so the game may not run well here.")).font(.callout).foregroundStyle(.secondary) }
            line(Settings.frameGeneration ? "macOS \(MacHardware.macOS)" : LF("macOS %@. Frame generation needs macOS 26", MacHardware.macOS), true)
            if let free = mac.freeGB { line(LF("%@ GB of free space. The engine needs 4 GB, and shaders need more as you play", String(free)), free >= 4) }
            line(mac.rosetta ? L("Rosetta 2 is installed") : L("Rosetta 2 is missing. It is a free part of macOS that runs Intel programs"), mac.rosetta)
            if !mac.rosetta {
                Text(L("Paste this in Terminal. macOS shows its licence and asks for your password. WinMac goes on when it is there."))
                    .font(.callout).foregroundStyle(.secondary).wraps()
                CopyLine("softwareupdate --install-rosetta")
            }
        } else {
            ProgressView(L("Checking this Mac…")).controlSize(.small)
        }
    }

    @ViewBuilder private var toolkitStep: some View {
        Text(L("Only Apple may hand it out, so this is the one part you download yourself. A free Apple Account is enough.")).wraps()
        Text(localizedMarkdown("1. Sign in on Apple’s page and download the newest **Game Porting Toolkit**.\n2. Leave the .dmg closed, in your Downloads folder.\n3. WinMac finds it there and goes on by itself."))
            .lineSpacing(4).wraps()
        HStack(spacing: 12) {
            Link(destination: URL(string: "https://developer.apple.com/games/game-porting-toolkit/")!) { Text(L("Open Apple’s page")) }.buttonStyle(Primary())
            Button(L("Choose the .dmg…")) { s.choose("dmg") }
            ProgressView().controlSize(.small)
            Text(L("Looking in Downloads")).foregroundStyle(.secondary)
        }
    }

    private var engineNote: String {
        if let engine = s.engine { return s.engineOutdated ? LF("Version %@ is installed, and this is another version", engine.version) : LF("Ready-built, version %@", engine.version) }
        return engineReady ? L("Built from source") : L("Ready-built, takes a few minutes")
    }

    @ViewBuilder private var engineStep: some View {
        if s.installingEngine {
            let progress = EngineProgress(log: s.output)
            Text(L(progress.text) + (progress.percent.map { ", \($0)%" } ?? "")).fontWeight(.medium)
            ProgressView(value: progress.fraction).frame(maxWidth: 460).accessibilityLabel(L("Engine install"))
            HStack {
                Text(LF("Step %@ of %@. Keep WinMac open.", String(max(1, progress.step)), String(progress.of))).font(.callout).foregroundStyle(.secondary)
                Button(L("View the log")) { open(.log) }.buttonStyle(.link)
            }
        } else if s.settingUp {
            Text(L("The engine is being built on this Mac. The first time takes about an hour. Keep WinMac open.")).wraps()
            Button(L("View the log")) { open(.log) }
        } else {
            Text(s.engineOutdated ? L("This version of WinMac needs its own engine. Your settings and saves stay.")
                 : L("The engine comes ready-built: Wine, WinMac and the Metal parts. No Homebrew or Xcode tools are needed.")).wraps()
            if let failure = s.engineFailure { line(failure, false) }
            HStack(spacing: 14) {
                Button(s.engineFailure == nil ? L("Install the engine") : L("Try again")) { s.installEngine(dmg: toolkit, replace: s.engine != nil) }
                    .buttonStyle(Primary()).disabled(s.running)
                if s.engine == nil {
                    Button(fromSource ? L("Hide building from source") : L("Build it from source instead")) { fromSource.toggle() }.buttonStyle(.link)
                }
            }
        }
    }

    @ViewBuilder private var gameStep: some View {
        Text(L("Pick the folder that holds your own copy. WinMac finds the right program in it and checks that it can run. It never uploads, moves or changes your files.")).wraps()
        VStack(spacing: 10) {
            Text(L("Drop the game folder here")).foregroundStyle(.secondary)
            Button(L("Choose the folder…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.allowedContentTypes = [.folder, UTType(filenameExtension: "exe") ?? .data]
                panel.message = L("Choose the folder of your game, or its .exe")
                if panel.runModal() == .OK, let url = panel.url { take(url) }
            }.buttonStyle(Primary())
        }
        .padding(22).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(dropping ? AnyShapeStyle(mint) : AnyShapeStyle(.secondary), style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])))
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            take(url)
            return true
        } isTargeted: { dropping = $0 }
        if let gameProblem { line(gameProblem, false) }
    }

    private func take(_ url: URL) {
        switch GameFinder.look(at: url, root: root) {
        case .found(let exe, let folder):
            s.settings.exe = exe.path
            s.settings.folder = folder.path
            gameProblem = nil
        case .problem(let why): gameProblem = why
        }
    }
}

/// A command for Terminal with a copy button.
struct CopyLine: View {
    let text: String
    @State private var copied = false
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack {
            Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 6).background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
            Button(copied ? L("Copied") : L("Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            }
        }
    }
}
