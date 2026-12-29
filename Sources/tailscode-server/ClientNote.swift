/// What Claude is told about where its replies are read, appended to Claude Code's own system
/// prompt rather than replacing it, so the CLI keeps its tool guidance, its safety rules and its
/// identity. It rides on every request of every person, so a sentence stays only when an agent
/// cannot know it and does something else without it. It never says how to write or how much: that
/// is the person's own to choose, in their CLAUDE.md or in the app.
///
/// The text never varies: it sits in the cached prefix of every request. Claude Code records a
/// conversation's system prompt on its first request and keeps that record through every resume
/// until the conversation is compacted, so a chat begun here and resumed later in a terminal still
/// carries it, which is why it says the device may not be this machine rather than that it is not,
/// and a chat begun in a terminal gains it only at its next compaction. `BRIDGE_CLIENT_NOTE=0`
/// leaves it off.
enum ClientNote {
    /// Without it an agent opens a page or a chart on the computer's own screen, and draws a
    /// diagram the chat view shows as its source.
    private static let screen = """
        The user reads this in Tailscode, an app on a device that may not be this machine. It \
        renders Markdown, but not Mermaid, LaTeX or HTML.
        """

    /// A fenced block is the only thing the chat view copies whole.
    private static let draft = """
        anything they will send elsewhere, like an email, as one fenced block of plain text.
        """

    /// For an app that shows a picture, a video or a song whose path a reply names
    /// (`X-Client-Features: media-by-path`).
    static let mediaText = """
        \(screen) Write a picture, video or audio file's bare absolute path to show it, and \(draft)
        """

    /// For an app that also shows a 3D model (`models-by-path`). Without it an agent asked for one
    /// answers with a picture of it, or with a format nobody can turn.
    static let modelText = """
        \(screen) Write a picture, video, audio or 3D model file's bare absolute path to show it (a \
        .blend can be turned and its objects picked by name), and \(draft)
        """

    static func shown(mediaByPath: Bool, modelsByPath: Bool) -> String? {
        mediaByPath ? (modelsByPath ? modelText : mediaText) : nil
    }

    /// For an app from before that, which shows a picture only once Claude has read it and named it.
    static let text = """
        \(screen) To show an image, open it with your Read tool and name its file in your reply. \
        Write a video or audio file's bare absolute path to show it, and \(draft)
        """

    /// For an agent other than Claude Code, read in an app that shows no file by its path: the
    /// advice about pictures names a tool only Claude Code has.
    static let agentText = """
        \(screen) Write \(draft)
        """

    /// What an agent that takes text at the end of its system prompt is handed as a conversation
    /// begins: the same facts Claude Code is given, in the form the app that began it can show.
    static func forAgent(enabled: Bool, mediaByPath: Bool, modelsByPath: Bool = false) -> String? {
        guard enabled else { return nil }
        return shown(mediaByPath: mediaByPath, modelsByPath: modelsByPath) ?? agentText
    }

    /// The one `--append-system-prompt` a launch carries: the note, then an expert's brief when the
    /// conversation is a task of one. The CLI keeps one appended prompt, so both ride in it.
    static func arguments(enabled: Bool, appendix: String? = nil, mediaByPath: Bool = false, modelsByPath: Bool = false)
        -> [String]
    {
        let note = shown(mediaByPath: mediaByPath, modelsByPath: modelsByPath) ?? text
        let parts = [enabled ? note : nil, appendix?.isEmpty == false ? appendix : nil].compactMap { $0 }
        return parts.isEmpty ? [] : ["--append-system-prompt", parts.joined(separator: "\n\n")]
    }
}
