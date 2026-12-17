import AppKit
import CryptoKit
import Combine

struct Release: Decodable {
    struct Asset: Decodable {
        let name: String
        let digest: String?
    }
    let tag_name: String
    let assets: [Asset]
    let draft: Bool
    let prerelease: Bool

    var archive: String { "WinMac-\(tag_name)-macOS-arm64.zip" }
    var digest: String? { assets.first { $0.name == archive }?.digest }

    func newer(than current: String) -> Bool {
        guard !draft, !prerelease,
              tag_name.range(of: #"^v[0-9]+[.][0-9]+[.][0-9]+\z"#, options: .regularExpression) != nil else { return false }
        return current.compare(String(tag_name.dropFirst()), options: .numeric) == .orderedAscending
    }

    func install(in directory: URL, script: URL) async throws {
        guard let digest, digest.hasPrefix("sha256:") else {
            throw UpdateError(L("GitHub has no SHA-256 checksum for this release."))
        }
        let url = URL(string: "https://github.com/sahib453/WinMac/releases/download/\(tag_name)/\(archive)")!
        let (file, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.validate(response)
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == "sha256:" + hash else { throw UpdateError(L("The downloaded checksum did not match.")) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, directory.path, file.path, tag_name]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError(installDiagnostic(String(decoding: output.suffix(500), as: UTF8.self)))
        }
    }

    // Translate the installer's messages for the alert only. Keep shell output and unknown diagnostics intact.
    func installDiagnostic(_ output: String) -> String {
        output.components(separatedBy: "\n").map { line in
            if line == "This checkout already has \(tag_name), but its launcher could not be built. Run Build Launcher.command." {
                return LF("This checkout already has %@, but its launcher could not be built. Run Build Launcher.command.", tag_name)
            }
            if line == "This checkout has commits that \(tag_name) does not. Update it manually (git pull)." {
                return LF("This checkout has commits that %@ does not. Update it manually (git pull).", tag_name)
            }
            return line.isEmpty ? line : L(line)
        }.joined(separator: "\n")
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.url?.scheme == "https" else { throw UpdateError(L("Couldn’t reach the GitHub release. Try again later.")) }
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
final class Updater: ObservableObject {
    @Published var available: Release?
    @Published var checking = false
    @Published var installing = false
    @Published var notice: String?
    private var started = false

    func check(manual: Bool = false) {
        guard !checking, !installing, manual || !started else { return }
        started = true
        checking = true
        Task {
            defer { checking = false }
            do {
                let url = URL(string: "https://api.github.com/repos/sahib453/WinMac/releases/latest")!
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                let (data, response) = try await URLSession.shared.data(for: request)
                try Release.validate(response)
                let release = try JSONDecoder().decode(Release.self, from: data)
                guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
                    throw UpdateError(L("Can’t read the installed version."))
                }
                available = release.newer(than: version) ? release : nil
                if manual && available == nil { notice = LF("WinMac v%@ is up to date.", version) }
            } catch {
                if manual { notice = error.localizedDescription }
            }
        }
    }

    func install() {
        guard let release = available, !installing, !checking,
              let script = Bundle.main.url(forResource: "update", withExtension: "sh") else { return }
        installing = true
        Task {
            do {
                try await release.install(in: root, script: script)
                available = nil
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                do {
                    _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                    NSApp.terminate(nil)
                } catch {
                    notice = L("Update installed. Quit and reopen WinMac.app to finish.")
                }
            } catch {
                notice = LF("Update failed. %@", error.localizedDescription)
            }
            installing = false
        }
    }
}
