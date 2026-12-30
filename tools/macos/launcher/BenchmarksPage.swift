// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import Charts
import SwiftUI

@MainActor
final class BenchmarkStoreModel: ObservableObject {
    @Published var scenes: [SceneInfo] = []
    @Published var runs: [BenchmarkRun] = []
    @Published var online = true
    @Published var loading = false
    @Published var busy: String?
    @Published var message: String?
    @Published var a: String?
    @Published var b: String?
    /// A key for tests with a server of one's own; players get the maintainer's.
    let client = SceneClient(signers: ProcessInfo.processInfo.environment["WINMAC_SCENE_SIGNERS"].map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent("tools/macos/launcher/release-signers.txt"))

    func load() async {
        reload()
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            scenes = try await client.list()
            online = true
        } catch { online = false }
    }

    func reload() {
        runs = BenchmarkStore.runs()
        let scored = runs.filter(\.result.scored)
        if !runs.contains(where: { $0.id == a }) { a = scored.first?.id }
        if !runs.contains(where: { $0.id == b }) || a == b {
            let first = scored.first { $0.id == a }
            b = scored.first { $0.id != a && $0.result.scene?.id == first?.result.scene?.id }?.id ?? scored.first { $0.id != a }?.id
        }
    }

    func fetch(_ scene: SceneInfo) async {
        busy = scene.id
        defer { busy = nil }
        do { _ = try await client.fetch(scene) } catch { message = error.localizedDescription }
    }

    func remove(_ run: BenchmarkRun) {
        do { try FileManager.default.trashItem(at: run.folder, resultingItemURL: nil) } catch { message = error.localizedDescription }
        reload()
    }
}

struct BenchmarksPage: View {
    @ObservedObject var s: Session
    let open: (Page) -> Void
    @StateObject private var store = BenchmarkStoreModel()
    @State private var starting: SceneInfo?
    @State private var name = ""
    /// The run to share. The sheet is made from this value itself: shown by a separate flag, it was built before the
    /// value was there, and came up as an empty box that could not be closed.
    @State private var sharing: Shared?
    @AppStorage("benchmarkInspector") private var inspector = true

    private struct Shared: Identifiable {
        let config: SavedConfig
        let result: CommunityClient.Measured
        var id: UUID { config.id }
    }

    private func run(_ id: String?) -> BenchmarkRun? { store.runs.first { $0.id == id } }

