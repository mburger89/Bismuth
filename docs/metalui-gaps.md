# MetalUI gaps

Missing or awkward MetalUI behaviour found while building Bismuth. Describe the gap; never hack around it, and
never edit MetalUI from this repo.

## Task 9 (chat screen)

- Fenced code is plain monospace with MetalUI's copy button. `.codeHighlighter(_:)` exists, but MetalUI ships no
  highlighter for fences (Alloy's came from its own `AlloyHighlight` module). A built-in fence highlighter is wanted.

## Task 10 (app shell)

- No `.sheet(isPresented:)` / `.sheet(item:)`. The "Needs higher GPU limit" explanation is a popover hung from the top bar; a real
  sheet (modal, window-attached, Esc closes) is wanted.
- `.popover(...)` cannot be chained twice on one element: the second call needs the receiver to be a `ProposalElementGroup`, which a
  `PopoverModifier` is not. The top bar hangs its limit popover from the bar and the picker and settings popovers from their buttons.
  Several popovers on one element (SwiftUI allows it) are wanted.
