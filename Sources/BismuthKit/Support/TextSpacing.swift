/// The room added between the lines of a text, so they stand on the line pitch of the drawings. One value per kind of
/// text; MetalUI adds it between lines only, so a single line keeps its height.
enum TextSpacing {
    /// 14 pt words in bubbles, on 22.
    static let prose = 5.0
    /// Thinking, 13 pt on 20.
    static let thinking = 4.0
    /// Notices, captions and settings, 11 to 13 pt: 12 on 17, 13 on 18.
    static let small = 2.0
    /// What a limit says under its title, 13 pt on 19.
    static let detail = 3.0
    /// The notes of the model window, 12 pt on 16.
    static let note = 1.0
    /// Code, 12 pt monospaced on 18.
    static let code = 3.0
    /// What a command wrote, 12 pt monospaced on 19.
    static let output = 4.0
}
