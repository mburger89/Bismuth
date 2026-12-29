import MetalUI

/// A filled text field with an inner margin, and a ring while the keyboard is in it. `field` takes the focus binding.
struct FilledField<Field: ElementGroup>: Component {
    var height: Float = 32
    let field: (FocusState<Bool>.Binding) -> Field
    @FocusState var focused: Bool

    init(height: Float = 32, @ElementBuilder field: @escaping (FocusState<Bool>.Binding) -> Field) {
        self.height = height
        self.field = field
    }

    var content: some ElementGroup {
        let focus = $focused
        VStack(alignment: .leading, spacing: Pixels(0)) { field($focused) }
            .textFieldStyle(.plain)
            // A tall field is a text editor: it keeps a margin above and below, and scrolls inside its height.
            .padding(inset(10, height > 32 ? 8 : 0))
            .frame(maxWidth: .infinity, minHeight: Pixels(height), maxHeight: Pixels(height), alignment: .leading)
            .background(Color.codeFill)
            .cornerRadius(Pixels(8))
            // The margins take the keyboard too; a click on the text itself is the field's and places the cursor.
            .contentShape(Rectangle())
            .onTapGesture { focus.wrappedValue = true }
            // Drawn over the fill: a border before `cornerRadius` is clipped square at the corners.
            .overlay {
                RoundedRectangle(cornerRadius: Pixels(8))
                    .strokeBorder(focused ? Color.accentFill : Color.markdownRule, lineWidth: Pixels(focused ? 2 : 1))
                    .allowsHitTesting(false)
            }
    }
}
