import SwiftUI

private struct Prerequisites: Sendable {
    let tools: Bool
    let rosetta: Bool
    let brew: Bool
    let metal: Bool
    let freeGB: Int?

    static func inspect() -> Self {
        func succeeds(_ command: String, _ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let bytes = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return Self(tools: succeeds("/usr/bin/xcode-select", ["-p"]),
                    rosetta: succeeds("/usr/bin/arch", ["-x86_64", "/usr/bin/true"]),
                    brew: Settings.baseEnvironment["PATH"]!.split(separator: ":").contains {
                        fm.isExecutableFile(atPath: String($0) + "/brew")
                    }, metal: succeeds("/usr/bin/xcrun", ["-f", "metal"]), freeGB: bytes.map { $0 >> 30 })
    }
}

/// The extracted WinMac folder when macOS runs a translocated copy of the app, quoted for the shell.
private let originalFolder: String? = {
    typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
    guard let lib = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
          let sym = dlsym(lib, "SecTranslocateCreateOriginalPathForURL"),
          let url = unsafeBitCast(sym, to: Original.self)(Bundle.main.bundleURL as CFURL, nil)?.takeRetainedValue()
    else { return nil }
    let folder = (url as URL).deletingLastPathComponent().path
    return "'" + folder.replacingOccurrences(of: "'", with: "'\\''") + "'"
}()

struct SetupGuide: View {
    @ObservedObject var s: Session
    let showSession: () -> Void
    @State private var prerequisites: Prerequisites?
    @State private var revision = 0
    @State private var confirm = false
    @State private var expand = false
    @State private var confirmFSR = false
    // The optional FSR 4 step was put off. It stays on this page as one line and can be installed any time.
    @AppStorage("fsrSkipped") private var fsrSkipped = false

    var body: some View {
        Group {
            setup
            if !s.needsSetup && !root.path.contains("/AppTranslocation/") { fsr }
        }
    }

