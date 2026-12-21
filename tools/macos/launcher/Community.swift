import SwiftUI
import UniformTypeIdentifiers

// The Configs page: launch settings shared by the community, sorted for this Mac, and the player's own saved
// configs. The model and the server client are in CommunityModel.swift.

@MainActor
final class CommunityStore: ObservableObject {
    @Published var configs: [CommunityConfig] = []
    @Published var saved: [SavedConfig] = []
    @Published var loading = false
    @Published var online = true
    @Published var message: String?
    let client = CommunityClient()
    private let local = SavedConfigs()

    init() { saved = local.items }

    func load(sort: CommunitySort, onlyThisMac: Bool) async {
        loading = true
        defer { loading = false }
        do {
            configs = try await client.list(sort: sort, onlyThisMac: onlyThisMac)
            online = true
        } catch {
            // The built-in sets, in the same order the server would give.
            let hw = MacHardware.hardware
            var list = builtinConfigs
            if onlyThisMac { list = list.filter { $0.fits(family: hw.family, ram: MacHardware.ramGB) } }
            if sort == .match {
                list.sort { $0.matchScore(chip: hw.chip ?? "", family: hw.family, ram: MacHardware.ramGB)
                    > $1.matchScore(chip: hw.chip ?? "", family: hw.family, ram: MacHardware.ramGB) }
            }
            configs = list
            online = false
        }
    }

    func prefer(_ config: CommunityConfig) async {
        guard let i = configs.firstIndex(where: { $0.id == config.id }) else { return }
        let on = !config.preferred
        configs[i].preferred = on
        configs[i].prefers += on ? 1 : -1
        do {
            let result = try await client.prefer(config.id, on)
            if let j = configs.firstIndex(where: { $0.id == config.id }) {
                configs[j].prefers = result.prefers
                configs[j].preferred = result.preferred
            }
        } catch {
            if let j = configs.firstIndex(where: { $0.id == config.id }) { configs[j] = config }
            message = error.localizedDescription
        }
    }

    func report(_ config: CommunityConfig, reason: String) async {
        do {
            try await client.report(config.id, reason: reason)
            message = "Thanks. “\(config.name)” was reported."
        } catch { message = error.localizedDescription }
    }

    func unshare(_ config: CommunityConfig) async {
        do {
            try await client.delete(config.id)
            configs.removeAll { $0.id == config.id }
            for var item in saved where item.sharedID == config.id {
                item.sharedID = nil
                update(item)
            }
        } catch { message = error.localizedDescription }
    }

    func save(_ config: SavedConfig) {
        local.add(config)
        saved = local.items
    }

    func update(_ config: SavedConfig) {
        local.update(config)
        saved = local.items
    }

    func remove(_ config: SavedConfig) {
        local.remove(config.id)
        saved = local.items
    }
}

struct CommunityPresets: View {
    @ObservedObject var s: Session
    @StateObject private var store = CommunityStore()
    @AppStorage("communityTab") private var tab = "community"
    @AppStorage("communitySort") private var sort = CommunitySort.match
    @AppStorage("communityOnlyThisMac") private var onlyThisMac = false
    @State private var copiedID: String?
    @State private var applying: CommunityConfig?
    @State private var restoring: SavedConfig?
    @State private var sharing: SavedConfig?
    @State private var reporting: CommunityConfig?
    @State private var reportReason = ""
    @State private var renaming: SavedConfig?
    @State private var newName = ""
    @State private var saveName = ""
    @State private var importText = ""

