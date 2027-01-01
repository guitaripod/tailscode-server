import Foundation
import PairingKit

/// Another server of the same person, as this one reaches it.
struct FusedServer: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var name: String
    var host: String
    var port: Int
    /// Its password, for one that does not let this computer in by its tailnet identity. Never
    /// printed, logged or answered.
    var key: String?

    var id: String { "\(host.lowercased()):\(port)" }

    var address: String { "http://\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    var authorization: String? {
        key.map { "Basic " + Data("claude:\($0)".utf8).base64EncodedString() }
    }

    var description: String { "\(name) (\(address))" }
    var debugDescription: String { description }
}

/// The servers a person linked by hand (`tailscode-server link`), kept beside the store in a file
/// only they can read. The running server reads it again each time it looks for the others, so a
/// link counts without a restart.
struct LinkedServers: Sendable {
    let file: URL

    init(stateDirectory: URL) {
        file = stateDirectory.appendingPathComponent("linked-servers.json")
    }

    func all() -> [FusedServer] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([FusedServer].self, from: data)) ?? []
    }

    /// Adds a server, in place of an earlier link to the same address.
    func add(_ server: FusedServer) throws {
        try write(all().filter { $0.id != server.id } + [server])
    }

    /// Forgets every link that goes by a name or a host, and says which those were.
    func remove(_ word: String) throws -> [FusedServer] {
        let wanted = word.lowercased()
        let held = all()
        let gone = held.filter { [$0.name.lowercased(), $0.host.lowercased(), $0.id].contains(wanted) }
        if !gone.isEmpty { try write(held.filter { !gone.contains($0) }) }
        return gone
    }

    /// Written beside the file, readable by its owner alone from the first byte, and moved in whole.
    private func write(_ servers: [FusedServer]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(servers)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = file.path + ".\(UUID().uuidString.prefix(8)).part"
        guard
            FileManager.default.createFile(
                atPath: partial, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        guard rename(partial, file.path) == 0 else {
            try? FileManager.default.removeItem(atPath: partial)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// The servers found on the tailnet that answered lately, by name and address alone, so that a
/// server just started knows of a computer that is asleep and does not call its files missing.
struct SeenServers: Sendable {
    /// How long a computer that is never up counts as one that may be back.
    static let life: TimeInterval = 7 * 86400

    struct Entry: Codable, Sendable, Equatable {
        var name: String
        var host: String
        var port: Int
        var at: Date
    }

    let file: URL

    init(stateDirectory: URL) {
        file = stateDirectory.appendingPathComponent("seen-servers.json")
    }

    func all() -> [Entry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONCoding.decoder.decode([Entry].self, from: data)) ?? []
    }

    func write(_ entries: [Entry]) {
        guard let data = try? JSONCoding.encoder.encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

/// The person's other computers, read from `tailscale status --json`.
struct TailnetNeighbour: Sendable, Equatable {
    var name: String
    var dnsName: String?
    var addresses: [String]

    /// The systems this server runs on, as Tailscale names them.
    static let computers: Set<String> = ["linux", "macos"]
    /// The systems Tailscode's phone app runs on. Tailscale calls an iPad's iOS too.
    static let phones: Set<String> = ["ios"]

    /// The devices signed in to the same Tailscale account as this one that are up and run one of `systems`: the
    /// computers that could run this server, unless asked for others. A tagged machine belongs to nobody and a shared
    /// one to somebody else, so neither is among them, and a tagged machine has none.
    static func own(statusJSON data: Data, running systems: Set<String> = computers) -> [TailnetNeighbour] {
        guard let status = try? JSONDecoder().decode(Status.self, from: data), let me = status.me,
            let owner = me.UserID, (me.Tags ?? []).isEmpty
        else { return [] }
        return (status.Peer ?? [:]).values.compactMap { node in
            guard node.UserID == owner, node.Online == true, (node.Tags ?? []).isEmpty,
                systems.contains(node.OS?.lowercased() ?? ""),
                let addresses = node.TailscaleIPs, !addresses.isEmpty
            else { return nil }
            let dns = node.DNSName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
            let short = dns?.split(separator: ".").first.map(String.init)
            return TailnetNeighbour(
                name: short ?? node.HostName?.lowercased() ?? addresses[0], dnsName: dns, addresses: addresses)
        }
        .sorted { $0.name < $1.name }
    }

    func answers(to host: String) -> Bool {
        let host = host.lowercased()
        return host == dnsName?.lowercased() || host == name.lowercased() || addresses.contains(host)
    }

    private struct Status: Decodable {
        struct Node: Decodable {
            let HostName: String?
            let DNSName: String?
            let UserID: Int64?
            let Online: Bool?
            let OS: String?
            let Tags: [String]?
            let TailscaleIPs: [String]?
        }
        let me: Node?
        let Peer: [String: Node]?

        private enum CodingKeys: String, CodingKey {
            case me = "Self"
            case Peer
        }
    }
}

/// What a computer said when it was asked whether a server of the person's is there.
enum FusedGreeting: Sendable, Equatable {
    case welcome
    /// It is a server, and lets this one in neither by its tailnet identity nor by its password.
    case refused
    case silent
    /// Something answers there that is not this server.
    case stranger
}

/// Which of the person's servers can be asked right now.
///
/// They are found in two ways that both rest on trust that was there before: the computers on the
/// same Tailscale account, which let each other in by that account (``TailnetGate``), and the ones
/// linked by hand with a pairing link. The list is made when something is asked and is older than
/// `life`; a server that stops answering is left alone for `rest`, so a computer that is off costs
/// one short wait and not one for every picture in a chat, and one that wakes is found that soon.
actor FusedServers {
    static let life: TimeInterval = 60
    static let rest: TimeInterval = 15

    struct Entry: Codable, Sendable, Equatable {
        var name: String
        var address: String
        /// `linked`, `away` or `refused`.
        var state: String
        /// How it was found: `tailnet` or `link`.
        var by: String
        /// What the person does about a refusal, once.
        var fix: String?
    }

    private enum Standing: Equatable {
        case linked
        case away(until: Date)
        case refused
    }

    private struct Known {
        var server: FusedServer
        var byLink: Bool
        var standing: Standing
        /// When it last answered.
        var seen: Date = .distantPast
    }

    private var known: [Known] = []
    private var looked: Date?
    private var looking: Task<Void, Never>?
    private var told: Set<String> = []

    private let port: Int
    private let linked: @Sendable () -> [FusedServer]
    private let neighbours: @Sendable () async -> [TailnetNeighbour]
    private let greet: @Sendable (FusedServer) async -> FusedGreeting
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let keep: @Sendable ([SeenServers.Entry]) -> Void
    private var kept: [SeenServers.Entry]

    init(
        port: Int, linked: @escaping @Sendable () -> [FusedServer],
        neighbours: @escaping @Sendable () async -> [TailnetNeighbour],
        greet: @escaping @Sendable (FusedServer) async -> FusedGreeting,
        clock: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { print("[fusion] \($0)") },
        seen: [SeenServers.Entry] = [], keep: @escaping @Sendable ([SeenServers.Entry]) -> Void = { _ in }
    ) {
        self.port = port
        self.linked = linked
        self.neighbours = neighbours
        self.greet = greet
        self.clock = clock
        self.log = log
        self.keep = keep
        kept = seen
        known = seen.map {
            Known(
                server: FusedServer(name: $0.name, host: $0.host, port: $0.port, key: nil), byLink: false,
                standing: .away(until: .distantPast), seen: $0.at)
        }
    }

    /// The servers worth asking now, the ones linked by hand first.
    func ready() async -> [FusedServer] {
        await lookIfDue()
        let now = clock()
        return known.filter { Self.isWorthAsking($0.standing, now: now) }.map(\.server)
    }

    /// Whether a server that was asked before may be asked again now, as it is known today.
    func ready(_ id: String) async -> FusedServer? { await ready().first { $0.id == id } }

    func name(of id: String) -> String { known.first { $0.server.id == id }?.server.name ?? "That computer" }

    /// The names of the servers that are the person's and do not answer.
    func away() -> [String] {
        known.filter { if case .away = $0.standing { true } else { false } }.map(\.server.name)
    }

    /// A server did not answer: nothing asks it again for `rest`, and the next look waits as long,
    /// or whoever asks next would wait out the greeting of a server just found silent.
    func missed(_ server: FusedServer) {
        guard let index = known.firstIndex(where: { $0.server.id == server.id }) else { return }
        let now = clock()
        known[index].standing = .away(until: now.addingTimeInterval(Self.rest))
        looked = now
    }

    func answered(_ server: FusedServer) {
        guard let index = known.firstIndex(where: { $0.server.id == server.id }) else { return }
        known[index].standing = .linked
    }

    func report() async -> [Entry] {
        await lookIfDue()
        return known.map { entry in
            let state: String
            switch entry.standing {
            case .linked: state = "linked"
            case .away: state = "away"
            case .refused: state = "refused"
            }
            return Entry(
                name: entry.server.name, address: entry.server.address, state: state,
                by: entry.byLink ? "link" : "tailnet",
                fix: entry.standing == .refused ? Self.fix(entry.server.name) : nil)
        }
    }

    static func fix(_ name: String) -> String {
        "The server on \(name) does not let this computer in. On \(name) run "
            + "`\(ServerIdentity.program) pair --link-only`, then on this computer run "
            + "`\(ServerIdentity.program) link '<that link>'`."
    }

    private static func isWorthAsking(_ standing: Standing, now: Date) -> Bool {
        switch standing {
        case .linked: return true
        case .away(let until): return until <= now
        case .refused: return false
        }
    }

    /// One look at a time: whoever asks while one is under way waits for that one.
    private func lookIfDue() async {
        if let looking { return await looking.value }
        let life = away().isEmpty ? Self.life : Self.rest
        if let looked, clock().timeIntervalSince(looked) < life { return }
        let task = Task { await look() }
        looking = task
        await task.value
        looking = nil
    }

    private func look() async {
        let byHand = linked()
        let around = await neighbours().filter { near in
            !byHand.contains { near.answers(to: $0.host) }
        }
        let candidates =
            byHand.map { Known(server: $0, byLink: true, standing: .linked) }
            + around.flatMap { near in
                Set([port, PairingCommand.defaultPort]).sorted().map { port in
                    Known(
                        server: FusedServer(name: near.name, host: near.addresses[0], port: port, key: nil),
                        byLink: false, standing: .linked)
                }
            }
        let greet = greet
        let greetings = await withTaskGroup(of: (Int, FusedGreeting).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { (index, await greet(candidate.server)) }
            }
            return await group.reduce(into: [Int: FusedGreeting]()) { $0[$1.0] = $1.1 }
        }
        settle(candidates, greetings)
    }

    /// Keeps what answered as a server. A computer that is silent is one of them only if it was
    /// linked by hand or answered before: any other may never have run a server.
    private func settle(_ candidates: [Known], _ greetings: [Int: FusedGreeting]) {
        let now = clock()
        let before = Dictionary(
            known.filter { now.timeIntervalSince($0.seen) < SeenServers.life }.map { ($0.server.id, $0.seen) },
            uniquingKeysWith: max)
        var next: [Known] = []
        for (index, candidate) in candidates.enumerated() {
            var entry = candidate
            entry.seen = before[entry.server.id] ?? .distantPast
            switch greetings[index] ?? .silent {
            case .welcome:
                entry.standing = .linked
                entry.seen = now
            case .refused:
                entry.standing = .refused
                if told.insert("refused:\(entry.server.id)").inserted { log(Self.fix(entry.server.name)) }
            case .silent:
                guard entry.byLink || before[entry.server.id] != nil else { continue }
                entry.standing = .away(until: now.addingTimeInterval(Self.rest))
            case .stranger:
                guard entry.byLink else { continue }
                entry.standing = .away(until: now.addingTimeInterval(Self.rest))
            }
            if entry.standing == .linked, told.insert("linked:\(entry.server.id)").inserted {
                log("files that are not here are looked for on \(entry.server) too")
            }
            next.append(entry)
        }
        let listed = Set(next.map(\.server.id))
        let asleep = known.filter {
            !$0.byLink && $0.standing != .refused && before[$0.server.id] != nil && !listed.contains($0.server.id)
        }
        known = next + asleep.map { entry in
            var gone = entry
            gone.standing = .away(until: .distantFuture)
            return gone
        }
        looked = now
        note()
    }

    /// Writes down who was seen, when that has changed by more than an hour's worth.
    private func note() {
        let seen = known.filter { !$0.byLink && $0.seen > .distantPast }.map {
            SeenServers.Entry(name: $0.server.name, host: $0.server.host, port: $0.server.port, at: $0.seen)
        }
        let isSame = seen.count == kept.count && zip(seen, kept).allSatisfy {
            $0.name == $1.name && $0.host == $1.host && $0.port == $1.port && $0.at.timeIntervalSince($1.at) < 3600
        }
        guard !isSame else { return }
        kept = seen
        keep(seen)
    }
}
