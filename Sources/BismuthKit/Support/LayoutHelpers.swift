// Adapted from Alloy LayoutHelpers.swift at ff5563e
import MetalUI

/// Padding of `horizontal` points left and right and `vertical` top and bottom.
func inset(_ horizontal: Float, _ vertical: Float) -> Edges<Pixels> {
    Edges(top: Pixels(vertical), right: Pixels(horizontal), bottom: Pixels(vertical), left: Pixels(horizontal))
}

/// The shape of a button's focus ring; without one MetalUI draws it square.
@MainActor func ringShape(_ radius: Float) -> RoundedRectangle { RoundedRectangle(cornerRadius: Pixels(radius)) }
