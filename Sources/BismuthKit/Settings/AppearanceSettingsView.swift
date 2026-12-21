// Adapted from Alloy Sources/AlloyKit/SettingsView.swift at c0b3276
import MetalUI

/// The Appearance tab: the Glass switch. Off draws solid controls and an opaque window and islands, which is lighter on battery
/// and GPU. `BISMUTH_GLASS=0` forces it off for the launch, and the switch is disabled with a note saying so.
struct AppearanceSettingsView: Component {
    let app: AppModel

    static let note = "Off is lighter on battery and GPU."
    static let forcedOffNote = "Glass is off for this launch (BISMUTH_GLASS=0)."

    var content: some ElementGroup {
        let app = app
        let forcedOff = !AppearanceStyle.glassEnabledAtLaunch
        let glass = Binding(get: { app.appearance.glass }, set: { app.setGlass($0) })
        let hidePictures = Binding(get: { app.hideToolPicturesInNewChats }, set: { app.setHideToolPicturesInNewChats($0) })
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(8)) {
                Toggle(isOn: glass) { Text("Glass").font(size: 13) }
                    .disabled(forcedOff)
                    .accessibilityIdentifier("settings-appearance-glass")
                Text(verbatim: forcedOff ? Self.forcedOffNote : Self.note).font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-appearance-glass-note")
                Toggle(isOn: hidePictures) { Text("Start new chats with pictures from tools hidden").font(size: 13) }
                    .accessibilityIdentifier("settings-appearance-hide-tool-pictures")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Pixels(14))
        }
    }
}
