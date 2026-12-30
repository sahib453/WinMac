// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import GameController
import SwiftUI

struct PlayPage: View {
    @ObservedObject var s: Session
    let open: (Page) -> Void
    @AppStorage("shaderAdviceSeen") private var adviceSeen = false
    @AppStorage("hdrAdviceSeen") private var hdrSeen = false
    @State private var hdrAdvice = false
    @State private var hdrScreen = false
    @State private var advice = false
    @State private var kept: String?
    @State private var apps: [OpenApp] = []
    @State private var showApps = false
    @State private var controllers = 0

    private let ram = MacHardware.ramGB
    private var recommended: (goal: Goal, why: String) {
        Goal.recommended(chips: Catalogue.app.chips, family: MacHardware.familyNumber, ram: ram, fanless: MacHardware.fanless)
    }

    var body: some View {
        PageBody {
            hero.alert(HDRAdvice.title, isPresented: $hdrAdvice) {
                Button(L("Turn on HDR")) { answerHDR(true, thenPlay: true) }
                Button(L("Play without HDR")) { answerHDR(false, thenPlay: true) }
                Button(L("Cancel"), role: .cancel) {}
            } message: { Text(HDRAdvice.text + "\n\n" + HDRAdvice.later) }
            if wantsHDR { hdrCard }
            goals
            HStack(alignment: .top, spacing: 14) {
                checks
                tips
            }
        }
        .task { await look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await look() } }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in count() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in count() }
        .alert(L("Before the first start"), isPresented: $advice) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Start game")) { adviceSeen = true; s.start() }
        } message: { Text(shaderAdvice) }
        .sheet(isPresented: $showApps) { OpenAppsSheet(apps: apps) { Task { await look() } } }
    }

    private func count() { controllers = GCController.controllers().count }

    private func look() async {
        count()
        hdrScreen = NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
        let list = OpenApps.running()
        apps = await Task.detached { OpenApps.large(list) }.value
    }

    private var game: String {
        s.settings.exe.isEmpty ? L("Choose your game")
            : URL(fileURLWithPath: s.settings.exe).deletingPathExtension().lastPathComponent
    }

    private func play() {
        if s.running { open(.log) }
        else if s.needsSetup { open(.setup) }
        else if s.settings.exe.isEmpty { s.choose("exe") }
        else if let issue = s.settings.problem(root: root) { s.error = issue }
        else if wantsHDR { hdrAdvice = true }
        else if adviceSeen { s.start() }
        else { advice = true }
    }

    /// HDR is offered until the player has answered, or has chosen about HDR in Settings or in the game.
    private var wantsHDR: Bool {
        !hdrSeen && !s.running && !s.needsSetup && !s.settings.exe.isEmpty
            && HDRAdvice.wanted(s.settings, f10: s.f10, chips: Catalogue.app.chips, family: MacHardware.familyNumber, screen: hdrScreen)
    }

    private func answerHDR(_ on: Bool, thenPlay: Bool = false) {
        hdrSeen = true
        if on { s.settings.choose("WINMAC_HDR", "1") }
        // The next question can only show once this one has closed.
        if thenPlay { DispatchQueue.main.async { play() } }
    }

    private var hdrCard: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "sun.max.fill").font(.title2).foregroundStyle(mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(HDRAdvice.title).font(.headline)
                Text(HDRAdvice.text).wraps()
                Text(HDRAdvice.later).font(.callout).foregroundStyle(.secondary).wraps()
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 8) {
                Button(L("Turn on HDR")) { answerHDR(true) }.buttonStyle(.borderedProminent).tint(mint)
                Button(L("No, thanks")) { answerHDR(false) }.buttonStyle(.link)
            }.fixedSize()
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 0)
            Text(game).font(.system(size: 34, weight: .bold)).lineLimit(1).truncationMode(.middle).foregroundStyle(.white)
            Text(s.running ? s.status : s.needsSetup ? L("Finish the setup first. It is a one-time job.")
                 : s.settings.exe.isEmpty ? L("WinMac plays a copy of the game that you own.")
                 : Goal.current(s.settings).map { LF("Ready to play with the goal “%@”.", L($0.name)) }
                    ?? L("Ready to play with your own settings."))
                .foregroundStyle(.white.opacity(0.85))
            HStack(spacing: 14) {
                Button(action: play) {
                    Label(s.running ? L("View log") : s.needsSetup ? L("Set up WinMac") : s.settings.exe.isEmpty ? L("Choose .exe") : L("Play"),
                          systemImage: s.running ? "text.alignleft" : s.needsSetup ? "arrow.down.circle" : s.settings.exe.isEmpty ? "folder.fill" : "play.fill")
                }.buttonStyle(Primary()).keyboardShortcut(.return, modifiers: .command)
                if !s.settings.exe.isEmpty && !s.running {
                    Button(L("Change game…")) { s.choose("exe") }.buttonStyle(.plain).foregroundStyle(.white.opacity(0.9))
                }
            }.padding(.top, 4)
        }
        .environment(\.colorScheme, .dark)
        .padding(24).frame(maxWidth: .infinity, minHeight: 230, alignment: .leading)
        .background(Skyline()).clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var goals: some View {
        let current = Goal.current(s.settings)
        let pick = recommended
        let own = ConfigFacts.own(s.settings, in: .app)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Heading(L("How should it run?"))
                Spacer()
                Button(L("Change single settings")) { open(.settings) }.buttonStyle(.link)
            }
            if current == nil { ownCard(own) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 4), spacing: 12) {
                ForEach(Goal.all) { goal in
                    let on = goal == current
                    let small = ram < goal.minGB
                    Button { choose(goal, current: current) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L(goal.name)).font(.headline)
                                Spacer(minLength: 4)
                                if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(mint) }
                            }
                            Text(L(goal.detail)).font(.callout).foregroundStyle(.secondary).wraps()
                            Spacer(minLength: 0)
                            if goal == pick.goal { Tag(L("Recommended"), color: mint) }
                            else if small { Tag(LF("Needs %@ GB", String(goal.minGB)), color: warning) }
                        }
                        .padding(14).frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
                        .contentShape(Rectangle()).card(selected: on)
                    }
                    .buttonStyle(.plain).disabled(s.running || small).opacity(small ? 0.6 : 1)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            // A goal decides nine settings. What the player changed besides them stays, and is said here.
            if let current, !own.others.isEmpty {
                HStack(spacing: 8) {
                    Tag(own.others.count == 1 ? L("1 setting of your own") : LF("%@ settings of your own", String(own.others.count)), color: mint)
                    Text(LF("on top of %@: %@", L(current.name), Self.names(own.others))).font(.callout).lineLimit(1).truncationMode(.tail)
                }.help(own.others.map(\.name).joined(separator: ", "))
            }
            F10Note(s: s, wins: s.f10Wins().filter { !ConfigMapping.personal.contains($0.id) })
            Text(kept ?? pick.why).font(.callout).foregroundStyle(.secondary).wraps()
        }
    }

    private static func names(_ list: [SettingChange]) -> String {
        list.prefix(3).map(\.name).joined(separator: ", ") + (list.count > 3 ? LF(" and %@ more", String(list.count - 3)) : "")
    }

    /// Shown, as chosen, while the settings are none of the goals: else nothing here would say what the game runs with.
    private func ownCard(_ own: (goal: [SettingChange], others: [SettingChange])) -> some View {
        let all = own.goal + own.others
        return Button { open(.settings) } label: {
            HStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(mint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(L("Your own settings")).font(.headline)
                        Tag(L("In use"), color: mint)
                    }
                    Text(ConfigTitle.of(ConfigMapping.switches(from: s.settings))).font(.callout)
                    if !all.isEmpty {
                        Text(all.count == 1 ? LF("1 setting is not at the default: %@", Self.names(all))
                             : LF("%@ settings are not at the default: %@", String(all.count), Self.names(all)))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Text(L("Change")).foregroundStyle(mint)
                Image(systemName: "chevron.right").foregroundStyle(mint).accessibilityHidden(true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).card(selected: true)
        }
        .buttonStyle(.plain).help(all.map { "\($0.name): \($0.to)" }.joined(separator: "\n")).accessibilityAddTraits(.isSelected)
    }

    /// Choosing a goal replaces nine settings. A mix of the player's own is kept under Configs first.
    private func choose(_ goal: Goal, current: Goal?) {
        guard goal != current else { return }
        let own = current == nil && Goal.managed.contains { s.settings.values[$0] != nil }
        if own { SavedConfigs().add(SavedConfig(before: goal.name, from: s.settings, localizeLabel: true)) }
        s.settings = goal.apply(to: s.settings, ram: ram)
        kept = own ? LF("Your own settings are kept in Configs → My configs as “Before %@”.", L(goal.name)) : nil
    }

    private func check(_ text: String, good: Bool = true, symbol: String? = nil) -> some View {
        Label {
            Text(text).wraps()
        } icon: {
            Image(systemName: symbol ?? (good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")).foregroundStyle(good ? mint : warning)
        }
    }

    private var checks: some View {
        Panel(spacing: 10) {
            Text(L("Before you play")).font(.headline)
            if s.needsSetup {
                check(L("The engine is not installed yet"), good: false)
            } else {
                check(L("The engine is ready"))
                check(s.fsrInstalled ? L("FSR 4 upscaler is installed") : L("MetalFX upscales. FSR 4 is an optional part"),
                      symbol: s.fsrInstalled ? nil : "info.circle")
            }
            check(controllers == 0 ? L("No controller connected. Keyboard and mouse work") : controllers == 1 ? L("Controller connected") : LF("%@ controllers connected", String(controllers)),
                  symbol: controllers == 0 ? "keyboard" : nil)
            // While the game runs it is itself the largest of them.
            if !s.running, let largest = apps.first {
                check(apps.count == 1 ? LF("%@ uses %@ of memory", largest.name, largest.size)
                      : LF("%@ open apps use %@ of memory", String(apps.count),
                           OpenApp(id: 0, name: "", bytes: apps.map(\.bytes).reduce(0, +)).size), good: false)
                Button(L("Review open apps…")) { showApps = true }
            }
        }
    }

    private var tips: some View {
        Panel(spacing: 10) {
            Text(L("In the game")).font(.headline)
            if s.settings.values["WINMAC_SETTINGS_MENU"] != "0" { tip("F10", L("Quick settings. On a MacBook, fn + F10")) }
            tip("F6", L("Frees the mouse. Click the window to catch it again"))
            tip(L("View + Menu"), L("Quick settings on a controller"))
            Text(L("Quit from the game’s own menu, or close its window.")).font(.callout).foregroundStyle(.secondary).wraps()
        }
    }

    private func tip(_ key: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Tag(key, color: .primary)
            Text(text).font(.callout).wraps()
        }
    }
}

private struct OpenAppsSheet: View {
    let apps: [OpenApp]
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Make room for the game")).font(.title2.bold())
            Text(MacHardware.ramGB <= 16
                 ? LF("The game needs most of this Mac’s %@ GB. Quit what you do not need. Each app can still ask you to save.", String(MacHardware.ramGB))
                 : L("These apps use more than 1 GB each. Quit what you do not need. Each app can still ask you to save."))
                .foregroundStyle(.secondary).wraps()
            if apps.isEmpty { Text(L("No large apps are open now.")) }
            ForEach(apps) { app in
                HStack {
                    Text(app.name)
                    Spacer()
                    Text(app.size).monospacedDigit().foregroundStyle(.secondary)
                    Button(L("Quit")) {
                        OpenApps.quit(app)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: refresh)
                    }.accessibilityLabel(LF("Quit %@", app.name))
                }
            }
            HStack {
                Spacer()
                Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 440)
    }
}
