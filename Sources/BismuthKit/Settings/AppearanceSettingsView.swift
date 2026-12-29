// Adapted from Alloy Sources/AlloyKit/SettingsView.swift at c0b3276
import MetalUI

/// The Appearance tab: the Glass switch. Off draws solid controls and an opaque window and islands, which is lighter on battery
/// and GPU. `BISMUTH_GLASS=0` forces it off for the launch, and the switch is disabled with a note saying so.
struct AppearanceSettingsView: Component {
    let app: AppModel
    var forcedOff = !AppearanceStyle.glassEnabledAtLaunch

    static let note = "Off is lighter on battery and GPU."
    static let forcedOffNote = "Glass is off for this launch (BISMUTH_GLASS=0)."

    var content: some ElementGroup {
        let app = app
        let forcedOff = forcedOff
        let glass = Binding(get: { app.appearance.glass }, set: { app.setGlass($0) })
        let hidePictures = Binding(get: { app.hideToolPicturesInNewChats }, set: { app.setHideToolPicturesInNewChats($0) })
        ScrollView {
            SettingsPage(startsWithCard: true) {
                SettingsCard {
                    SettingsRow(title: "Glass", status: forcedOff ? Self.forcedOffNote : nil,
                                help: forcedOff ? Self.forcedOffNote : Self.note,
                                statusID: "settings-appearance-glass-note", isOn: glass, id: "settings-appearance-glass")
                        .disabled(forcedOff)
                    SettingsRule()
                    SettingsRow(title: "Start new chats with pictures from tools hidden",
                                isOn: hidePictures, id: "settings-appearance-hide-tool-pictures")
                }
            }
        }
    }
}
