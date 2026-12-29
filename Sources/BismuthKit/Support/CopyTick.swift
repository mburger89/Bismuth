import MetalUI

/// Which of a page's copy buttons shows its tick. One per page, as the clipboard holds one thing.
struct CopyTick: Equatable {
    let id: String
    /// What was copied: the tick goes once the button stands for something else.
    let of: String
    /// Sets a second copy of the same thing apart, so its two seconds start again.
    let count: Int

    /// Takes the tick away two seconds after its copy; a page runs it with `.task(id:)`.
    @MainActor static func expire(_ tick: Binding<CopyTick?>) async {
        guard tick.wrappedValue != nil, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
        tick.wrappedValue = nil
    }

    /// A button that writes `text()`, unless it is nil, to the clipboard and shows a tick. `of` names what that is without reading a secret.
    @MainActor static func button(_ icon: HelpIcon = .copy, help: String, id: String, of: String, tick: Binding<CopyTick?>,
                                  clipboard: Clipboard, text: @escaping @MainActor () -> String?) -> IconButton {
        let shown = tick.wrappedValue.map { $0.id == id && $0.of == of } ?? false
        return IconButton(shown ? .donePairing : icon, help: shown ? "Copied" : help, id: id) {
            // With nothing to copy the clipboard keeps what it holds.
            guard let text = text() else { return }
            if clipboard.write(text) { tick.wrappedValue = CopyTick(id: id, of: of, count: (tick.wrappedValue?.count ?? 0) + 1) }
        }
    }
}
