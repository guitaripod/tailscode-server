import Foundation

/// What a peer is for, and so what it may do to the project.
enum PeerRole: String, Codable, Sendable, Equatable {
    /// Changes files in a copy of its own and hands the change back as a patch.
    case work
    /// Reads and answers; changes nothing.
    case ask
    /// Reads every change a working peer hands in, before the lead may apply it, and gives a verdict.
    case check
}

/// A server a peer runs on, as the client that named it knows it.
struct PeerServer: Codable, Sendable, Equatable {
    /// The client's own id for the server, for the client's use only.
    var id: String
    /// The machine's name as people read it.
    var name: String
    /// Where another bridge reaches it (`http://arch:4098`). Nil is the lead's own bridge.
    var address: String?
}

/// An existing conversation the person named with @, by the id its own server knows it under.
struct PeerChatRef: Codable, Sendable, Equatable {
    var sessionID: String
    var title: String
}

/// One model or chat the person @-mentioned, as `SendRequest.peers` carries it. Added to, never
/// renamed.
struct PeerEntry: Codable, Sendable, Equatable {
    /// What the lead calls it: the chip's name in lower case, hyphens for spaces.
    var handle: String
    /// The chip's name as the person reads it.
    var name: String
    var server: PeerServer
    /// The model as the peer's bridge takes it: `opus`, or an agent's `codex/gpt-6.3-astra`.
    var model: String
    /// What the person reads the model as, with its door: "GPT-6.3 Astra via Codex".
    var label: String?
    var level: String?
    var role: PeerRole
    /// How many of it run, 1 to 4: each copy is its own run and chat (`qwen-1`, `qwen-2`).
    var copies: Int?
    /// The peer server's leave for this lead to start runs there (`POST /peers/grant`).
    var grant: String?
    /// The model runs on the machine itself, so a run of it costs nothing.
    var local: Bool?
    /// The entry is this conversation rather than a model: the lead may read it and ask it, and
    /// nothing is started for it.
    var chat: PeerChatRef? = nil
    /// The message is spoken to this model, which answers in the conversation itself (``Floor``).
    var speaks: Bool? = nil
}

/// The roster as the lead works with it: every copy its own handle.
enum PeerRoster {
    static let liveRunLimit = 6
    static let copyLimit = 4

    /// Each entry spread into its copies, `qwen` with two copies becoming `qwen-1` and `qwen-2`.
    static func expanded(_ entries: [PeerEntry]) -> [PeerEntry] {
        entries.flatMap { entry -> [PeerEntry] in
            let copies = min(max(entry.copies ?? 1, 1), copyLimit)
            guard copies > 1 else {
                var single = entry
                single.copies = 1
                return [single]
            }
            return (1...copies).map { index in
                var copy = entry
                copy.handle = "\(entry.handle)-\(index)"
                copy.name = "\(entry.name) \(index)"
                copy.copies = 1
                return copy
            }
        }
    }

    /// Entries made safe to keep: handles reduced to letters, digits and hyphens, made unique,
    /// copies held to the limit. A later roster replaces an earlier entry by handle and keeps
    /// the rest, so naming one peer again never forgets the others. A chat is replaced by its own
    /// id, since it may have been renamed, and never takes the handle of a model or another chat.
    static func merged(_ old: [PeerEntry], with new: [PeerEntry]) -> [PeerEntry] {
        var result = old
        for var entry in new {
            entry.handle = handle(entry.handle)
            guard !entry.handle.isEmpty else { continue }
            entry.copies = min(max(entry.copies ?? 1, 1), copyLimit)
            if let chat = entry.chat {
                entry.copies = 1
                entry.role = .ask
                if let index = result.firstIndex(where: { $0.chat?.sessionID == chat.sessionID }) {
                    let others = result.enumerated().filter { $0.offset != index }.map(\.element)
                    entry.handle = free(entry.handle, in: others)
                    result[index] = entry
                } else {
                    entry.handle = free(entry.handle, in: result)
                    result.append(entry)
                }
                continue
            }
            if let index = result.firstIndex(where: { $0.handle == entry.handle && $0.chat == nil }) {
                if result[index].speaks != true { entry.speaks = nil }
                result[index] = entry
            } else {
                result.append(entry)
            }
        }
        return result
    }

