import BismuthCore
import Foundation
import MetalUI

/// The Phone tab: the switch for iPhone access, the status of the Tailscale listener, "Pair a phone" with its QR code and
/// link, the paired phones with Unpair, and the push key. Reads `app.phoneHost`; every change goes through it. With the
/// switch off only the switch and a line of explanation show.
struct PhoneSettingsView: Component {
    let app: AppModel
    @Environment(\.clipboard) var clipboard
    @State private var tick: CopyTick?
    @State private var importing = false

    /// An APNs key from the Apple developer account: a `.p8` file.
    static let keyFileType = ContentType("com.apple.apns-key", filenameExtensions: ["p8"], localizedDescription: "APNs key")

    static let explanation = "Use Bismuth from your iPhone over Tailscale. Nothing listens while this is off."

    static func statusText(_ status: PhoneStatus) -> String {
        switch status {
        case .off: return "Off"
        case .noTailscale: return "Tailscale isn\u{2019}t running on this Mac"
        case .listening(let addresses): return "Listening on " + addresses.joined(separator: ", ")
        case .failed(let text): return text
        }
    }

    static let scanTitle = "Scan with your iPhone"
    static let scanHelp = "Scan this with the Bismuth app on your iPhone, or copy the link and paste it there."
    static let keyHelp = "The key from your Apple developer account is kept in the Keychain; the file is not kept."