    /// The optional FSR 4 upscaler: offered once WinMac itself is set up, and skippable.
    @ViewBuilder var fsr: some View {
        let modes = s.fsrModes
        let installed = !modes.isEmpty
        let grid = s.fsrReducedGrid
        let recent = ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        Panel {
            HStack {
                Text("FSR 4 upscaler").font(.title3.bold())
                Text("Optional").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if installed { Button("Reinstall") { confirmFSR = true }.disabled(s.running) }
                else if fsrSkipped { Button("Install") { confirmFSR = true }.disabled(s.running || !recent || prerequisites?.metal != true) }
            }
            if installed {
                let total = upscaler.choices.filter { $0.0.hasPrefix("fsr4-") && (grid || !Settings.needsReducedGrid($0.0)) }.count
                if modes.count == total {
                    row("Installed. Graphics → Upscaler uses FSR 4 Lite unless you choose another."
                        + (Settings.fsrNative ? "" : " It costs more GPU time on M1 to M4 than on M5; MetalFX temporal is on the same menu."), true)
                } else {
                    let defaultMode = modes.contains("lite") ? "FSR 4 Lite" : "MetalFX temporal"
                    Text("\(modes.count) FSR 4 modes passed validation. \(defaultMode) is the default. Choose a validated mode in Graphics → Upscaler.")
                        .foregroundStyle(.secondary)
                }
                if !grid {
                    Text("This is the port’s v3.2 release and it keeps working as it is. Reinstall downloads v4.7 (31 MB), which adds the two reduced-grid choices on Graphics → Upscaler.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if !recent {
                Text("FSR 4 needs macOS 26 or newer. MetalFX temporal upscales on this Mac.").foregroundStyle(.secondary)
            } else if s.settingUp {
                Button("View progress") { showSession() }.buttonStyle(.link)
            } else {
                if fsrSkipped {
                    Text("Skipped. MetalFX temporal upscales until you install it.").foregroundStyle(.secondary)
                } else {
                    Text("AMD’s FSR 4 keeps thin details such as overhead wires steady while the camera moves. Installing takes about a minute and downloads 31 MB from a community Metal port’s release; about 120 MB is kept in your Library folder. Without it, MetalFX temporal upscales as before."
                         + (Settings.fsrNative ? "" : " On M1 to M4 it costs more GPU time than on M5; once installed it is the default, and MetalFX temporal stays a choice on Graphics → Upscaler."))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let info = prerequisites, !info.metal {
                    row("Xcode Metal toolchain", false)
                    command("xcodebuild -downloadComponent MetalToolchain")
                }
                if !fsrSkipped {
                    HStack {
                        Button("Install FSR 4") { confirmFSR = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(s.running || prerequisites?.metal != true)
                        Button("Skip for now") { fsrSkipped = true }
                    }
                }
            }
        }
        .alert(installed ? "Reinstall FSR 4?" : "Install FSR 4?", isPresented: $confirmFSR) {
            Button("Cancel", role: .cancel) {}
            Button("Download and install") { fsrSkipped = false; s.installFSR(); showSession() }
        } message: {
            Text("This runs tools/macos/fsr4/install.sh from \(root.path). It downloads the FSR 4 Metal port’s v4.7 release from GitHub, which includes AMD’s model data, into \(Settings.fsrDownload.path), compiles it for this Mac and builds a second Metal bridge. Quit the game first. Keep WinMac open.")
        }
    }

    @ViewBuilder var setup: some View {
        let files = s.checks
        let missing = files.contains { !$0.1 }
        let source = fm.isReadableFile(atPath: root.appendingPathComponent("setup.sh").path)
            && fm.fileExists(atPath: root.appendingPathComponent("Cargo.toml").path)
        let needsToolkit = !fm.fileExists(atPath: root.appendingPathComponent("target/wine-cx/lib/external/D3DMetal.framework").path)
        Panel {
            HStack {
                Text(missing ? "Set up WinMac" : "Installed components").font(.title3.bold())
                Spacer()
                Button("Check again") { revision += 1 }
            }
            if root.path.contains("/AppTranslocation/") {
                Text("macOS is running a temporary copy of WinMac because the downloaded folder is still quarantined, so WinMac can’t see setup.sh. Quit WinMac, run this in Terminal (adjust the path if you extracted the folder elsewhere), then open WinMac.app again:")
                command("xattr -dr com.apple.quarantine \(originalFolder ?? "~/Downloads/WinMac")")
            } else if !source {
                Text("WinMac can’t find its source files. Extract the entire WinMac folder to a writable location. Keep WinMac.app beside setup.sh. If you only have the app, download the complete project.")
                Link("Get WinMac on GitHub ↗", destination: URL(string: "https://github.com/sahib453/WinMac")!)
            } else {
                ForEach(files, id: \.0) { name, ok in
                    row(name, ok)
                }
                HStack {
                    Button("Show WinMac folder") { NSWorkspace.shared.open(root) }
                    Button("Read setup guide") { NSWorkspace.shared.open(root.appendingPathComponent("README.md")) }
                    if !missing { Button(expand ? "Hide setup" : "Review setup") { expand.toggle() } }
                }
                if s.settingUp {
                    Button("View setup progress") { showSession() }.buttonStyle(.link)
                } else if missing || expand {
                    Divider()
                    Text("First setup takes about an hour and needs internet, 15 GB of free space and a Mac with at least 16 GB of memory.")
                    if let info = prerequisites {
                        row("Rosetta 2", info.rosetta)
                        if !info.rosetta { command("softwareupdate --install-rosetta") }
                        row("Xcode Command Line Tools", info.tools)
                        if !info.tools { command("xcode-select --install") }
                        row("Homebrew", info.brew)
                        if !info.brew { Link("Install Homebrew, then check again ↗", destination: URL(string: "https://brew.sh/")!) }
                        let space = (info.freeGB ?? 15) >= 15 || fm.isExecutableFile(atPath: root.appendingPathComponent("target/wine-cx/bin/wine").path)
                        if let gb = info.freeGB { row("\(gb) GB available on this disk", space) }
                        if needsToolkit {
                            Divider()
                            Text("Apple Game Porting Toolkit").font(.headline)
                            Text("Sign in on Apple’s website and download the latest Game Porting Toolkit .dmg. Leave it unopened and select it here. WinMac needs its shader tools for native Metal.")
                            Link("Download from Apple ↗", destination: URL(string: "https://developer.apple.com/games/game-porting-toolkit/")!)
                            HStack {
                                Button("Choose .dmg…") { s.choose("dmg") }
                                Text(s.dmg?.lastPathComponent ?? "No disk image selected").lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Button("Run setup") { confirm = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(s.running || !info.tools || !info.rosetta || !info.brew || !space || (needsToolkit && s.dmg == nil))
                    } else {
                        ProgressView("Checking this Mac…")
                    }
                }
            }
        }
        .task(id: revision) {
            prerequisites = nil
            let result = await Task.detached { Prerequisites.inspect() }.value
            if !Task.isCancelled { prerequisites = result }
        }
        .alert("Run setup on this Mac?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Install and build") { s.setup(); showSession() }
        } message: {
            Text("This runs setup.sh from \(root.path). Only continue if you trust this folder. Setup installs missing Homebrew packages and Rust tools, downloads and builds Wine, and installs the required toolkit components. Allow about an hour and 15 GB for the first build. Keep WinMac open.")
        }
    }

    func row(_ label: String, _ ready: Bool) -> some View {
        Label(label, systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle")
            .foregroundStyle(ready ? mint : .orange)
    }

    func command(_ text: String) -> some View {
        HStack {
            Text("Run in Terminal").foregroundStyle(.secondary)
            Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}
