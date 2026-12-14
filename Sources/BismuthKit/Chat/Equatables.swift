// Adapted from Alloy Equatables.swift at ff5563e
import MetalUI

// The window rebuilds every non-`.equatable()` component each frame. These screen-level components take only
// reference-type models (read through observation), so identity is their whole value: `.equatable()` then skips
// their `content` until a property they read changes.

extension ChatColumn: Equatable {
    nonisolated public static func == (a: Self, b: Self) -> Bool {
        MainActor.assumeIsolated { a.host === b.host && a.style == b.style }
    }
}

extension TranscriptView: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        MainActor.assumeIsolated { a.host === b.host && a.bottomInset == b.bottomInset && a.cornerRadius == b.cornerRadius }
    }
}

extension ComposerView: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        MainActor.assumeIsolated { a.host === b.host && a.model === b.model && a.style == b.style }
    }
}
