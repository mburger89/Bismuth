import BismuthWire
import MetalUI

/// The prompt tokens of the last generate and the window they went into.
public struct ContextFigure: Equatable, Sendable {
    public var used: Int
    public var length: Int
}

/// One line of the ring's details. With a bar or a note it stands as a limit: name and figure, then the bar and the note.
public struct RingRow: Equatable, Sendable, Identifiable {
    public var id: String
    var label: String
    var value: String
    /// How full the bar is, 0 to 1; nil draws none.
    var fraction: Double? = nil
    var note: String? = nil
    /// Colours the figure and the bar of a limit: orange, then red.
    var level: ContextLevel = .normal
    /// The value only says that there is no figure.
    var quiet = false
}

/// What the ring shows, as plain values.
public struct RingValues: Equatable, Sendable {
    /// What the percentage is of, for VoiceOver.
    var name = "Context"
    /// How full; nil draws the empty track without a number, when only other figures are known.
    var percent: Int?
    var level: ContextLevel
    /// A heading over the details; nil for none.
    var title: String? = nil
    var rows: [RingRow] = []
    /// A quiet line under the rows.
    var footer: String? = nil
    /// Set for limits: when the next of them starts again, so the ring wakes and drops it.
    var wake: RestartWake? = nil

    /// The details as one sentence, so VoiceOver reads them without opening them.
    var spoken: String {
        let rows = rows.map { [$0.label, $0.value, $0.note].compactMap { $0 }.joined(separator: " ") }
        return (rows + [footer].compactMap { $0 }).joined(separator: ". ")
    }
}

/// The ring in the message box with its percentage, when there is one. Pointing at it, clicking it or reaching it by keyboard lists the details.
struct ContextRing: Component, @MainActor Equatable {
    let values: RingValues
    /// Called once a limit's time has passed.
    var passed: @MainActor () -> Void = {}
    @State var hovered = false
    @State var pinned = false
    @FocusState var focused: Bool

    static func == (a: Self, b: Self) -> Bool { a.values == b.values }

    /// The percentage's ink: quiet like the ring, then the ring's own colour.
    static func ink(_ level: ContextLevel) -> Color { Ring.ink(level) }

    var content: some ElementGroup {
        let values = values, hover = $hovered, pin = $pinned
        let shown = hovered || pinned || focused
        let passed = passed
        Button { pin.wrappedValue.toggle() } label: {
            HStack(spacing: Pixels(5)) {
                Ring(percent: values.percent ?? 0, level: values.level)
                if let percent = values.percent {
                    Text(verbatim: "\(percent)%").font(size: 11).foregroundColor(Self.ink(values.level)).fixedSize()
                }
            }
            .frame(height: Pixels(40))
            .contentShape(.focusEffect, ringShape(7))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { inside in
            hover.wrappedValue = inside
            if !inside { pin.wrappedValue = false }
        }
        .onChange(of: focused) { _, now in if !now { pin.wrappedValue = false } }
        // One sleep until the next limit starts again; no timer.
        .task(id: values.wake) {
            guard let at = values.wake?.at else { return }
            try? await Task.sleep(for: .seconds(max(at.timeIntervalSinceNow, 0) + 1))
            if !Task.isCancelled { passed() }
        }
        .accessibilityLabel(values.percent.map { "\(values.name) \($0)%" } ?? values.name)
        .accessibilityHint(values.spoken)
        .accessibilityIdentifier("status-context")
        .suggestionOverlay(isPresented: Binding(get: { shown }, set: { _ in }), edge: .top, alignment: .trailing,
                           spacing: Pixels(8)) {
            // Past the ring, over the round button, to the field's own edge.
            RingDetails(values: values)
        }
    }
}

/// The panel over the ring.
struct RingDetails: Component {
    let values: RingValues

    var content: some ElementGroup {
        let values = values
        // Limits, which come under a heading, get a little more room.
        let width: Float = values.title == nil ? 252 : 270
        VStack(alignment: .leading, spacing: Pixels(10)) {
            if let title = values.title {
                Text(verbatim: title).font(size: 12).foregroundColor(.mutedInk)
            }
            ForEach(values.rows) { row in RingDetailRow(row: row, width: width - 28) }
            if let footer = values.footer {
                Text(verbatim: footer).font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("limits-reported")
            }
        }
        .padding(inset(14, 14))
        // A limit's bar has a set width; plain details widen for a long model name.
        .frame(minWidth: Pixels(width), maxWidth: Pixels(values.title == nil ? 340 : width), alignment: .leading)
        .background(alignment: .center) {
            RoundedRectangle(cornerRadius: Pixels(12)).fill(Color.islandFill)
                .overlay { RoundedRectangle(cornerRadius: Pixels(12)).stroke(Color.glassRim) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("context-details")
        .offset(x: Pixels(43))
    }
}

private struct RingDetailRow: Component {
    let row: RingRow
    /// The bar's width, which also makes the row as wide as the panel.
    let width: Float

    var content: some ElementGroup {
        let row = row, width = width
        let limit = row.fraction != nil || row.note != nil
        VStack(alignment: .leading, spacing: Pixels(5)) {
            HStack(alignment: .top, spacing: Pixels(0)) {
                Text(verbatim: row.label).font(size: 12).foregroundColor(limit ? Color.primary : Color.mutedInk)
                    .frame(minWidth: Pixels(70), alignment: .leading)
                Spacer(minLength: 8)
                Text(verbatim: row.value).font(size: 12)
                    .foregroundColor(row.quiet ? .mutedInk : row.level == .normal ? .primary : Ring.ink(row.level))
                    .accessibilityIdentifier(row.id)
            }
            if let fraction = row.fraction {
                LimitBar(percent: Int((fraction * 100).rounded()), level: row.level, height: 5)
                    .frame(width: Pixels(width))
            }
            if let note = row.note {
                Text(verbatim: note).font(size: 11).foregroundColor(.mutedInk)
            }
        }
    }
}