    /// The entries of `roster` a message's own chips made, as the roster calls them: a chat by its id,
    /// a model by its handle.
    static func named(_ chips: [PeerEntry], in roster: [PeerEntry]) -> [PeerEntry] {
        let chats = Set(chips.compactMap { $0.chat?.sessionID })
        let models = Set(chips.filter { $0.chat == nil }.map { handle($0.handle) })
        return roster.filter { entry in
            entry.chat.map { chats.contains($0.sessionID) } ?? models.contains(entry.handle)
        }
    }

    /// `wanted`, or the first of `wanted-2`, `wanted-3` that nothing in `entries` is called.
    private static func free(_ wanted: String, in entries: [PeerEntry]) -> String {
        let taken = Set(entries.map(\.handle))
        guard taken.contains(wanted) else { return wanted }
        var number = 2
        while taken.contains("\(wanted)-\(number)") { number += 1 }
        return "\(wanted)-\(number)"
    }

    static func handle(_ raw: String) -> String {
        let lowered = raw.lowercased().replacingOccurrences(of: " ", with: "-")
        let kept = lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "." }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The peers a message of the person's names, every copy its own: the ones its roster block lists,
    /// and the ones its words call by handle or by name ("ask opus again"). An `@` is for the message
    /// it stands in, so a peer named earlier is not among them.
    static func named(by message: String, in roster: [PeerEntry]) -> [PeerEntry] {
        var words = message
        var listed: Set<String> = []
        if let open = message.range(of: "\n\n<peers ", options: .backwards) {
            words = String(message[..<open.lowerBound])
            for line in message[open.upperBound...].split(separator: "\n") where line.hasPrefix("@") {
                listed.insert(String(line.dropFirst().prefix { $0 != ":" }))
            }
        }
        if let attached = words.range(of: "\n\n<") { words = String(words[..<attached.lowerBound]) }
        let said = " " + spoken(words) + " "
        return roster.flatMap { entry -> [PeerEntry] in
            let called = [entry.handle, entry.name].map(spoken).contains { !$0.isEmpty && said.contains(" \($0) ") }
            return expanded([entry]).filter { called || listed.contains($0.handle) }
        }
    }

    /// Words in lower case with one space for everything between them, so a name is found whole
    /// whatever stands around it.
    private static func spoken(_ words: String) -> String {
        words.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static let leading =
        "The person named these peers for this message only: from their next message on, do the work yourself unless they name a peer again. You lead. Hand each peer a self-contained task with the tailscode peer tools (peer_start takes several runs at once; start the ones that do not depend on each other together). Peers do not see this conversation unless you pass carry. A work peer changes files in its own copy and hands the change back; apply it with peer_apply only after reading it. A check peer reviews every change before you may apply it. Results come back to you by themselves when runs settle, so you may end your turn while they work."

    private static let asking =
        "A chat named here is another conversation the person has, with its own agent and everything that agent knows. Read it first with chat_read, which gives what was said in it and the files it made or changed: that is often all you need, and it disturbs nobody. When its agent has to explain, decide or do something, ask it with chat_ask. The question appears in that chat under this conversation's name, waits while the chat is busy, and the answer comes back to you by itself, so you may end your turn. A chat on another machine speaks of files on that machine. Use these tools rather than looking for the chat's transcript on disk."

    /// The block the lead reads after the person's words. The tag and its attributes are read
    /// by every installed app, added to and never renamed.
    static func block(lead: String, machine: String, entries: [PeerEntry], folders: [String: String]) -> String {
        var lines = ["<peers lead=\"\(escaped(lead))\" machine=\"\(escaped(machine))\">"]
        for entry in expanded(entries) {
            let place = entry.server.address == nil ? machine : entry.server.name
            if let chat = entry.chat {
                var facts = ["the chat \"\(escaped(chat.title))\" on \(place)", "run by \(entry.label ?? entry.model)"]
                if let folder = folders[entry.handle] { facts.append("folder \(folder)") }
                facts.append("session \(chat.sessionID)")
                lines.append("@\(entry.handle): " + facts.joined(separator: ", "))
                continue
            }
            var facts: [String] = []
            facts.append("\(entry.label ?? entry.model) on \(place)")
            if entry.local == true { facts.append("local, costs nothing") }
            if let level = entry.level, !level.isEmpty { facts.append("level \(level)") }
            facts.append("role \(entry.role.rawValue)")
            if let folder = folders[entry.handle] { facts.append("folder \(folder)") }
            lines.append("@\(entry.handle): " + facts.joined(separator: ", "))
        }
        if entries.contains(where: { $0.chat == nil }) { lines.append(leading) }
        if entries.contains(where: { $0.chat != nil }) { lines.append(asking) }
        lines.append("</peers>")
        return lines.joined(separator: "\n")
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
    }
}

/// Where a run is. The words for each are the client's.
enum PeerRunState: String, Codable, Sendable, Equatable {
    /// Being set up: the grant checked, the tree carried, the copy made.
    case starting
    case working
    /// An approval or a question waits on the person.
    case waitsForPerson
    /// The peer's machine does not answer; the run starts or carries on when it does.
    case waitingForMachine
    /// A check peer waits for a change to check.
    case waitingForChange
    /// The change is with the check peers.
    case checking
    /// A question to a chat waits behind the turn that chat is on.
    case waitingForTurn
    case done
    case failed
    case stopped

