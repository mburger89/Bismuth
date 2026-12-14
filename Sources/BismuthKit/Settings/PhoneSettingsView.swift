import BismuthCore
import Foundation
import MetalUI

/// The Phone tab: the switch for iPhone access, the status of the Tailscale listener, "Pair a phone" with its QR code and
/// link, the paired phones with Unpair, and the push key. Reads `app.phoneHost`; every change goes through it. With the
/// switch off only the switch and a line of explanation show.
struct PhoneSettingsView: Component {
    let app: AppModel
    @Environment(\.clipboard) var clipboard
    @State private var copied = false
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
        "Code works once, until " + timeFormatter.string(from: date)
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
        let copied = $copied
        let importing = Binding(get: { self.importing }, set: { self.importing = $0 })
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(12)) {
                if let failure = host.saveError {
                    Text(verbatim: failure).font(size: 12).foregroundColor(.errorInk).accessibilityIdentifier("phone.saveError")
                }
                Toggle(isOn: enabled) { Text("Let my iPhone use Bismuth").font(size: 13) }
                    .accessibilityIdentifier("phone.enabled")
                if !host.isOn {
                    Text(verbatim: Self.explanation).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("phone.explanation")
                } else {
                    HStack(spacing: Pixels(8)) {
                        Text(verbatim: "\u{25CF}").font(size: 11).foregroundColor(statusColor)
                        Text(verbatim: Self.statusText(status)).font(size: 11).foregroundColor(statusColor).lineLimit(2)
                            .accessibilityIdentifier("phone.status")
                    }
                    Text(verbatim: "Pair a phone").font(size: 14)
                        .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                    if let invite = host.invite {
                        pairing(host: host, invite: invite, clipboard: clipboard, copied: copied)
                    } else {
                        Button("Show pairing code") { copied.wrappedValue = false; host.newInvite() }
                            .accessibilityIdentifier("phone.pair")
                    }
                    Text(verbatim: "Paired phones").font(size: 14)
                        .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                    if phones.isEmpty {
                        Text(verbatim: "No phones paired yet.").font(size: 12).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("phone.none")
                    }
                    ForEach(phones) { phone in phoneRow(host: host, phone: phone) }
                    Text(verbatim: "Push notifications").font(size: 14)
                        .padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                    HStack(spacing: Pixels(8)) {
                        Text(verbatim: "Key ID").font(size: 13)
                        PhoneTextField(host: host, field: .keyID).frame(width: Pixels(160))
                        Text(verbatim: "Team ID").font(size: 13)
                        PhoneTextField(host: host, field: .teamID).frame(width: Pixels(160))
                    }
                    HStack(spacing: Pixels(8)) {
                        Button("Choose key file\u{2026}") { importing.wrappedValue = true }
                            .accessibilityIdentifier("phone.apns.choose")
                        Text(verbatim: host.pushText).font(size: 12).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("phone.apns.status")
                    }
                    if let failure = host.apnsImportError {
                        Text(verbatim: failure).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("phone.apns.error")
                    }
                    Text(verbatim: "The key from your Apple developer account is kept in the Keychain; the file is not kept.")
                        .font(size: 11).foregroundColor(.mutedInk)
                }
            }
            .padding(Pixels(16))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fileImporter(isPresented: importing, allowedContentTypes: [Self.keyFileType],
                          allowsMultipleSelection: false) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                host.importAPNsKey(from: url)
            }
            .fileDialogConfirmationLabel("Use key")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.phone")
        .onAppear { host.pairingOpened() }
        .onDisappear { host.endPairing() }
    }

    @ElementBuilder
    private func pairing(host: PhoneHost, invite: PairingInvite, clipboard: Clipboard, copied: Binding<Bool>) -> some ElementGroup {
        let link = invite.link()
        let bitmap = host.inviteBitmap
        HStack(alignment: .top, spacing: Pixels(16)) {
            if let bitmap {
                Image(bitmap, scale: Float(bitmap.width) / 220, label: Text("Pairing code"))
                    .frame(width: Pixels(220), height: Pixels(220))
                    .accessibilityIdentifier("phone.qr")
            }
            VStack(alignment: .leading, spacing: Pixels(8)) {
                Text(verbatim: "Scan this with the Bismuth app on your iPhone, or copy the link and paste it there.")
                    .font(size: 12).foregroundColor(.mutedInk).lineLimit(3)
                if let expires = host.inviteExpires {
                    Text(verbatim: Self.expiryText(expires)).font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("phone.expiry")
                }
                Button(copied.wrappedValue ? "Copied" : "Copy pairing link") {
                    if clipboard.write(link) { copied.wrappedValue = true }
                }
                .accessibilityIdentifier("phone.copyLink")
                HStack(spacing: Pixels(8)) {
                    Button("New code") { copied.wrappedValue = false; host.newInvite() }
                        .accessibilityIdentifier("phone.newCode")
                    Button("Done") { host.endPairing() }.accessibilityIdentifier("phone.pairDone")
                }
            }
        }
    }

    @ElementBuilder
    private func phoneRow(host: PhoneHost, phone: PairedPhone) -> some ElementGroup {
        let id = phone.id
        HStack(spacing: Pixels(8)) {
            Text(verbatim: phone.name).font(size: 13).accessibilityIdentifier("phone.row.\(id.uuidString)")
            Text(verbatim: Self.pairedText(phone)).font(size: 12).foregroundColor(.mutedInk)
            Spacer()
            Button("Unpair") { host.unpair(id) }.accessibilityIdentifier("phone.unpair.\(id.uuidString)")
        }
    }
}

/// A text field for the Key ID or Team ID. Typing stays in a draft; Return or leaving the field saves it.
struct PhoneTextField: Component {
    enum Field { case keyID, teamID }
    let host: PhoneHost
    let field: Field
    @State private var draft: String?
    @FocusState private var focused: Bool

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
        TextField(field == .keyID ? "ABC123DEFG" : "TEAM123456", text: binding)
            .onSubmit { finish() }
            .focused($focused)
            .onChange(of: focused) { _, new in if !new { finish() } }
            .accessibilityIdentifier(field == .keyID ? "phone.apns.keyID" : "phone.apns.teamID")
    }
}
