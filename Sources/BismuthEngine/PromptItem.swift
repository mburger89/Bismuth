import llama

/// One entry of a prompt as the KV cache sees it: a text token, or an image occupying `nPos` positions.
/// `id` is the image's bitmap id (the SHA-256 of its file bytes), so the same image matches across turns.
enum PromptItem: Equatable {
    case token(llama_token)
    case image(id: String, nPos: Int)
}
