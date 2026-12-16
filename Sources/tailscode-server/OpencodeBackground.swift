import Foundation

/// The background shell jobs an opencode conversation launched and which of them have ended, read
/// from opencode's own message store: the shell tool call that moved a command to the background
/// names its shell id, and the synthetic notice opencode writes when the shell ends names the
/// same id and how it ended.
enum OpencodeBackground {
    /// How many newest records one reading asks opencode for. A job still running sits at or near
    /// the head of the conversation's records, since nothing follows it but the notice that ends
    /// it and any answer opencode wrote on its own.
    static let pageLimit = 100

    static func read(messagesData: Data) -> [AgentBackgroundJob]? {
        guard let root = try? JSONSerialization.jsonObject(with: messagesData) as? [String: Any],
            let records = root["data"] as? [[String: Any]]
        else { return nil }
        return read(records: records)
    }

    static func read(records: [[String: Any]]) -> [AgentBackgroundJob] {
        var jobs: [String: AgentBackgroundJob] = [:]
        var order: [String] = []

        func remember(_ id: String, label: String?, at: Date?) {
            if jobs[id] == nil {
                order.append(id)
                jobs[id] = AgentBackgroundJob(id: id, label: nil, startedAt: nil)
            }
            if jobs[id]?.label == nil, let label, !label.isEmpty { jobs[id]?.label = label }
            if jobs[id]?.startedAt == nil, let at { jobs[id]?.startedAt = at }
        }

        func finish(_ id: String, outcome: String, at: Date?) {
            guard jobs[id] != nil else { return }
            if jobs[id]?.finishedAt == nil { jobs[id]?.finishedAt = at ?? Date() }
            if jobs[id]?.outcome == nil { jobs[id]?.outcome = outcome }
        }

        let ordered = records.sorted { created($0) < created($1) }
        for record in ordered {
            let type = record["type"] as? String
            let stamp = created(record)
            if type == "assistant" {
                let content = record["content"] as? [[String: Any]] ?? []
                for entry in content where entry["type"] as? String == "tool" {
                    guard let state = entry["state"] as? [String: Any],
                        let input = state["input"] as? [String: Any],
                        input["background"] as? Bool == true,
                        let command = clean(input["command"] as? String),
                        let id = shellID(in: texts(state["content"])),
                        id.hasPrefix("sh_")
                    else { continue }
                    remember(id, label: command, at: stamp)
                }
                continue
            }
            if type == "synthetic" {
                let metadata = record["metadata"] as? [String: Any] ?? [:]
                let shell = metadata["shellID"] as? String ?? metadata["jobID"] as? String
                let id = shell ?? shellID(in: record["text"] as? String ?? "")
                guard let id, id.hasPrefix("sh_") else { continue }
                let state = (metadata["state"] as? String) ?? shellState(in: record["text"] as? String ?? "")
                let label = clean(record["description"] as? String)
                if state == "running" || state == nil {
                    remember(id, label: label, at: stamp)
                } else {
                    remember(id, label: label, at: stamp)
                    finish(id, outcome: state ?? "completed", at: stamp)
                }
            }
        }
        return order.compactMap { jobs[$0] }
    }

    private static func created(_ record: [String: Any]) -> Date {
        let milliseconds = ((record["time"] as? [String: Any])?["created"] as? NSNumber)?.doubleValue
        return Date(timeIntervalSince1970: (milliseconds ?? 0) / 1000)
    }

    private static func texts(_ content: Any?) -> String {
        (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// `Command moved to the background (shell ID: sh_…).`
    private static func shellID(in text: String) -> String? {
        let marker = "shell ID: "
        guard let range = text.range(of: marker) else { return nil }
        let rest = text[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace && $0 != ")" && $0 != "." && $0 != "," }
        return token.isEmpty ? nil : String(token)
    }

    private static func shellState(in text: String) -> String? {
        guard let range = text.range(of: "state=\"") else { return nil }
        let rest = text[range.upperBound...]
        return String(rest.prefix { $0 != "\"" })
    }

    private static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let first = text.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init) ?? text
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > OmpBackground.labelLimit
            ? String(trimmed.prefix(OmpBackground.labelLimit - 1)) + "…" : trimmed
    }
}
