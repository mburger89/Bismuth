import MetalUI

/// A button with words on a card, popover or sheet: a filled rounded rectangle. `fill` is `buttonFill` inside a card.
struct CardButtonStyle: ButtonStyle {
    var fill: Color = .bubbleFill
    var sides: Float = 12

    func makeBody(configuration: Configuration) -> some ElementGroup {
        configuration.label
            .font(.system(size: 12))
            .lineLimit(1)
            .padding(inset(sides, 5))
            .background(configuration.isPressed ? Color.hoverFill : fill)
            .cornerRadius(Pixels(8))
            .contentShape(.focusEffect, ringShape(8))
    }
}
