import struct AgentCore.FinishedWork
import Foundation

/// A stretch of work as the person's own model is shown it to say what was achieved: everything the
/// person asked and the agent said since the stretch began, and each step in the agent's own short
/// words. Tool output and reasoning are never in it.
extension FinishedWork {
    static let sentAnswer = 3_000
    static let sentPrompt = 600

    /// - Parameter since: when the stretch began. The prompt that began it was written a moment
    ///   earlier, so the newest one before it is taken along where none came after.
    init(title: String, messages: [Message], since: Date) {
        let first =
            messages.firstIndex { $0.isPrompt && $0.createdAt >= since.addingTimeInterval(-2) }
            ?? messages.lastIndex(where: \.isPrompt) ?? messages.startIndex
        let stretch = messages[first...]
        var said: [String] = []
        var steps: [String] = []
        for message in stretch where message.role == .assistant {
            for part in message.parts {
                switch part {
                case .text(let text):
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { said.append(text) }
                case .tool(let call):
                    if let step = Self.step(call), steps.last != step { steps.append(step) }
                default: continue
                }
            }
        }
        let prompts = stretch.filter(\.isPrompt).map { message in
            message.parts.compactMap { part in
                if case .text(let text) = part { return text }
                return nil
            }.joined(separator: "\n")
        }
        self.init(
            title: title, prompts: prompts.filter { !$0.isEmpty }, notes: Array(said.dropLast()), steps: steps,
            answer: said.last ?? "")
    }

    /// What a call did in a few words: the description the agent gave it, or the file it changed.
    /// Nil for one that only looked at something without saying why.
    private static func step(_ call: ToolCall) -> String? {
        guard let data = call.input.data(using: .utf8),
            let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let failed = call.status == .error ? " (failed)" : ""
        if let said = input["description"] as? String, !said.isEmpty { return said + failed }
        guard ["edit", "multiedit", "write", "notebookedit"].contains(call.name.lowercased()),
            let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String
        else { return nil }
        return "Changed " + (path as NSString).lastPathComponent + failed
    }
}