    var body: some View {
        SidePanel(title: L("Comparison"), shown: $inspector, width: 320) {
            GeometryReader { space in
                page(wide: space.size.width > 620)
            }
        } side: { comparison }
        .toolbar {
            ToolbarItem {
                Button { Task { await store.load() } } label: { Label(L("Look for new scenes"), systemImage: "arrow.clockwise") }
                    .disabled(store.loading).help(L("Look for new scenes"))
            }
            ToolbarItem {
                Button { inspector.toggle() } label: { Label(L("Comparison"), systemImage: "sidebar.right") }
                    .help(inspector ? L("Hide the comparison") : L("Show the comparison"))
            }
        }
        .task { await store.load() }
        .onChange(of: s.benchmarking) {
            guard !s.benchmarking else { return }
            let before = Set(store.runs.map(\.id))
            store.reload()
            // The new run is A, and what was A before is what it is compared with.
            if let new = store.runs.first(where: { !before.contains($0.id) }) {
                if new.result.scored { store.b = store.a; store.a = new.id }
                else { store.message = LF("The run got no score: %@", (new.result.reasons ?? ["it was stopped"]).map(BenchmarkProgress.diagnostic).joined(separator: ". ")) }
            } else if !s.benchmarkStopped {
                // The runner says why in its last line, for example that the scene's signature is wrong.
                let why = s.output.split(whereSeparator: \.isNewline).last { !$0.hasPrefix("PHASE") && !$0.hasPrefix("PROGRESS") }
                store.message = LF("The benchmark did not run. %@", why.map { BenchmarkProgress.diagnostic(String($0)) } ?? L("The log says more."))
            }
        }
        .alert(LF("Play “%@”?", starting?.name ?? ""), isPresented: Binding(get: { starting != nil }, set: { if !$0 { starting = nil } })) {
            TextField(L("Name of this run"), text: $name)
            Button(L("Start")) { if let scene = starting { start(scene) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(LF("The game starts with your settings, plays the scene by itself and closes. Allow about %@ minutes, and leave the keyboard and mouse alone. Your saves stay untouched.", String(max(3, (starting?.seconds ?? 60) / 60 + 3))))
        }
        .sheet(item: $sharing) { shared in
            ShareConfigSheet(config: shared.config, client: CommunityClient(), measured: shared.result) { _, _ in
                store.message = L("Shared with its result. You find it under Configs.")
            }
        }
    }

    private func page(wide: Bool) -> some View {
        PageBody {
            if let message = store.message {
                HStack { Text(message).wraps(); Spacer(); Button(L("OK")) { store.message = nil } }
                    .padding(12).background(warning.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            }
            if s.benchmarking { running } else { scenes }
            results(wide: wide)
        }
    }

    // MARK: Scenes

    private var ready: Bool { !s.running && !s.needsSetup && !s.settings.exe.isEmpty }

    @ViewBuilder private var scenes: some View {
        Text(L("The same drive every time, so you see what a setting really costs. Runs use a private copy of your saves."))
            .foregroundStyle(.secondary).wraps()
        if s.needsSetup || s.settings.exe.isEmpty {
            HStack {
                Label(s.needsSetup ? L("Finish the setup first.") : L("Choose your game first."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(warning)
                Button(L("Open Setup")) { open(.setup) }
            }
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12, alignment: .top)], spacing: 12) {
            ForEach(store.scenes) { scene in
                let here = store.client.has(scene)
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text(scene.name).font(.headline); Spacer(); if here { Tag(L("Ready"), color: mint) } }
                    if let detail = scene.detail, !detail.isEmpty { Text(detail).font(.callout).wraps() }
                    Text(scene.facts).font(.callout).foregroundStyle(.secondary).wraps()
                    Spacer(minLength: 0)
                    if store.busy == scene.id { ProgressView().controlSize(.small) }
                    else if here { Button(L("Run with my settings…")) { name = suggestion; starting = scene }.buttonStyle(Primary()).disabled(!ready) }
                    else { Button(L("Get this scene")) { Task { await store.fetch(scene) } } }
                }.padding(16).frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading).card()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(store.scenes.isEmpty ? (store.loading ? L("Looking for scenes…") : store.online ? L("No scenes yet") : L("The server does not answer")) : L("More scenes")).font(.headline)
                Text(L("New scenes come from the WinMac server without an update of the app. A scene is a route, a time and the weather. It never holds game files."))
                    .font(.callout).foregroundStyle(.secondary).wraps()
            }.padding(16).frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }
    }

    /// What the run is about, from the goal or the title of the settings.
    private var suggestion: String { Goal.current(s.settings)?.name ?? ConfigTitle.of(ConfigMapping.switches(from: s.settings)) }

    private func start(_ scene: SceneInfo) {
        do { s.startBenchmark(scene: try store.client.ready(scene), name: name.isEmpty ? suggestion : name) }
        catch { store.message = error.localizedDescription }
    }

    private var running: some View {
        let progress = BenchmarkProgress(output: s.output)
        return Panel {
            Text(L("The benchmark is running")).font(.headline)
            Text(progress.text).wraps()
            if let fraction = progress.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            HStack {
                Button(L("Stop")) { s.stopBenchmark() }
                Button(L("View the log")) { open(.log) }.buttonStyle(.link)
            }
        }
    }

    // MARK: Results