    private var hw: CommunityConfig.Hardware { MacHardware.hardware }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Panel {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(MacHardware.chip.isEmpty ? "Unknown Mac" : MacHardware.chip).font(.headline)
                        Text("\(MacHardware.ramGB) GB · macOS \(MacHardware.macOS) · Apple GPU family \(hw.family.map(String.init) ?? "unknown")")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $tab) {
                        Text("Community").tag("community")
                        Text("My configs").tag("mine")
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                Text(tab == "community"
                     ? "Settings that players share and keep improving. Apply one to replace your launch options (your controls and game stay), or copy its line to paste in front of a launch script. Prefer the ones that work well for you so others find them."
                     : "Save your launch options under a name and switch between them. Share one with the community from here.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = store.message {
                HStack {
                    Text(message)
                    Spacer()
                    Button("OK") { store.message = nil }.buttonStyle(.link)
                }.padding(12).background(mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            if tab == "community" { community } else { mine }
        }
        .task(id: "\(sort.rawValue) \(onlyThisMac)") { await store.load(sort: sort, onlyThisMac: onlyThisMac) }
        .alert("Apply “\(applying?.name ?? "")”?", isPresented: Binding(get: { applying != nil }, set: { if !$0 { applying = nil } })) {
            Button("Apply") { if let c = applying { apply(c) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current launch options are kept under My configs as “Before \(applying?.name ?? "")”. Your game, its folder, the Wine runtime and your controls stay as they are.")
        }
        .alert("Restore “\(restoring?.name ?? "")”?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })) {
            Button("Restore") {
                if let c = restoring {
                    store.save(SavedConfig(name: "Before \(c.name)", from: s.settings, backup: true))
                    s.settings = c.apply(to: s.settings)
                    store.message = "“\(c.name)” is now your launch options."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces your launch options. The current ones are kept as a backup in My configs.")
        }
        .alert("Report “\(reporting?.name ?? "")”", isPresented: Binding(get: { reporting != nil }, set: { if !$0 { reporting = nil } })) {
            TextField("What is wrong?", text: $reportReason)
            Button("Report", role: .destructive) {
                if let c = reporting { Task { await store.report(c, reason: reportReason) } }
                reportReason = ""
            }
            Button("Cancel", role: .cancel) { reportReason = "" }
        } message: {
            Text("Report spam, broken settings or a config that shares something it should not. Configs reported by several players are hidden.")
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if var c = renaming, !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                    c.name = newName.trimmingCharacters(in: .whitespaces)
                    c.backup = false
                    store.update(c)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $sharing) { config in
            ShareConfigSheet(config: config, client: store.client) { id, dropped in
                var c = config
                c.sharedID = id
                store.update(c)
                store.message = "Shared. Others can find it under Community → Newest."
                    + (dropped.isEmpty ? "" : " Left out: " + dropped.joined(separator: ", ") + ".")
                tab = "community"
                sort = .new
                Task { await store.load(sort: .new, onlyThisMac: onlyThisMac) }
            }
        }
    }

    // MARK: Community

    private var community: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Picker("Sort", selection: $sort) {
                    ForEach(CommunitySort.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Toggle("Only Macs like this one", isOn: $onlyThisMac).toggleStyle(.switch)
                    .help("Same GPU family (\(hw.family.map(String.init) ?? "?")) and \(MacHardware.ramGB) GB, or sets for any Mac.")
                Spacer()
                if store.loading { ProgressView().controlSize(.small) }
                Button { Task { await store.load(sort: sort, onlyThisMac: onlyThisMac) } } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Load the newest configs")
            }
            if !store.online {
                Text("The community list cannot be reached, so the built-in configs are shown. Prefer and share need a connection.")
                    .font(.callout).foregroundStyle(.orange)
            }
            if store.configs.isEmpty && !store.loading {
                Panel {
                    Text(onlyThisMac
                         ? "No configs for Macs like this one yet. Turn off “Only Macs like this one” to see all, or share yours from My configs."
                         : "No configs yet.").foregroundStyle(.secondary)
                }
            }
            ForEach(store.configs) { card($0) }
        }
    }

    private func card(_ c: CommunityConfig) -> some View {
        Panel {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(c.name).font(.title3.bold())
                        if c.verified { pill("Maintainer tested", color: .blue) }
                        if c.isNew() { pill("New", color: mint) }
                        if c.mine { pill("Yours", color: .purple) }
                    }
                    Text(byline(c)).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await store.prefer(c) } } label: {
                    Label("\(c.prefers)", systemImage: c.preferred ? "hand.thumbsup.fill" : "hand.thumbsup")
                        .foregroundStyle(c.preferred ? mint : .primary)
                }
                .disabled(!store.online || c.mine)
                .help(c.mine ? "Your own config" : c.preferred ? "You prefer this config. Click to take it back."
                      : "Prefer: tell others this config works well for you. Once per Mac.")
            }
            HStack(spacing: 6) {
                pill(c.chipTag, color: mint)
                pill(c.ramTag, color: .orange)
                if let macos = c.hardware.macos { pill("macOS " + macos, color: .secondary) }
                if let fps = c.fps { pill(String(format: "%g fps", fps), color: .orange) }
            }
            lineBox(c.line)
            if !c.note.isEmpty {
                Text(c.note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button("Apply…") { applying = c }.disabled(s.running)
                    .help(s.running ? "Stop the game first." : "Use these settings for your next launch.")
                copyButton(id: c.id, text: c.line)
                Button("Save to My configs") {
                    store.save(SavedConfig(name: c.name, switches: c.switches))
                    store.message = "Saved “\(c.name)” to My configs."
                }
                Spacer()
                Menu {
                    Button("Copy link") { copy(store.client.link(c.id).absoluteString) }
                    if store.online && !c.mine { Button("Report…") { reporting = c } }
                    if c.mine { Button("Remove from community", role: .destructive) { Task { await store.unshare(c) } } }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
        }
    }

    private func byline(_ c: CommunityConfig) -> String {
        var parts: [String] = []
        if !c.author.isEmpty { parts.append("shared by " + c.author) }
        if let date = c.created {
            parts.append(RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date()))
        }
        parts.append(c.prefers == 1 ? "1 player prefers it" : "\(c.prefers) players prefer it")
        return parts.joined(separator: " · ")
    }

    private func apply(_ c: CommunityConfig) {
        store.save(SavedConfig(name: "Before \(c.name)", from: s.settings, backup: true))
        s.settings = ConfigMapping.apply(c.switches, to: s.settings)
        store.message = "Applied “\(c.name)”. Your previous launch options are in My configs."
    }

    // MARK: My configs

    private var mine: some View {
        VStack(alignment: .leading, spacing: 16) {
            ConfigFiles(s: s)
            Panel {
                Text("Save the current launch options").font(.headline)
                HStack {
                    TextField("Name, e.g. Quiet 720p for travel", text: $saveName).textFieldStyle(.roundedBorder)
                    Button("Save") {
                        store.save(SavedConfig(name: saveName.trimmingCharacters(in: .whitespaces), from: s.settings))
                        saveName = ""
                    }.disabled(saveName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Divider()
                Text("Or paste a line of switches").font(.headline)
                HStack(alignment: .top) {
                    TextField("RAYS='1' WINMAC_OUTPUT='1920x1080' …", text: $importText, axis: .vertical)
                        .lineLimit(1...4).textFieldStyle(.roundedBorder).font(.system(.caption, design: .monospaced))
                    Button("Import") {
                        let switches = SwitchLine.parse(importText)
                        guard !switches.isEmpty else {
                            store.message = "No switches found. Paste KEY='value' pairs such as RAYS='1'."
                            return
                        }
                        let name = "Imported " + Date().formatted(date: .abbreviated, time: .shortened)
                        store.save(SavedConfig(name: name, switches: switches))
                        importText = ""
                    }.disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if store.saved.isEmpty {
                Panel { Text("No saved configs yet.").foregroundStyle(.secondary) }
            }
            ForEach(store.saved) { savedCard($0) }
        }
    }

    private func savedCard(_ c: SavedConfig) -> some View {
        let line = SwitchLine.format(c.switches)
        return Panel {
            HStack(spacing: 8) {
                Text(c.name).font(.title3.bold())
                if c.backup { pill("Backup", color: .orange) }
                if c.sharedID != nil { pill("Shared", color: mint) }
                Spacer()
                Text(c.created.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            lineBox(line.isEmpty ? "Launcher defaults" : line)
            HStack(spacing: 10) {
                Button("Apply…") { restoring = c }.disabled(s.running)
                copyButton(id: c.id.uuidString, text: line).disabled(line.isEmpty)
                Button("Share…") { sharing = c }
                    .disabled(line.isEmpty || c.sharedID != nil || !store.online)
                    .help(c.sharedID != nil ? "Already shared." : "Share with the community.")
                Spacer()
                Menu {
                    Button("Rename…") { newName = c.name; renaming = c }
                    if let id = c.sharedID { Button("Copy community link") { copy(store.client.link(id).absoluteString) } }
                    Button("Delete", role: .destructive) { store.remove(c) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
        }
    }

    // MARK: Pieces

    private func lineBox(_ text: String) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(ink.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    private func copyButton(id: String, text: String) -> some View {
        Button(copiedID == id ? "Copied" : "Copy line") {
            copy(text)
            copiedID = id
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copiedID == id { copiedID = nil } }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text).font(.caption.bold())
            .padding(.horizontal, 9).padding(.vertical, 4)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.4)))
    }
}

// File imports never go through the community switch parser or restore a whole saved config.
private struct ConfigFiles: View {
    @ObservedObject var s: Session
    @State private var pending: ConfigFile.Preview?
    @State private var error: String?
    @State private var exported = false

    var body: some View {
        Panel {
            Text(configText("Graphics configuration", "图形配置")).font(.headline)
            Text(configText("Share the current graphics options as JSON. Paths, controls, Wine and custom switches stay on this Mac.",
                            "通过 JSON 分享当前图形选项。路径、控制设置、Wine 和自定义开关仅保留在本机。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { exportFile() } label: {
                    Label(configText("Export Configuration…", "导出配置…"), systemImage: "square.and.arrow.up")
                }
                Button { importFile() } label: {
                    Label(configText("Import Configuration…", "导入配置…"), systemImage: "square.and.arrow.down")
                }.disabled(s.running)
                if exported {
                    Label(configText("Exported", "已导出"), systemImage: "checkmark").foregroundStyle(mint)
                }
            }
        }
        .sheet(item: $pending) { preview in
            VStack(alignment: .leading, spacing: 16) {
                Text(configText("Preview Changes", "预览更改")).font(.title2.bold())
                Text(configText("Only these graphics options will change. Cancel to keep your current settings.",
                                "仅更改以下图形选项。取消将保留当前设置。"))
                    .foregroundStyle(.secondary)
                if preview.changes.isEmpty {
                    Text(configText("No changes to apply.", "没有需要应用的更改。"))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(preview.changes) { option in
                                Divider()
                                Text(configText(option.name, Self.names[option.id] ?? option.name)).bold()
                                HStack {
                                    Text(label(option, s.settings)).foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                    Text(label(option, preview.settings)).foregroundStyle(mint)
                                }.fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.frame(height: min(350, CGFloat(preview.changes.count) * 72))
                }
                HStack {
                    Spacer()
                    Button(configText("Cancel", "取消"), role: .cancel) { pending = nil }
                        .keyboardShortcut(.cancelAction)
                    Button(configText("Apply Changes", "应用更改")) {
                        pending = nil
                        do { try s.apply(preview) } catch { self.error = error.localizedDescription }
                    }.buttonStyle(Primary()).disabled(s.running || preview.changes.isEmpty)
                }
            }.padding(24).frame(width: 500).background(slate)
        }
        .alert(configText("Configuration error", "配置错误"), isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(configText("OK", "好")) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func exportFile() {
        exported = false
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "WinMac.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ConfigFile.export(s.settings, to: url)
            exported = true
        } catch { self.error = error.localizedDescription }
    }

    private func importFile() {
        exported = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            pending = try ConfigFile.read(url).preview(s.settings, fsrInstalled: s.fsrInstalled, reducedGrid: s.fsrReducedGrid)
        } catch { self.error = error.localizedDescription }
    }

    private static let names = [
        "WINMAC_CONSOLE": "主机型号", "WINMAC_OUTPUT": "输出分辨率", "RAYS": "光照",
        "WINMAC_UPSCALER_MODE": "渲染质量", "WINMAC_FIDELITYFX_METALFX": "超分辨率",
        "WINMAC_METALFX_FG": "帧生成", "WINMAC_METALFX_FG_CLEAN": "运动修正", "WINMAC_METAL_ASPECT_16_9": "宽高比",
        "WINMAC_METAL_PRESENT_FILTER": "缩放滤镜", "WINMAC_METAL_RETINA": "视网膜分辨率",
        "WINMAC_METAL_INIT_PROBE_RAYS": "反射噪点修复", "WINMAC_WAIT_FOR_CULL": "场景闪烁修复",
        "WINMAC_CROWD_DENSITY": "人群密度", "WINMAC_TRAFFIC_DENSITY": "车流密度", "WINMAC_DRAW_SCALE": "绘制距离",
        "WINMAC_DEPTH_OF_FIELD": "景深", "WINMAC_DARK_EDGES": "屏幕暗边", "WINMAC_VIGNETTE": "暗角",
        "WINMAC_HEAT_HAZE": "热浪", "WINMAC_METAL_TEX_MIP_DROP": "跳过的纹理层级"
    ]

    private func label(_ option: Option, _ settings: Settings) -> String {
        guard let value = settings.values[option.id] else {
            let name = option.id == upscaler.id ? settings.upscalerDefault(fsrInstalled: s.fsrInstalled) : option.defaultLabel
            let defaults = ["Series S (default)": "Series S（默认）", "Fit 16:9 (default)": "适应 16:9（默认）",
                            "Balanced (58%)": "均衡（58%）", "FSR 4 Lite (default)": "FSR 4 Lite（默认）",
                            "MetalFX temporal (default)": "MetalFX 时域（默认）", "Game default": "游戏默认", "Automatic": "自动"]
            return configText(name, defaults[name] ?? "默认")
        }
        let name = option.choices.first { $0.0 == value }?.1 ?? value
        if option.id == "WINMAC_OUTPUT" {
            return configText(name, name.replacingOccurrences(of: "(16:10, fills a MacBook screen)", with: "（16:10，铺满 MacBook 屏幕）"))
        }
        return configText(name, ["FSR 4 Lite + pixel fix": "FSR 4 Lite + 像素修正", "FSR 4.1.1 full model": "FSR 4.1.1 完整模型",
                                 "FSR 4.1.1 full, exact math": "FSR 4.1.1 完整模型（精确）", "FSR 4.1.1 full, lossy": "FSR 4.1.1 完整模型（有损）",
                                 "FSR 4 Lite, reduced grid": "FSR 4 Lite（缩小网格）", "FSR 4.1.1 full, reduced grid": "FSR 4.1.1 完整模型（缩小网格）",
                                 "MetalFX temporal": "MetalFX 时域", "MetalFX spatial": "MetalFX 空域",
                                 "On": "开启", "Off": "关闭", "Quality": "质量", "No rays (fill)": "无光追（补光）",
                                 "Hardware rays": "硬件光追", "Compute rays": "计算光追", "Hybrid (experimental)": "混合（实验性）",
                                 "Series X (not tested)": "Series X（未经测试）", "Stretch to fill": "拉伸填满",
                                 "Nearest": "最近邻", "Linear": "线性", "Bilinear": "双线性", "Game": "游戏原生"][name] ?? name)
    }
}

/// Uploads one saved config. Everything here is public, so the note is checked by the server too.
struct ShareConfigSheet: View {
    let config: SavedConfig
    let client: CommunityClient
    let onShared: (String, [String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("communityAuthor") private var author = ""
    @State private var name = ""
    @State private var note = ""
    @State private var fps = ""
    @State private var scope = 0
    @State private var sending = false
    @State private var error: String?

    private var hardware: CommunityConfig.Hardware {
        var hw = MacHardware.hardware
        if scope >= 1 { hw.chip = nil; hw.family = nil }
        if scope == 2 { hw.ramGB = nil }
        return hw
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Share with the community").font(.title2.bold())
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            TextField("Your name (optional)", text: $author).textFieldStyle(.roundedBorder)
            TextField("What it is good for, what you measured (optional)", text: $note, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Average fps (optional)", text: $fps).textFieldStyle(.roundedBorder).frame(width: 190)
                Picker("Suggest for", selection: $scope) {
                    Text("\(MacHardware.chipName) · \(MacHardware.ramGB) GB").tag(0)
                    Text("Any Mac with \(MacHardware.ramGB) GB").tag(1)
                    Text("Any Mac").tag(2)
                }.fixedSize()
            }
            Text(SwitchLine.format(config.switches))
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(ink.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            Text("Shared publicly with macOS \(MacHardware.macOS). Controls, folders and paths are never shared. Do not add links, file hashes or build numbers: the server refuses them.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Share") { Task { await send() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sending || name.trimmingCharacters(in: .whitespaces).count < 3)
            }
        }
        .padding(24).frame(width: 560)
        .onAppear { if name.isEmpty { name = config.backup ? "" : config.name } }
    }

    private func send() async {
        sending = true
        defer { sending = false }
        let measured = Double(fps.replacingOccurrences(of: ",", with: "."))
        if !fps.isEmpty && measured == nil {
            error = "Enter the frame rate as a number, or leave it empty."
            return
        }
        do {
            let result = try await client.upload(.init(
                name: name.trimmingCharacters(in: .whitespaces), author: author.trimmingCharacters(in: .whitespaces),
                note: note, fps: measured, hardware: hardware, switches: config.switches))
            onShared(result.id, result.dropped ?? [])
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