    var isSettled: Bool { self == .done || self == .failed || self == .stopped }
}

/// What a peer's answer says about how its run went.
enum PeerAnswer {
    /// The provider's refusal when an agent handed one back as its whole answer, the way Oh My Pi
    /// and opencode pass on a model API's error as text: "402 Insufficient Balance (…)",
    /// "HTTP 402 from https://ollama.com/api/chat" or "… (type=rate_limit_error …)". Nil for
    /// anything longer or less certain than that, since a real answer may quote an error and still
    /// be one.
    static func providerFailure(_ answer: String) -> String? {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 600, !text.contains("\n\n") else { return nil }
        let statusLed =
            text.range(of: #"^(HTTP [45][0-9]{2} |[45][0-9]{2} [A-Z])"#, options: .regularExpression) != nil
        let typed = text.range(of: #"type=[a-z_]*error"#, options: .regularExpression) != nil
        return statusLed || typed ? text : nil
    }
}

/// A check peer's word on one change.
struct PeerVerdict: Codable, Sendable, Equatable {
    enum Word: String, Codable, Sendable {
        case pass
        case concerns
        case fail
    }

    var handle: String
    var run: String
    var verdict: Word?
    var notes: String?

    /// Reads the `VERDICT:` line a checker is asked to end with. The last one wins; none is nil.
    static func read(_ answer: String) -> Word? {
        for line in answer.split(separator: "\n").reversed() {
            let text = line.trimmingCharacters(in: .whitespaces).lowercased()
                .replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "`", with: "")
            guard text.hasPrefix("verdict:") else { continue }
            let word = text.dropFirst("verdict:".count).trimmingCharacters(in: .whitespaces)
            if word.hasPrefix("pass") { return .pass }
            if word.hasPrefix("concern") { return .concerns }
            if word.hasPrefix("fail") { return .fail }
        }
        return nil
    }
}

/// What waits on the person in a run.
struct PeerAsk: Codable, Sendable, Equatable {
    var id: String
    var title: String
    var tool: String?
    var question: Bool?
}

/// One run as the peer's own bridge reports it. Added to, never renamed.
struct PeerRunReport: Codable, Sendable, Equatable {
    var id: String
    /// Grows with every change, so a reader can wait for the next one.
    var version: Int
    var state: PeerRunState
    var sessionID: String?
    var folder: String?
    var step: String?
    var todosDone: Int?
    var todosTotal: Int?
    var asks: [PeerAsk]?
    var answer: String?
    /// What it said after its last step, which is what came of it.
    var closing: String? = nil
    var files: PatchFiles?
    var spendUSD: Double?
    var tokens: Int?
    /// What actually answered, when the turns recorded it.
    var ran: String?
    var failure: String?
    /// Why the provider would not answer, when that is why the run failed.
    var refusal: ModelRefusal? = nil
    var startedAt: Date
    var settledAt: Date?
}

/// `POST /peers/runs`: a run asked of this bridge. Added to, never renamed.
struct PeerHostStart: Codable, Sendable {
    struct Lead: Codable, Sendable {
        var session: String
        var title: String
        var model: String
        var machine: String
    }