    @ViewBuilder private func results(wide: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Heading(L("Results"))
            Spacer()
            if !store.runs.isEmpty { Text(L("Choose A and B to compare two runs")).font(.callout).foregroundStyle(.secondary) }
        }
        if store.runs.isEmpty {
            Text(L("No runs yet. Your results stay on this Mac until you share one.")).foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(store.runs.prefix(40)) { run in
                    if run.id != store.runs.first?.id { Divider().padding(.leading, 16) }
                    row(run, wide: wide)
                }
            }.card()
        }
    }

    private func row(_ run: BenchmarkRun, wide: Bool) -> some View {
        let r = run.result
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.name ?? L("Run")).fontWeight(.medium).lineLimit(1)
                Text([r.scene?.name ?? r.scene?.id, r.date?.formatted(.dateTime.day().month(.abbreviated).hour().minute())].compactMap { $0 }.joined(separator: ", "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if r.scored {
                number(r.fps, "fps", bold: true)
                if wide {
                    number(r.windows?.fps_min, L("slowest 5 s"))
                    number(r.windows?.gpu_ms_mean, L("GPU ms"))
                }
                Picker(L("Compare"), selection: Binding(
                    get: { store.a == run.id ? "a" : store.b == run.id ? "b" : "" },
                    set: { value in
                        if value == "a" { if store.b == run.id { store.b = store.a }; store.a = run.id }
                        if value == "b" { if store.a == run.id { store.a = store.b }; store.b = run.id }
                    })) { Text("A").tag("a"); Text("B").tag("b") }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 74).accessibilityLabel(LF("Compare %@ as A or B", r.name ?? L("run")))
            } else {
                Tag(L("No score"), color: warning).help((r.reasons ?? []).map(BenchmarkProgress.diagnostic).joined(separator: "\n"))
            }
            Menu {
                Button(L("Use its settings")) { use(run) }.disabled(s.running || r.switches == nil)
                Button(L("Share it with its result…")) { share(run) }.disabled(!r.scored || r.switches == nil || r.scene?.version == nil)
                Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([run.folder]) }
                Divider()
                Button(L("Move to the Trash"), role: .destructive) { store.remove(run) }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel(LF("More for %@", r.name ?? L("this run")))
        }.padding(.horizontal, 16).padding(.vertical, 9)
    }

    private func number(_ value: Double?, _ label: String, bold: Bool = false) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(value.map { String(format: "%.1f", $0) } ?? "–").fontWeight(bold ? .bold : .regular).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(width: 72, alignment: .trailing).accessibilityElement(children: .combine)
    }

    private func use(_ run: BenchmarkRun) {
        guard let switches = run.result.switches else { return }
        SavedConfigs().add(SavedConfig(before: run.result.name ?? "a benchmark", from: s.settings, localizeLabel: run.result.name == nil))
        s.settings = ConfigMapping.apply(switches, to: s.settings)
        store.message = LF("You now play with the settings of “%@”. Your earlier ones are in Configs → My configs.", run.result.name ?? L("this run"))
    }

    private func share(_ run: BenchmarkRun) {
        let r = run.result
        guard let switches = r.switches, let fps = r.fps, let scene = r.scene, let version = scene.version else { return }
        sharing = Shared(config: SavedConfig(name: r.name ?? "", switches: switches),
                   result: .init(scene: scene.id, sceneVersion: version, fps: fps, low: r.windows?.fps_min, p99: r.windows?.p99_ms_median,
                         gpuMs: r.windows?.gpu_ms_mean, hitches: r.windows?.hitches, seconds: r.duration_s ?? scene.seconds))
    }

    // MARK: Comparison

    private static let colors: KeyValuePairs<String, Color> = ["A": Color(red: 0.12, green: 0.65, blue: 0.5), "B": Color(red: 0.85, green: 0.47, blue: 0.17)]

    @ViewBuilder private var comparison: some View {
        ScrollView {
            if let a = run(store.a), let b = run(store.b) {
                let verdict = Comparison(a: a, b: b)
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verdict.title).font(.title3.bold())
                        Text(verdict.detail).foregroundStyle(.secondary).wraps()
                    }
                    Text(LF("A is “%@”. B is “%@”.", a.result.name ?? L("run"), b.result.name ?? L("run"))).wraps()
                    BenchmarkChart(a: a, b: b, colors: Self.colors)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                        GridRow { Text(""); Text("A").bold(); Text("B").bold() }
                        figures(L("Frames per second"), a.result.fps, b.result.fps, "%.1f")
                        figures(L("Slowest 5 seconds"), a.result.windows?.fps_min, b.result.windows?.fps_min, "%.1f")
                        figures(L("Slowest 1% of frames"), a.result.windows?.p99_ms_median, b.result.windows?.p99_ms_median, "%.0f ms")
                        figures(L("GPU time"), a.result.windows?.gpu_ms_mean, b.result.windows?.gpu_ms_mean, "%.1f ms")
                        figures(L("Hitches"), a.result.windows?.hitches.map(Double.init), b.result.windows?.hitches.map(Double.init), "%.0f")
                    }.font(.callout)
                    Divider()
                    differences(a, b)
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(L("Run a scene twice, once with a setting changed, and the two results are compared here."))
                    .foregroundStyle(.secondary).wraps().padding(18)
            }
        }
    }

    private func figures(_ name: String, _ a: Double?, _ b: Double?, _ format: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(a.map { String(format: format, $0) } ?? "–").monospacedDigit()
            Text(b.map { String(format: format, $0) } ?? "–").monospacedDigit()
        }
    }

    @ViewBuilder private func differences(_ a: BenchmarkRun, _ b: BenchmarkRun) -> some View {
        if let one = a.result.switches, let two = b.result.switches {
            let list = ConfigFacts.changes(applying: one, to: ConfigMapping.apply(two, to: Settings()), in: .app)
            Text(list.isEmpty ? L("Both used the same settings") : L("What A changed")).font(.headline)
            ForEach(list) { change in
                VStack(alignment: .leading, spacing: 1) {
                    Text(change.name).foregroundStyle(.secondary)
                    Text(LF("%@, instead of %@", change.to, change.from))
                }.font(.callout).help(change.id)
            }
            let menu = a.result.menuDifferences(from: b.result)
            if !menu.isEmpty {
                Text(L("In the F10 menu, A had")).font(.headline)
                ForEach(menu, id: \.self) { Text($0).font(.callout).wraps() }
            }
            if a.result.app_version != b.result.app_version {
                Text(LF("The runs are of different WinMac versions: %@ and %@.", a.result.app_version ?? L("unknown"), b.result.app_version ?? L("unknown")))
                    .font(.callout).foregroundStyle(warning).wraps()
            }
        } else {
            Text(L("An older result does not hold its settings.")).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// The frame rate through the scene. The pointer shows both values of a moment.
private struct BenchmarkChart: View {
    let a: BenchmarkRun
    let b: BenchmarkRun
    let colors: KeyValuePairs<String, Color>
    @State private var at: Double?

    private func near(_ run: BenchmarkRun, _ t: Double) -> Double? { run.points.min { abs($0.t - t) < abs($1.t - t) }?.fps }

    var body: some View {
        let all = (a.points + b.points).map(\.fps)
        if all.count > 2 {
            VStack(alignment: .leading, spacing: 6) {
                Text(at.map { t in LF("At %@ s: A %@, B %@ fps", String(format: "%.0f", t),
                    String(format: "%.1f", near(a, t) ?? 0), String(format: "%.1f", near(b, t) ?? 0)) } ?? L("Frames per second through the scene"))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Chart {
                    ForEach([("A", a), ("B", b)], id: \.0) { label, run in
                        ForEach(run.points, id: \.t) { point in
                            LineMark(x: .value(L("Seconds"), point.t), y: .value(L("Frames per second"), point.fps), series: .value(L("Run"), label))
                                .foregroundStyle(by: .value(L("Run"), label)).lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                        }
                    }
                    if let at { RuleMark(x: .value(L("Seconds"), at)).foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1)) }
                }
                .chartForegroundStyleScale(colors)
                .chartYScale(domain: ((all.min() ?? 0) - 1).rounded(.down)...((all.max() ?? 60) + 1).rounded(.up))
                .chartXSelection(value: $at)
                .chartXAxisLabel(L("Seconds"))
                .frame(height: 170)
                .accessibilityLabel(L("Frame rate of runs A and B through the scene"))
            }
        }
    }
}
