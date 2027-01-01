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
    /// How it ended: `completed`, `failed`, `cancelled` or ``lost``.
    var outcome: String?

    var isLive: Bool { finishedAt == nil }

    /// The ending of a job whose agent went away before the job could report one.
    static let lost = "lost"

    /// Whether the job ended with something for the agent to read: one somebody cancelled and one
    /// that went with its agent leave no result behind.
    var hasResult: Bool { !isLive && outcome != "cancelled" && outcome != Self.lost }

    /// The job as it stands for an agent process born at `birth`, or for none at all. A job lives
    /// in the process that started it, so one from before that process is over, whatever the
    /// agent's record still says of it: nothing writes down the end of a job that was killed with
    /// its agent, and a chat read by the record alone looked busy for good.
    func standing(in birth: Date?) -> AgentBackgroundJob {
        guard isLive else { return self }
        if let birth, (startedAt ?? birth) >= birth { return self }
        var over = self
        over.finishedAt = birth ?? startedAt ?? .distantPast
        over.outcome = Self.lost
        return over
    }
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

    /// What the agent is told ahead of the person's next message once they have stopped the jobs it
    /// left running, so it neither waits for a result nor starts them over by itself.
    static func stoppedBrief(for jobs: [AgentBackgroundJob]) -> String {
        let names = jobs.map { job in job.label.map { "\(job.id) (\($0))" } ?? job.id }.joined(separator: ", ")
        let noun = jobs.count == 1 ? "background job" : "background jobs"
        let ending = jobs.count == 1 ? "It did not finish" : "They did not finish"
        return """
            [\(ServerIdentity.program)] The person stopped the \(noun) you had left running: \(names). \
            \(ending), and no result will arrive. Do not start the work again unless they ask for it.
            """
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
/// named it, the result notice Oh My Pi delivers without starting a turn in an ACP session, the
/// snapshot that reports a cancellation, and the line it writes as it exits, which every job it was
/// running goes with. Nothing here asks the model to say anything.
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
        var launchers: [String: String] = [:]

        func remember(_ id: String, label: String?, at: Date?) {
            if jobs[id] == nil {
                order.append(id)
                jobs[id] = AgentBackgroundJob(id: id, label: nil, startedAt: nil)
            }
            if jobs[id]?.label == nil, let label, !label.isEmpty { jobs[id]?.label = label }
            if jobs[id]?.startedAt == nil, let at { jobs[id]?.startedAt = at }
        }

        /// A launch is a job of its own. Oh My Pi counts its jobs from one again in every process,
        /// so a name that was used before the last exit says nothing of the job that carries it
        /// now. The same call written down twice is still the one job.
        func launch(_ id: String, by call: String, label: String?, at: Date?) {
            if launchers[id] != call {
                jobs[id] = nil
                order.removeAll { $0 == id }
            }
            launchers[id] = call
            remember(id, label: label, at: at)
        }

        func finish(_ id: String, outcome: String, at: Date?) {
            guard let job = jobs[id] else { return }
            if job.outcome == AgentBackgroundJob.lost {
                jobs[id]?.finishedAt = nil
                jobs[id]?.outcome = nil
            }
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
            if type == "custom", row["customType"] as? String == "session_exit" {
                for id in order where jobs[id]?.isLive == true {
                    finish(id, outcome: AgentBackgroundJob.lost, at: stamp)
                }
                continue
            }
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
                    let async = details["async"] as? [String: Any]
                    if let jobID = launchedJob(
                        in: text, async: async, tool: message["toolName"] as? String)
                    {
                        let origin = calls[callID]
                        launch(
                            jobID, by: callID, label: origin?.label ?? clean(text),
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

    /// The job a tool result launched. Oh My Pi names it in the result's own details; only `eval`,
    /// which starts jobs from inside a script, leaves nothing but the banner. Any other result with
    /// a banner in it is a search or a file that quotes one, and no job at all.
    private static func launchedJob(in text: String, async: [String: Any]?, tool: String?) -> String? {
        if let named = async?["jobId"] as? String, !named.isEmpty { return named }
        guard async != nil || tool == "eval", let banner = bannerJob(in: text),
            banner.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
        else { return nil }
        return banner
    }

    /// The job a launch banner names: `Backgrounded as job bg_2 (killed once …)`.
    private static func bannerJob(in text: String) -> String? {
        let marker = "Backgrounded as job "
        guard let range = text.range(of: marker) else { return nil }
        let rest = text[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace && $0 != "(" && $0 != ")" }
        let id = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:`'\""))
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