    var lead: Lead
    var handle: String
    var name: String
    var model: String
    var level: String?
    var role: PeerRole
    var task: String
    var title: String?
    /// The folder on this machine, when the lead is on this machine too.
    var folder: String?
    /// The lead's repository, so a copy of it can be found here.
    var remote: String?
    var head: String?
    var bundle: Data?
    var baseDiffs: [String]?
    var extraDiffs: [String]?
    var permissionMode: String?
    var run: String
    /// The conversation here the task is a question to. No other is opened for it.
    var chat: String? = nil
    /// The run is a guest that answers in the lead's conversation, so its task is already written
    /// to it and its folder, on the lead's own machine, is the conversation's.
    var speaks: Bool? = nil
}

/// `POST /peers/grant`: what the person's client asks a peer's server for before a lead on
/// another server may start runs there.
struct PeerGrantRequest: Codable, Sendable {
    var leadSession: String
    var leadMachine: String?
    /// The conversations here the person named, which the lead may read and ask.
    var chats: [String]? = nil
}

struct PeerGrantAnswer: Codable, Sendable {
    var grant: String
    var expires: Date
}

/// A run as the lead's bridge keeps it. Written to the session's ledger.
struct PeerRun: Codable, Sendable, Equatable {
    var id: String
    var handle: String
    var name: String
    var role: PeerRole
    var model: String
    var level: String?
    var server: PeerServer
    var local: Bool?
    var task: String
    var title: String
    /// The lead's turn that started it, so Stop under the box ends exactly that turn's runs.
    var turn: Int
    var startedAt: Date
    var report: PeerRunReport?
    var state: PeerRunState
    var checks: [PeerVerdict]?
    /// A check run: the work run it checks.
    var checking: String?
    var patchBytes: Int?
    var applied: PeerTree.Applied?
    var failure: String?
    /// The lead has been handed the settled result, by a tool or by a wake.
    var delivered: Bool
    var settledAt: Date?
    /// When the peer's machine stopped answering, while it has not answered since.
    var awaySince: Date? = nil
    /// The conversation asked, when the run is a question to one.
    var chat: PeerChatRef? = nil
    /// A guest that answers in the conversation itself. The lead is handed nothing for it.
    var speaks: Bool? = nil
}

/// What a client draws for a run, riding on ``SubagentSummary`` as `peer`. Added to, never renamed.
struct PeerCard: Codable, Sendable, Equatable {
    var run: String
    var handle: String
    var name: String
    var role: PeerRole
    var model: String
    var level: String?
    var machine: String
    var server: String
    var local: Bool?
    var sessionID: String?
    var state: PeerRunState
    var step: String?
    var asks: [PeerAsk]?
    var headline: String?
    var files: PatchFiles?
    var applied: PeerTree.Applied?
    var checks: [PeerVerdict]?
    var checking: String?
    var spendUSD: Double?
    var ran: String?
    var failure: String?
    var refusal: ModelRefusal? = nil
    var startedAt: Date
    var settledAt: Date?
    var awaySince: Date? = nil
    /// The conversation asked, when the run is a question to one.
    var chat: PeerChatRef? = nil
    /// The first words of what it was asked.
    var question: String? = nil
    /// The run answers in the conversation itself, so its words are messages there.
    var speaks: Bool? = nil
}

/// What this machine is called where peers are named: its tailnet name, as the person's apps show
/// it, or its host name when tailscale does not say.
enum PeerMachine {
    private struct Status: Decodable {
        struct Node: Decodable {
            let HostName: String?
            let DNSName: String?
        }

        let me: Node?

        private enum CodingKeys: String, CodingKey { case me = "Self" }
    }

    static func name(tailscale: String?) -> String {
        if let tailscale {
            let data = Shell.data(tailscale, ["status", "--self", "--json"], timeout: 5)
            if let status = try? JSONDecoder().decode(Status.self, from: data), let me = status.me {
                if let dns = me.DNSName?.split(separator: ".").first, !dns.isEmpty { return String(dns) }
                if let host = me.HostName, !host.isEmpty { return host.lowercased() }
            }
        }
        let host = ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "this machine"
        return host.lowercased()
    }
}
