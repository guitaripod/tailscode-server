import Foundation

/// One background job Oh My Pi started for a conversation, read from the agent's own transcript:
/// the tool call that launched it, the banner that named the job, and the notice that delivered
/// its end.
struct AgentBackgroundJob: Equatable, Sendable {
    var id: String
    /// What the job is in the agent's own words: the intent the call carried, else its command.
    var label: String?
    /// When the call that launched it began.
    var startedAt: Date?
    /// When the job ended, by the notice that delivered its result or the snapshot that cancelled
    /// it. Nil while it is still running.
    var finishedAt: Date?
    /// How it ended: `completed`, `failed` or `cancelled`.
    var outcome: String?

    var isLive: Bool { finishedAt == nil }
}


/// The words the bridge puts in the conversation when it picks up background work a closed turn
/// left running. One wording for every agent, so the person reads the same thing whichever harness
/// the job ran in.
enum AgentBackgroundWords {
    /// The prompt the bridge hands the agent when a job it left running ends while the
    /// conversation is idle, so the agent finishes what it started and tells the person.
    static func wakePrompt(for jobs: [AgentBackgroundJob]) -> String {
        let names = jobs.map(\.id).joined(separator: ", ")
        let noun = jobs.count == 1 ? "Background job" : "Background jobs"
        let verb = jobs.count == 1 ? "has" : "have"
        let result = jobs.count == 1 ? "its result is" : "their results are"
        return """
            \(noun) \(names) that you started \(verb) finished while the conversation was idle; \
            \(result) in your conversation as the result notice the agent delivered. Pick the work \
            back up: read the result, finish verifying what the job was started for, and tell the \
            person what happened and what is true now. Do not start the work over.
            """
    }

    static func wakeDisplay(for jobs: [AgentBackgroundJob]) -> String {
        let names = jobs.map(\.id).joined(separator: ", ")
        return jobs.count == 1
            ? "Background job \(names) finished. Picking it back up."
            : "Background jobs \(names) finished. Picking them back up."
    }

    /// The bridge's own line in the conversation when it picks the work back up, so the person
    /// reads that the job ended even if the agent's next answer is short.
    static func wakeNotice(for jobs: [AgentBackgroundJob]) -> String {
        let names = jobs.map { "`\($0.id)`" }.joined(separator: ", ")
        return jobs.count == 1
            ? "Background job \(names) finished — picking the work back up."
            : "Background jobs \(names) finished — picking the work back up."
    }
}

/// The background work an Oh My Pi conversation carries between turns, read off the rows the agent
/// writes itself. This is the one record the agent keeps whether or not anybody is watching, and
/// it is complete for everything this needs: the call that launched each job, the banner that
/// named it, the result notice Oh My Pi delivers without starting a turn in an ACP session, and
/// the snapshot that reports a cancellation. Nothing here asks the model to say anything.
enum OmpBackground {
    /// How much of a launch banner is kept for a label.
    static let labelLimit = 120

    static func read(atPath path: String) -> [AgentBackgroundJob] {
        guard let raw = FileManager.default.contents(atPath: path) else { return [] }
        return read(rows: raw)
    }

