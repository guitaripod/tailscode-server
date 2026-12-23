import Foundation

/// The folder Claude Code keeps everything of its own in: its chats, settings, commands, skills and,
/// where there is no Keychain, its sign-in.
///
/// It is `~/.claude` unless `CLAUDE_CONFIG_DIR` names another. People set that in their shell, which a
/// service never reads, so the installer writes it into the config, and every `claude` this server starts
/// goes by the same folder.
enum ClaudeFolder {
    static func path(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        guard let moved = environment["CLAUDE_CONFIG_DIR"], moved.hasPrefix("/") else { return "\(home)/.claude" }
        return URL(fileURLWithPath: moved, isDirectory: true).path
    }
}
