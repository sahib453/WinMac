import SwiftUI

struct Controls: View {
    let settings: Settings
    @State private var editing = false

    var body: some View {
        Panel {
            if settings.xboxLayout {
                Text(L("Xbox controls")).font(.headline)
                Text(L("Shift or Enter → A    •    R or Backspace → B    •    Space → X    •    F → Y"))
                Text(L("WASD moves, arrows use the D-pad and the mouse controls the right stick. F8 or Option + Esc releases the mouse. F10 shows all keys."))
                Text(L("Your custom mappings are saved and will apply again when you switch back to PC."))
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(L("Button mappings")).font(.headline)
                    Spacer()
                    Button(L("View and edit…")) { editing = true }
                        .sheet(isPresented: $editing) { BindingEditor(settings: settings) }
                }
                if settings.values["WINMAC_KEYMAP"] != "legacy" {
                    Text(L("WASD drives. Use the arrows to navigate the phone and Backspace to go back."))
                }
                Text(L("Click the game window to capture the mouse. F6 or Option + Esc releases it. Open settings with F10 or View + Menu."))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct BindingEditor: View {
    let settings: Settings
    @Environment(\.dismiss) var dismiss
    @State private var model: Bindings?
    @State private var error = ""
    @State private var controller = false
    @State private var search = ""

    private static let labels = [
        "sprint": "Jump (A)", "jump": "Melee / climb (X)", "crouch": "Sprint (L3)",
        "reload": "Crouch / reload (B)", "enter_vehicle": "Enter / exit vehicle (Y)",
        "focus": "Both stick buttons", "spin": "Hotwire", "shoot_key": "Shoot", "aim_key": "Aim",
        "right_stick_mouse": "Mouse as right stick", "interact": "Interact (D-pad right)",
        "drive_gas": "Extra gas key", "drive_brake": "Extra brake key",
        "drive_left": "Extra steer left key", "drive_right": "Extra steer right key",
        "menu": "Pause / back", "cancel": "Back / cancel (B)", "view": "View / map"
    ]
    private static let symbols = [
        "A": "A / ✕", "B": "B / ◯", "X": "X / □", "Y": "Y / △", "LB": "LB / L1",
        "RB": "RB / R1", "MENU": "Menu / Options", "VIEW": "View / Create",
        "UP": "D-pad up", "DOWN": "D-pad down", "LEFT": "D-pad left", "RIGHT": "D-pad right"
    ]

    func label(_ key: String) -> String {
        if key.hasPrefix("pad_") {
            let button = key.dropFirst(4).uppercased()
            return Self.symbols[button] ?? button
        }
        return Self.labels[key] ?? key.replacingOccurrences(of: "_", with: " ").capitalized
    }

    @ViewBuilder
    func row(_ key: String, _ map: Bindings) -> some View {
        let selection = Binding<String>(get: { model?.values[key] ?? "" }, set: { model?.values[key] = $0 })
        HStack {
            Text(L(label(key)))
            Spacer()
            if controller {
                Picker(L(label(key)), selection: selection) {
                    ForEach(map.buttons, id: \.self) { Text(L(Self.symbols[$0] ?? $0)).tag($0) }
                    Text(L("Unbound")).tag("NONE")
                }.labelsHidden().frame(width: 175)
            } else {
                if !map.valid(key) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        .accessibilityLabel(LF("Check the binding for %@", L(label(key))))
                }
                TextField(L("Keys"), text: selection).textFieldStyle(.roundedBorder).frame(width: 175)
                    .accessibilityLabel(L(label(key)))
            }
            Button { model?.values[key] = map.defaults[key] } label: { Image(systemName: "arrow.counterclockwise") }
                .help(LF("Restore %@", map.defaults[key] ?? ""))
                .accessibilityLabel(LF("Restore %@", L(label(key)))).disabled(map.values[key] == map.defaults[key])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Button mappings")).font(.title2.bold())
            if let map = model {
                Picker(L("Device"), selection: $controller) {
                    Text(L("Keyboard & mouse")).tag(false)
                    Text(L("Controller")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().onChange(of: controller) { search = "" }
                Text(controller
                     ? L("Choose what each physical button sends to the game. All connected pads share this layout. Prompts show the game button.")
                     : L("Use the PC layout. Separate keys with commas or type NONE to unbind. MOUSE1, MOUSE2 and MOUSE3 mean left, right and middle click."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField(L("Filter actions or buttons"), text: $search).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(map.actions.filter { $0.hasPrefix("pad_") == controller }, id: \.self) { key in
                            if search.isEmpty || label(key).localizedCaseInsensitiveContains(search)
                                || L(label(key)).localizedCaseInsensitiveContains(search)
                                || (map.values[key] ?? "").localizedCaseInsensitiveContains(search) {
                                row(key, map)
                            }
                        }
                    }.padding(4)
                }
                Divider()
                if let bad = map.changed.first(where: { !map.valid($0) }) {
                    Text(LF("Check the binding for %@", L(label(bad)))).foregroundStyle(.orange)
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Text(L("Changes apply on the next launch.")).foregroundStyle(.secondary)
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if let map = model {
                    Button(L("Save")) {
                        do { try map.save(); dismiss() }
                        catch CocoaError.fileWriteFileExists { error = L("The file changed. Reopen the editor to reload it.") }
                        catch { self.error = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction).disabled(map.changed.isEmpty || !map.changed.allSatisfy(map.valid))
                }
            }
        }.padding(24).frame(width: 560, height: 550).onAppear {
            do { model = try Bindings(root: root, environment: settings.process(root: root).environment ?? [:]) }
            catch { self.error = error.localizedDescription }
        }
    }
}
