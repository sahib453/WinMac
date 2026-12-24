import AppKit

/// The displays connected now, for the Preferred display menu (Launch.swift). Each is named as macOS names it and
/// identified by its UUID, which macOS keeps for the same monitor across reconnections and restarts; the game
/// (crates/winmac-hle/src/display_target.rs) reads the same UUID through the Metal bridge.
enum Displays {
    static func connected() -> [ConnectedDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = CGDirectDisplayID(number.uint32Value)
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let text = CFUUIDCreateString(nil, uuid) as String? else { return nil }
            return ConnectedDisplay(uuid: text.uppercased(), name: screen.localizedName, builtin: CGDisplayIsBuiltin(id) != 0)
        }
    }
}
