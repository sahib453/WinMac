// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import CryptoKit
import Foundation

let root = URL(fileURLWithPath: "/WinMac")

@main
struct LocalizationTests {
    static func table(_ code: String) throws -> [String: String] {
        let url = Bundle.main.resourceURL!.appendingPathComponent("\(code).lproj/Localizable.strings")
        let data = try Data(contentsOf: url)
        let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: String]
        // One entry per line. A plist parser by itself silently accepts duplicate keys.
        let entries = String(decoding: data, as: UTF8.self).split(separator: "\n").filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("\"")
        }
        precondition(dict.count == entries.count, "Duplicate or malformed entries in \(code)")
        return dict
    }

    static func savedNames(_ defaults: UserDefaults, chinese: Bool) throws {
        let title = "1080p, Balanced, no rays"
        let localized = chinese ? "1080p, 均衡, 无光线追踪" : title
        let settings = Settings()
        let store = SavedConfigs(defaults: defaults)
        store.add(SavedConfig(name: "My 100% run", from: settings))
        store.add(SavedConfig(name: title, from: settings))
        store.add(SavedConfig(from: settings))
        let loaded = SavedConfigs(defaults: defaults)
        precondition(loaded.items.map(\.displayName) == [localized, title, "My 100% run"])
        var auto = loaded.items[0]
        precondition(auto.name == title && auto.hasGeneratedTitle)
        auto.rename(title)
        loaded.update(auto)
        let renamed = SavedConfigs(defaults: defaults).items[0]
        precondition(!renamed.hasGeneratedTitle && renamed.displayName == title)
        precondition(SavedConfig(switches: [:]).displayName == localized)
        precondition(SavedConfig(name: title, switches: [:]).displayName == title)

        // A pre-localization save cannot tell us whether the player typed the title.
        let legacy = #"{"id":"BE071E2B-198A-454C-8101-CF317318411E","name":"1080p, Balanced, no rays","created":0,"values":{},"extra":{},"backup":false}"#
        let old = try JSONDecoder().decode(SavedConfig.self, from: Data(legacy.utf8))
        precondition(!old.hasGeneratedTitle && old.displayName == title)

        let custom = SavedConfig(before: "a benchmark", from: settings)
        var backup = SavedConfig(before: "a benchmark", from: settings, localizeLabel: true)
        precondition(custom.displayName == (chinese ? "应用 a benchmark 前" : "Before a benchmark"))
        precondition(backup.displayName == (chinese ? "应用 基准测试 前" : "Before a benchmark"))
        backup.rename(title)
        precondition(!backup.backup && backup.displayName == title)
    }

    static func padMessages(chinese: Bool) {
        let prefix = PadOptions.prefix
        var pad = Settings(values: [prefix: "0", "WINMAC_HOST_PADS": "1"])
        func check(_ suffix: String, _ dialog: String, _ list: String) {
            let key = prefix + suffix
            precondition(pad.padDisabledReason(key) == dialog, key)
            precondition(pad.blocked(key) == list, key)
            precondition(!pad.padActive(key), key)
        }
        check("_GRIP", chinese ? "请在“基本”中开启“原生输入”。" : "Turn on Native input under Basic.",
              chinese ? "请开启“原生 DualSense 输入”。" : "Turn on Native DualSense input.")
        pad.values[prefix] = "1"
        pad.values[prefix + "_FEEDBACK"] = "0"
        check("_GRIP", chinese ? "请在“高级”→“输入与提示”中开启“原生反馈”。" : "Turn on Native feedback under Advanced → Input and prompts.",
              chinese ? "请开启“原生反馈”。" : "Turn on Native feedback.")
        pad.values[prefix + "_FEEDBACK"] = "1"
        precondition(pad.blocked(prefix + "_GRIP") == nil && pad.padDisabledReason(prefix + "_GRIP") == nil)
        pad.values[prefix + "_NOTCH"] = "1"
        pad.values[prefix + "_BRAKE"] = "0"
        pad.values[prefix + "_EFFECTS"] = "0"
        check("_EARLY_BRAKE", chinese ? "请在上方开启“制动阻力”和“游戏效果”。" : "Turn on Brake resistance and Game effects above.",
              chinese ? "请开启“制动阻力”和“游戏效果”。" : "Turn on Brake resistance and Game effects.")
        pad.values[prefix + "_CONTROLLER_SPEAKER"] = "0"
        pad.values[prefix + "_AUDIO"] = "1"
        pad.values[prefix + "_SPEAKER"] = "0"
        check("_SCANNER", chinese ? "如需使用警用频道，请在“基本”中开启“手柄扬声器”。" : "Turn on Controller speaker under Basic to use the police scanner.",
              chinese ? "请开启“手柄扬声器”。" : "Turn on Controller speaker.")
        pad.values[prefix + "_CONTROLLER_SPEAKER"] = "1"
        check("_SCANNER", chinese ? "请在“高级”→“手势、USB 与诊断”中开启“试用 USB 扬声器”。" : "Turn on USB speaker trial under Advanced → Gestures, USB and diagnostics.",
              chinese ? "请开启“试用 USB 扬声器”。" : "Turn on USB speaker trial.")
    }

    static func main() throws {
        let en = try table("en")
        let zh = try table("zh-Hans")
        precondition(en.keys == zh.keys)
        for (key, value) in zh {
            precondition(en[key] == key && !value.isEmpty, key)
            if key.contains("%@") || value.contains("%@") {
                precondition(key.components(separatedBy: "%@").count == value.components(separatedBy: "%@").count, key)
                precondition(!value.replacingOccurrences(of: "%@", with: "").contains("%"), key)
            }
        }
        for (code, expected) in [("en-US", "Play"), ("zh-CN", "游玩"), ("zh-Hans-SG", "游玩"),
                                 ("zh-Hant-TW", "Play"), ("fr-FR", "Play")] {
            let system = Localization(language: .system, preferred: [code])
            precondition(system.text("Play") == expected, code)
        }
        let missing = Localization(language: .simplifiedChinese, resources: nil)
        precondition(missing.text("Play") == "Play")
        precondition(L("Missing translation") == "Missing translation")

        let partial = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: partial) }
        for code in ["en", "zh-Hans"] {
            let dir = partial.appendingPathComponent(code + ".lproj")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let entries = code == "en" ? ["test": "English fallback"] : ["other": "其他"]
            try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
                .write(to: dir.appendingPathComponent("Localizable.strings"))
        }
        let incomplete = Localization(language: .simplifiedChinese, resources: partial)
        precondition(incomplete.text("test") == "English fallback" && incomplete.text("other") == "其他")

        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Command-line overrides also outrank suite preferences. Exercise persistence without them.
        if !CommandLine.arguments.contains("-launcherLanguage") {
            precondition(LauncherLanguage.selected(in: defaults) == .system)
            for choice in LauncherLanguage.allCases {
                defaults.set(choice.rawValue, forKey: LauncherLanguage.preference)
                let restored = LauncherLanguage.selected(in: UserDefaults(suiteName: suite)!)
                precondition(restored == choice)
            }
        }

        let chinese = CommandLine.arguments.last == "zh-Hans"
        try savedNames(defaults, chinese: chinese)
        padMessages(chinese: chinese)
        precondition(L("Play") == (chinese ? "游玩" : "Play"))
        precondition(renderQuality.defaultLabel == (chinese ? "均衡 (58%)" : "Balanced (58%)"))
        precondition(LF("Add %@", "100% %@") == (chinese ? "添加 100% %@" : "Add 100% %@"))
        precondition(LF("Exit code %@", "-1") == (chinese ? "退出代码 -1" : "Exit code -1"))
        let update = Release(tag_name: "v1.2.3", assets: [], draft: false, prerelease: false)
        let message = "This checkout has commits that v1.2.3 does not. Update it manually (git pull)."
        let diagnostic = update.installDiagnostic("error 100%\n" + message)
        precondition(diagnostic.hasPrefix("error 100%\n") && diagnostic.contains("v1.2.3"))
        precondition(diagnostic.hasSuffix(message) != chinese)
        let mirror = update.installDiagnostic("Couldn’t download v1.2.3 from the mirror. Try again later.")
        precondition(mirror.contains("v1.2.3") && mirror.contains("镜像") == chinese)
        // Check call sites too. Two matching tables can still both be missing a new label.
        let source = URL(fileURLWithPath: "tools/macos/launcher", isDirectory: true)
        let literal = #/\b(?:L|LF|localizedMarkdown)\(("(?:\\.|[^"\\\n])+")/#
        for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            where file.pathExtension == "swift" {
            for match in try String(contentsOf: file, encoding: .utf8).matches(of: literal) {
                let key = try JSONDecoder().decode(String.self, from: Data(match.1.utf8))
                precondition(en[key] != nil, "\(file.lastPathComponent): \(key)")
            }
        }
        let pages = ["Play", "Settings", "Controls", "Configs", "Benchmarks", "Setup", "All switches", "Log", "Help"]
        let labels = pages + ["Saves folder", "Native ARM64 Wine", "Reset keys…", "Prepare all"]
            + SettingsTab.allCases.map(\.rawValue) + Goal.all.flatMap { [$0.name, $0.detail] }
        for key in labels
            + CommunitySort.allCases.map(\.label) + builtinConfigs.flatMap({ [$0.name, $0.note, $0.author] }) {
            precondition(en[key] != nil && zh[key] != key, key)
        }
        let output = quick.first { $0.id == "WINMAC_OUTPUT" }!
        for size in ["1728x1080", "2304x1440"] {
            let label = output.choices.first { $0.0 == size }!.1
            precondition(label.contains("16:10") && label.contains("×"))
        }
        if !chinese {
            for option in allOptions + PadOptions.all {
                for key in [option.name, option.defaultLabel, option.hint] where !key.isEmpty {
                    precondition(en[key] != nil, key)
                }
                for (_, key) in option.choices where key.contains(where: \.isLetter) {
                    precondition(en[key] != nil, key)
                }
            }
        }

        let catalogue = try Catalogue(folder: Bundle.main.resourceURL!)
        precondition(!catalogue.switches.isEmpty && !catalogue.chips.families.isEmpty)
        for info in catalogue.switches {
            for key in [info.name, info.summary, info.group, info.effect, info.needs, info.choices == nil ? info.values : nil].compactMap({ $0 }) {
                precondition(en[key] != nil, key)
            }
        }
        let intro = SettingsTab.game.options.first { $0.id == "WINMAC_SKIP_INTRO" }!
        precondition(intro.name == (chinese ? "跳过片头" : "Skip intro"))
        precondition(intro.choices.map(\.0) == ["1", "0"])
        let rays = catalogue["RAYS"]!
        precondition(rays.matches("Lighting") && rays.matches("光照") == chinese)
        precondition(ConfigTitle.of(["RAYS": "1"]).contains("hardware rays"))
        precondition(ConfigTitle.of(["RAYS": "1"], localized: true).contains("硬件光线追踪") == chinese)
        let progress = EngineProgress(log: "STEP 2 5 Downloading the engine\nPROGRESS 46")
        precondition(progress.text == "Downloading the engine" && progress.percent == 46)
        precondition((L(progress.text) != progress.text) == chinese)
        let failure = installMessage("This engine is for WinMac v2, and this is v3.")
        precondition(failure.contains("v2") && failure.contains("v3") && failure.hasPrefix("This engine") != chinese)
        let path = "/test/100% %@.dmg"
        precondition(installMessage(path + " is not Apple's Game Porting Toolkit.").contains(path))
        let score = BenchmarkProgress.diagnostic("Timed out after 42 s")
        precondition(score.contains("42") && score.hasPrefix("Timed") != chinese)
        precondition(BenchmarkProgress.diagnostic("tool output 100%") == "tool output 100%")

        // Compare across real language launches without printing inherited environment values.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let profile = try LaunchProfile()
        var hash = SHA256()
        for goal in Goal.all {
            var settings = goal.apply(to: Settings(), ram: 24)
            settings.choose("WINMAC_HDR", "1")
            settings.choose(intro.id, "1")
            precondition(settings.environment["WINMAC_SKIP_INTRO"] == "1")
            settings.choose("WINMAC_DUALSENSE", "1")
            settings.choose("WINMAC_METAL_CPU_TIMES", "0")
            let benchmark = settings.benchmarkProcess(root: root, scene: root.appendingPathComponent("scene.json"), name: goal.name)
            hash.update(data: try encoder.encode(benchmark.arguments))
            hash.update(data: try encoder.encode(benchmark.environment))
            hash.update(data: try encoder.encode(settings))
            hash.update(data: Data(ConfigTitle.of(settings.values).utf8))
            hash.update(data: Data(SwitchLine.format(ConfigMapping.switches(from: settings)).utf8))
            hash.update(data: Data(settings.command.utf8))
        }
        for rays in ["0", "compute", "1", "hybrid"] {
            let settings = Settings(exe: "/Games/测试's 100%.exe", folder: "/Games", keepLog: true,
                                    values: ["RAYS": rays, "WINMAC_KEYS": "", "WINMAC_DUALSENSE": "1",
                                             upscaler.id: "fsr4-full-rg", "WINMAC_OUTPUT": "1920x1080"],
                                    extra: ["WINMAC_CUSTOM": "原值"])
            let data = try encoder.encode(settings)
            defaults.set(data, forKey: profile.key)
            let saved = profile.restore(defaults.data(forKey: profile.key))
            let encoded = try encoder.encode(saved)
            precondition(encoded == data)
            let process = saved.process(root: root)
            hash.update(data: encoded)
            hash.update(data: Data(saved.command.utf8))
            hash.update(data: try encoder.encode(process.arguments))
            hash.update(data: try encoder.encode(process.environment))
        }
        Settings.arm64Supported = true
        for (choice, translator) in [("arm64-crossarch", "crossarch"), ("arm64-fex", "fex")] {
            let settings = Settings(values: [wineRuntime.id: choice, "WINMAC_OUTPUT": "1728x1080", "WINMAC_PREWARM": "full"])
            let saved = SavedConfig(name: "Play", from: settings)
            let shared = saved.switches
            precondition(shared[wineRuntime.id] == nil && shared["WINMAC_OUTPUT"] == "1728x1080")
            precondition(shared["WINMAC_PREWARM"] == "full")
            let restored = ConfigMapping.apply(shared, to: settings)
            precondition(restored.values[wineRuntime.id] == choice)
            let process = restored.process(root: root, prewarmMode: "pipelines")
            precondition(process.environment?["WINMAC_ARM64_TRANSLATOR"] == translator)
            precondition(process.environment?["WINMAC_PREWARM"] == "pipelines")
            hash.update(data: Data(SwitchLine.format(shared).utf8))
            hash.update(data: try encoder.encode(restored))
            hash.update(data: Data(restored.command.utf8))
            hash.update(data: try encoder.encode(process.arguments))
            hash.update(data: try encoder.encode(process.environment))
        }
        print("Checked \(en.count) keys and launch settings: \(hash.finalize())")
    }
}
