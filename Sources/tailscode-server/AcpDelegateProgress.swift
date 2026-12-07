import Foundation

/// What the agents working under one of a turn's calls are doing, said as that call's output while
/// it runs.
///
/// opencode sends every step a subagent takes on its parent's session, marked with the child
/// session it came from, and a workflow or a `task` call holds the turn until its agents are done:
/// half an hour in which the parent itself says nothing. The steps are not the answer, so they are
/// never folded into the turn; each agent's latest step becomes one line of the open call's
/// output instead, the agent that moved last on the last line, which is the line every client's
/// live card already reads for a running call and counts silence from. The call's own result
/// replaces it when the call ends.
struct AcpDelegateProgress {
    /// One agent under a call, in the order it first moved.
    private struct Agent {
        var id: String
        var label: String
        var step: String
        var movedAt: Int
    }

    /// The most agents a call's output names: the ones that moved last.
    static let shown = 12
    static let stepLimit = 140

    private var owner: [String: String] = [:]
    private var agents: [String: [Agent]] = [:]
    private var said: [String: String] = [:]
    private var steps: [String: [String: Any]] = [:]
    private var clock = 0

    /// The call a subagent's update belongs to and the output that call now says, or nil when the
    /// update changes nothing a person would see. `open` is every call of the turn still running,
    /// oldest first, each with the name it was announced under and what it was handed.
    mutating func take(
        _ update: [String: Any], child: [String: Any], open: [(id: String, name: String, input: [String: Any])]
    ) -> (call: String, output: String)? {
        guard let session = child["id"] as? String, !session.isEmpty else { return nil }
        let title = (child["title"] as? String) ?? ""
        let held = owner[session].flatMap { id in open.contains { $0.id == id } ? id : nil }
        guard let call = held ?? Self.owner(of: title, among: open) else { return nil }
        owner[session] = call
        guard let step = step(of: update) else { return nil }
        clock += 1
        var list = agents[call] ?? []
        if let at = list.firstIndex(where: { $0.id == session }) {
            guard list[at].step != step else { return nil }
            list[at].step = step
            list[at].movedAt = clock
        } else {
            list.append(Agent(id: session, label: Self.label(of: title), step: step, movedAt: clock))
        }
        agents[call] = list
        let output = list.sorted { $0.movedAt < $1.movedAt }.suffix(Self.shown)
            .map { "\($0.label): \($0.step)" }.joined(separator: "\n")
        guard said[call] != output else { return nil }
        said[call] = output
        return (call, output)
    }

    /// The open call an agent works under: the only one that hands work to agents, else the
    /// workflow whose name its session is titled with (`<workflow>: <label>`, `inline` for a
    /// script with no name), else the `task` whose description titles it, else the newest.
    static func owner(
        of title: String, among open: [(id: String, name: String, input: [String: Any])]
    ) -> String? {
        let delegating = open.filter { isDelegating($0.name) }
        guard delegating.count > 1 else { return delegating.first?.id }
        if let workflow = delegating.last(where: { call in
            call.name.lowercased() == "workflow"
                && title.hasPrefix(((call.input["name"] as? String) ?? "inline") + ": ")
        }) {
            return workflow.id
        }
        if let task = delegating.last(where: { call in
            guard let about = call.input["description"] as? String, !about.isEmpty else { return false }
            return title.hasPrefix(about)
        }) {
            return task.id
        }
        return delegating.last?.id
    }

    static func isDelegating(_ name: String) -> Bool {
        ["workflow", "agent", "task"].contains(name.lowercased())
    }

    /// "inline: live-chat-core" → "live-chat-core"; "Explore the repo (@explore subagent)" →
    /// "Explore the repo".
    static func label(of title: String) -> String {
        var label = title
        if let colon = label.range(of: ": ") { label = String(label[colon.upperBound...]) }
        if let mention = label.range(of: " (@") { label = String(label[..<mention.lowerBound]) }
        label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "agent" : String(label.prefix(48))
    }

    /// The step an update says the agent took, in the words a call is drawn with: a command, a
    /// file read or changed, a search. A thought or a piece of the agent's answer is not a step.
    private mutating func step(of update: [String: Any]) -> String? {
        guard let kind = update["sessionUpdate"] as? String, kind == "tool_call" || kind == "tool_call_update",
            let id = update["toolCallId"] as? String
        else { return nil }
        var merged = steps[id] ?? [:]
        for (key, value) in update where !(value is NSNull) { merged[key] = value }
        steps[id] = merged
        let (name, input) = AcpTranslator.named(merged)
        let words = Self.words(name: name, input: input)
        let line = words.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "Run ID:", with: "Run ID")
            .replacingOccurrences(of: "Task ID:", with: "Task ID")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count > Self.stepLimit ? String(line.prefix(Self.stepLimit - 1)) + "\u{2026}" : line
    }

    private static func words(name: String, input: [String: Any]) -> String {
        func field(_ key: String) -> String? {
            (input[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        switch name {
        case "Bash": return field("command").map { "$ " + $0 } ?? "Bash"
        case "Read": return field("file_path").map { "Read " + $0 } ?? "Read"
        case "Edit": return field("file_path").map { "Edit " + $0 } ?? "Edit"
        case "Write": return field("file_path").map { "Write " + $0 } ?? "Write"
        case "Grep": return field("pattern").map { "Search " + $0 } ?? "Search"
        case "Glob": return field("pattern").map { "Find " + $0 } ?? "Find"
        case "WebSearch": return field("query").map { "Search the web for " + $0 } ?? "Search the web"
        case "WebFetch": return field("url").map { "Fetch " + $0 } ?? "Fetch"
        case "TodoWrite": return "Update its plan"
        default: return field("description").map { "\(name) \($0)" } ?? name
        }
    }
}
