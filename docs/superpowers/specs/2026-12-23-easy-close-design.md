# Easier to close: the task card and the model picker

The user asked for this (2026-12-23): both are hard to close once open.

## Today

- Task card: closes only by clicking the words of its strip. No button, no Escape.
- Model picker: Escape, a click outside or choosing a model closes it, but nothing says so. Clicking the model name in the status
  line while it is open closes and at once reopens it, because the press outside closes it and the click then opens it.

## Design

- **A close button (x) on both**, top right, always in view while the content scrolls. Accessibility label "Close task" and
  "Close models", help text "Close (Esc)". The picker gets a header line "Models" to carry it.
- **Task card strip:** the whole strip toggles the card, not only its words. "Undo clear" stays its own button.
- **Escape closes the task card**, from a field in the card or from the composer. A field's text is kept, as when it loses focus.
  Order: an open popover or sheet, then the slash command list, then the task card, then a running reply is stopped
  (changed 2026-12-24; the reply came before the card at first).
  In a card field Escape closes the card even while a reply runs, and the keyboard goes back to the message field.
- **Status line:** clicking the model name while the picker is open closes it and leaves it closed.
- A click elsewhere does **not** close the task card: people keep it open to follow the plan while they chat.

Approaches not taken: making the card a popover (it would cover the chat and close on every click) and closing on an outside
click (same reason).