    static func statusColor(_ status: PhoneStatus) -> Color {
        if case .failed = status { return .errorInk }
        return .mutedInk
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    static func expiryText(_ date: Date) -> String {
        "Works once, until " + timeFormatter.string(from: date)
    }

    static func pairedText(_ phone: PairedPhone) -> String {
        "Paired " + dayFormatter.string(from: phone.pairedAt)
    }

    var content: some ElementGroup {
        let host = app.phoneHost
        let enabled = Binding(get: { host.isOn }, set: { host.setEnabled($0) })
        let status = host.status
        let statusColor = Self.statusColor(status)
        let phones = host.phones.phones
        let clipboard = clipboard
        let tick = $tick
        let importing = Binding(get: { self.importing }, set: { self.importing = $0 })
        ScrollView {
            SettingsPage(startsWithCard: true) {
                if let failure = host.saveError {
                    Text(verbatim: failure).font(size: 12).foregroundColor(.errorInk).accessibilityIdentifier("phone.saveError")
                }
                SettingsCard {
                    SettingsRow(title: "Let my iPhone use Bismuth", status: host.isOn ? Self.statusText(status) : nil,
                                help: Self.explanation, statusInk: statusColor, statusID: "phone.status",
                                isOn: enabled, id: "phone.enabled")
                }
                if host.isOn {
                    SettingsHeader("Pair a phone")
                    SettingsCard {
                        if let invite = host.invite {
                            pairing(host: host, invite: invite, clipboard: clipboard, tick: tick)
                        } else {
                            SettingsRow(title: "Show a pairing code", help: Self.scanHelp) {
                                IconButton(.add, help: "Show a pairing code", id: "phone.pair") {
                                    host.newInvite()
                                }
                            }
                        }
                    }
                    SettingsHeader("Paired phones")
                    SettingsCard {
                        if phones.isEmpty {
                            SettingsRow(title: "No phones paired yet.", titleInk: .mutedInk, titleID: "phone.none") { EmptyGroup() }
                        }
                        ForEach(phones) { phone in
                            VStack(alignment: .leading, spacing: Pixels(0)) {
                                if phone.id != phones.first?.id { SettingsRule() }
                                phoneRow(host: host, phone: phone)
                            }
                        }
                    }
                    SettingsHeader("Push notifications")
                    SettingsCard {
                        SettingsRow(title: "Key ID") { PhoneTextField(host: host, field: .keyID).frame(width: Pixels(180)) }
                        SettingsRule()
                        SettingsRow(title: "Team ID") { PhoneTextField(host: host, field: .teamID).frame(width: Pixels(180)) }
                        SettingsRule()
                        SettingsRow(title: "Key file", status: host.pushText, help: Self.keyHelp, statusID: "phone.apns.status") {
                            IconButton(.chooseFile, help: "Choose the key file", id: "phone.apns.choose") {
                                importing.wrappedValue = true
                            }
                        }
                    }
                    if let failure = host.apnsImportError {
                        Text(verbatim: failure).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("phone.apns.error")
                    }
                }
            }
            .fileImporter(isPresented: importing, allowedContentTypes: [Self.keyFileType],
                          allowsMultipleSelection: false) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                host.importAPNsKey(from: url)
            }
            .fileDialogConfirmationLabel("Use key")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.phone")
        .task(id: self.tick) { await CopyTick.expire(tick) }
        .onAppear { host.pairingOpened() }
        .onDisappear { host.endPairing() }
    }

    @ElementBuilder
    private func pairing(host: PhoneHost, invite: PairingInvite, clipboard: Clipboard, tick: Binding<CopyTick?>) -> some ElementGroup {
        let link = invite.link()
        let bitmap = host.inviteBitmap
        HStack(alignment: .top, spacing: Pixels(20)) {
            if let bitmap {
                Image(bitmap, scale: Float(bitmap.width) / 164, label: Text("Pairing code"))
                    .frame(width: Pixels(164), height: Pixels(164))
                    .cornerRadius(Pixels(8))
                    .help(Self.scanHelp)
                    .accessibilityIdentifier("phone.qr")
            }
            VStack(alignment: .leading, spacing: Pixels(8)) {
                Text(verbatim: Self.scanTitle).font(size: 13).help(Self.scanHelp)
                if let expires = host.inviteExpires {
                    Text(verbatim: Self.expiryText(expires)).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("phone.expiry")
                }
                HStack(spacing: Pixels(4)) {
                    CopyTick.button(.copyPairingLink, help: HelpIcon.copyPairingLink.words, id: "phone.copyLink", of: invite.code,
                                    tick: tick, clipboard: clipboard) { link }
                    IconButton(.again, help: "Make a new code", id: "phone.newCode") { host.newInvite() }
                    // A word, so that it can't be taken for the copy's tick.
                    Button("Done") { host.endPairing() }
                        .buttonStyle(CardButtonStyle(fill: .buttonFill))
                        .cornerRadius(Pixels(8))
                        .accessibilityIdentifier("phone.pairDone")
                }
            }
            Spacer()
        }
        .padding(inset(0, 16))
    }

    @ElementBuilder
    private func phoneRow(host: PhoneHost, phone: PairedPhone) -> some ElementGroup {
        let id = phone.id
        SettingsRow(title: phone.name, status: Self.pairedText(phone), titleLines: 1, titleID: "phone.row.\(id.uuidString)") {
            IconButton(.unpair, id: "phone.unpair.\(id.uuidString)") { host.unpair(id) }
        }
    }
}

/// A text field for the Key ID or Team ID. Typing stays in a draft; Return, leaving the field or closing it saves it.
struct PhoneTextField: Component {
    enum Field { case keyID, teamID }
    let host: PhoneHost
    let field: Field
    @State private var draft: String?

    var content: some ElementGroup {
        let host = host, field = field
        let draft = $draft
        let saved = (field == .keyID ? host.settings.apnsKeyID : host.settings.apnsTeamID) ?? ""
        let finish = {
            guard let typed = draft.wrappedValue else { return }
            draft.wrappedValue = nil
            switch field {
            case .keyID: host.setAPNs(keyID: typed, teamID: host.settings.apnsTeamID)
            case .teamID: host.setAPNs(keyID: host.settings.apnsKeyID, teamID: typed)
            }
        }
        let binding = Binding<String>(get: { draft.wrappedValue ?? saved }, set: { draft.wrappedValue = $0 })
        FilledField(height: 28) { focus in
            TextField(field == .keyID ? "ABC123DEFG" : "TEAM123456", text: binding)
                .onSubmit { finish() }
                .focused(focus)
                .onChange(of: focus.wrappedValue) { _, new in if !new { finish() } }
                .onDisappear { finish() }
                .accessibilityLabel(field == .keyID ? "Key ID" : "Team ID")
                .accessibilityIdentifier(field == .keyID ? "phone.apns.keyID" : "phone.apns.teamID")
        }
    }
}