    static func read(rows raw: Data) -> [AgentBackgroundJob] {
        var jobs: [String: AgentBackgroundJob] = [:]
        var order: [String] = []
        var calls: [String: (label: String?, startedAt: Date?)] = [:]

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

        func note(_ snapshot: [[String: Any]], at stamp: Date?) {
            for job in snapshot {
                guard let jobID = job["id"] as? String ?? job["jobId"] as? String else { continue }
                let status = job["status"] as? String
                let label =
                    clean(job["intent"] as? String) ?? clean(job["label"] as? String)
                if status == nil || status == "running" || status == "pending" {
                    remember(jobID, label: label, at: stamp)
                } else if let status {
                    remember(jobID, label: label, at: stamp)
                    finish(jobID, outcome: status, at: stamp)
                }
            }
        }

        /// `wait` answers with the same job snapshot under details.jobs, and it is the only record
        /// that a job finished while the turn was watching it: no async-result notice follows, so
        /// without reading it the job reads live for ever.
        func noteWaitReport(_ details: [String: Any], at stamp: Date?) {
            note(details["jobs"] as? [[String: Any]] ?? [], at: stamp)
        }

        for line in raw.split(separator: 0x0A) {
            guard !line.isEmpty,
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            let stamp = date(row["timestamp"])
            let type = row["type"] as? String
            if type == "custom", row["customType"] as? String == "tool_execution_start" {
                guard let data = row["data"] as? [String: Any],
                    let callID = data["toolCallId"] as? String
                else { continue }
                let args = data["args"] as? [String: Any]
                let label = clean(data["intent"] as? String) ?? clean(args?["command"] as? String)
                calls[callID] = (label, date(data["startedAt"]) ?? stamp)
                continue
            }
            if type == "message", let message = row["message"] as? [String: Any] {
                let role = message["role"] as? String
                if role == "assistant" {
                    let content = message["content"] as? [[String: Any]] ?? []
                    for block in content where block["type"] as? String == "toolCall" {
                        guard let callID = block["id"] as? String else { continue }
                        let args = block["arguments"] as? [String: Any]
                        let label =
                            clean(message["intent"] as? String)
                            ?? clean(block["intent"] as? String)
                            ?? clean(args?["i"] as? String)
                            ?? clean(args?["command"] as? String)
                        calls[callID] = (label, stamp)
                    }
                    continue
                }
                if role == "toolResult" {
                    let callID = message["toolCallId"] as? String ?? ""
                    let content = message["content"] as? [[String: Any]] ?? []
                    let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    let details = message["details"] as? [String: Any] ?? [:]
                    let launch = launchedJob(in: text)
                    let async = details["async"] as? [String: Any]
                    let asyncID = async?["jobId"] as? String
                    if let jobID = launch ?? asyncID {
                        let origin = calls[callID]
                        remember(
                            jobID, label: origin?.label ?? clean(text),
                            at: origin?.startedAt ?? stamp)
                        if let state = async?["state"] as? String, state != "running" {
                            finish(jobID, outcome: state, at: stamp)
                        }
                    }
                    if let proc = details["proc"] as? [String: Any] {
                        note(proc["jobs"] as? [[String: Any]] ?? [], at: stamp)
                        let cancelled = proc["cancelled"] as? [[String: Any]] ?? []
                        for job in cancelled {
                            guard let jobID = job["id"] as? String else { continue }
                            finish(jobID, outcome: job["status"] as? String ?? "cancelled", at: stamp)
                        }
                    }
                    noteWaitReport(details, at: stamp)
                }
            }
            if type == "custom_message", row["customType"] as? String == "async-result" {
                guard let details = row["details"] as? [String: Any],
                    let delivered = details["jobs"] as? [[String: Any]]
                else { continue }
                for job in delivered {
                    guard let jobID = job["jobId"] as? String else { continue }
                    let status = job["status"] as? String ?? "completed"
                    remember(jobID, label: nil, at: stamp)
                    finish(jobID, outcome: status, at: stamp)
                }
            }
        }
        return order.compactMap { jobs[$0] }
    }

    /// The job a launch banner names: `Backgrounded as job bg_2 (killed once …)`.
    private static func launchedJob(in text: String) -> String? {
        let marker = "Backgrounded as job "
        guard let range = text.range(of: marker) else { return nil }
        let rest = text[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace && $0 != "(" && $0 != ")" }
        let id = token.trimmingCharacters(in: .punctuationCharacters)
        return id.isEmpty ? nil : String(id)
    }

    private static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let first = text.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init) ?? text
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > labelLimit ? String(trimmed.prefix(labelLimit - 1)) + "…" : trimmed
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return BridgeTimestamps.date(text)
    }
}
