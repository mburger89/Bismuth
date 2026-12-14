import Foundation

/// One change to a `ChatLog`, recorded while its journal is on. Appended and updated blocks carry the block as it was at
/// that moment, so replaying the changes in order never depends on the log's later state.
public enum LogChange: Sendable, Equatable {
    case appended(ChatBlock)
    /// Characters added to the end of an existing thinking or assistant block.
    case text(id: String, appended: String)
    case updated(ChatBlock)
    /// Every block after the one with this id is gone; nil means every block.
    case truncated(after: String?)
    case removed(id: String)
}

/// Rebuilds a chat's blocks from its `LogChange`s. Used by the server's tests.
public struct LogMirror: Sendable, Equatable {
    public var blocks: [ChatBlock]

    public init(blocks: [ChatBlock] = []) { self.blocks = blocks }

    public mutating func apply(_ change: LogChange) {
        switch change {
        case .appended(let block):
            blocks.append(block)
        case .text(let id, let appended):
            if let i = blocks.firstIndex(where: { $0.id == id }) { blocks[i].appendText(appended) }
        case .updated(let block):
            if let i = blocks.firstIndex(where: { $0.id == block.id }) { blocks[i] = block }
        case .truncated(let after):
            if let after {
                if let i = blocks.firstIndex(where: { $0.id == after }) { blocks.removeSubrange((i + 1)...) }
            } else {
                blocks.removeAll()
            }
        case .removed(let id):
            blocks.removeAll { $0.id == id }
        }
    }
}

/// What the terminal keeps of a chat: the blocks, changed by the server's `RemoteEvent`s.
public struct RemoteMirror: Sendable, Equatable {
    public var blocks: [RemoteBlock]

    public init(blocks: [RemoteBlock] = []) { self.blocks = blocks }

    public mutating func apply(_ event: RemoteEvent) {
        switch event {
        case .blockAppended(let block):
            blocks.append(block)
        case .textAppended(let id, let text):
            guard let i = blocks.firstIndex(where: { $0.block.blockID == id }) else { return }
            blocks[i].block.appendText(text)
        case .blockChanged(let block):
            let id = block.block.chatBlock.id
            if let i = blocks.firstIndex(where: { $0.block.chatBlock.id == id }) { blocks[i] = block }
        case .blocksTruncated(let after):
            if let after {
                if let i = blocks.firstIndex(where: { $0.block.chatBlock.id == after }) { blocks.removeSubrange((i + 1)...) }
            } else {
                blocks.removeAll()
            }
        case .blockRemoved(let id):
            blocks.removeAll { $0.block.chatBlock.id == id }
        default:
            break
        }
    }
}

extension StoredBlock {
    /// Appends to an assistant or thinking block's text in place, so a long reply costs the delta, not the whole text.
    /// The payload is moved out by overwriting `self` before the append, as `ChatBlock.appendText` does.
    mutating func appendText(_ piece: String) {
        switch self {
        case .assistant(let id, var text, let model):
            self = .notice(id: id, kind: .info, text: "")
            text += piece
            self = .assistant(id: id, text: text, modelName: model)
        case .thinking(let id, var text):
            self = .notice(id: id, kind: .info, text: "")
            text += piece
            self = .thinking(id: id, text: text)
        case .user, .notice, .tool, .compaction:
            break
        }
    }
}
