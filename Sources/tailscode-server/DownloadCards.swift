import Foundation

/// How much of each download this server has sent, counted as the bytes leave.
///
/// A phone that has left the app hears nothing of a transfer its system carries on with, so the only
/// one who knows how far a download has come is the server sending it. A request that belongs to one
/// says so (`X-Download-ID` on `/files/raw`), and its bytes are counted by where its range began: a
/// piece the network lost and asked for again moves nothing until it is past where it had got to.
final class ServedBytes: @unchecked Sendable {
    static let header = "X-Download-ID"
    static let capacity = 256
    static let lifetime: TimeInterval = 86_400

    private struct Entry {
        var sent: [Int: Int] = [:]
        var last: Date
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func note(_ id: String, from lower: Int, sent: Int, now: Date = Date()) {
        lock.withLock {
            if entries[id] == nil { makeRoom(now: now) }
            var entry = entries[id] ?? Entry(last: now)
            entry.sent[lower] = max(entry.sent[lower] ?? 0, sent)
            entry.last = now
            entries[id] = entry
        }
    }

    /// What counts the bytes of a request that names the download it belongs to, or nil for any other.
    func counter(for id: String?) -> (@Sendable (_ lower: Int, _ sent: Int) -> Void)? {
        guard let id, !id.isEmpty, id.count <= 64 else { return nil }
        return { self.note(id, from: $0, sent: $1) }
    }

    /// Everything sent of the download since this process first saw it, and when the last of it left.
    func reading(_ id: String) -> (bytes: Int, last: Date)? {
        lock.withLock { entries[id].map { ($0.sent.values.reduce(0, +), $0.last) } }
    }

    var count: Int { lock.withLock { entries.count } }

    private func makeRoom(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.last) < Self.lifetime }
        guard entries.count >= Self.capacity,
            let oldest = entries.min(by: { $0.value.last < $1.value.last })
        else { return }
        entries[oldest.key] = nil
    }
}

/// What a phone hands over with its downloads' card: the card's push token, the state the card shows
/// now, and how much of each download the phone had by then.
///
/// `state` is the app's own content state, which this server never reads past its `items`: a push
/// gives all of it back with the keys of ``DownloadCards/Moment`` brought up to date on the items
/// named in `files`.
struct DownloadCardRegistration: Sendable {
    struct File: Codable, Sendable, Equatable {
        var id: String
        var total: Int
        var received: Int
    }

    var token: String
    var environment: String
    var files: [File]
    var state: Data

    init(token: String, environment: String, files: [File], state: Data) {
        self.token = token
        self.environment = environment
        self.files = files
        self.state = state
    }

    init?(body: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let token = object["token"] as? String, !token.isEmpty, token.count <= 400,
            token.allSatisfy(\.isHexDigit),
            let state = object["state"] as? [String: Any], state["items"] is [[String: Any]],
            let listed = object["files"],
            let files = try? JSONDecoder().decode(
                [File].self, from: JSONSerialization.data(withJSONObject: listed)),
            !files.isEmpty, files.count <= 32,
            let written = try? JSONSerialization.data(withJSONObject: state), written.count <= 4_000
        else { return nil }
        self.init(
            token: token, environment: object["environment"] as? String ?? "production", files: files,
            state: written)
    }
}

/// Keeps the card of a phone's downloads true while the phone sleeps.
///
/// The card moves by itself between two pushes, from how far a download had come and how fast it was
/// going, so a push is only owed when that stops being true: the speed changed enough to show, the
/// bytes stopped, or all of them have left. Nothing is pushed more often than `gap`, because every
/// push has the phone draw the card again.
actor DownloadCards {
    static let gap: TimeInterval = 10
    /// How long the card may go on by itself without hearing that it is right.
    static let reassurance: TimeInterval = 45
    /// How long no byte may leave before the card says it is waiting.
    static let quietAfter: TimeInterval = 15
    /// How long a card is kept for a download nothing moves on.
    static let lapse: TimeInterval = 30 * 60
    /// How long past its last word a card still claims to know, before the phone draws it as unsure.
    static let staleAfter: TimeInterval = 120
    /// How far the card may be from the truth, as a share of the file, before it is put right.
    static let drift = 0.03
    static let speedWindow: TimeInterval = 20

    enum Phase: String, Sendable {
        case running, waiting, finishing
    }

    /// Where a download stands: the keys this server writes on an item of the card. They are read by
    /// every installed app, added to and never renamed.
    struct Moment: Sendable, Equatable {
        var received: Int
        var rate: Double
        var phase: Phase
        var at: Date

        /// How far the card will say the download has come by `now`, left to itself.
        func expected(at now: Date) -> Double {
            guard phase == .running else { return Double(received) }
            return Double(received) + rate * max(0, now.timeIntervalSince(at))
        }
    }

    private struct Followed {
        var file: DownloadCardRegistration.File
        var base: Int
        var samples: [(at: Date, received: Int)]
        var told: Moment
        var moved: Date
    }

    private struct Card {
        var registration: DownloadCardRegistration
        var files: [Followed]
        var pushedAt: Date
    }

    private let transport: (any LiveActivityTransport)?
    private let served: ServedBytes
    private var cards: [String: Card] = [:]
    private var clock: Task<Void, Never>?

    init(transport: (any LiveActivityTransport)?, served: ServedBytes) {
        self.transport = transport
        self.served = served
    }

    var delivers: Bool { transport != nil }
    var count: Int { cards.count }

    /// Takes over a card from the phone, in place of what it said before under the same token.
    func register(_ registration: DownloadCardRegistration, now: Date = Date()) {
        guard transport != nil else { return }
        let files = registration.files.map { file in
            Followed(
                file: file, base: (served.reading(file.id)?.bytes ?? 0) - file.received,
                samples: [(now, file.received)],
                told: Moment(received: file.received, rate: Self.rate(of: file.id, in: registration.state), phase: .running, at: now),
                moved: now)
        }
        cards[registration.token] = Card(registration: registration, files: files, pushedAt: now)
        log("following \(files.count) download(s) for …\(registration.token.suffix(6)) (\(registration.environment))")
    }

    func forget(token: String) {
        guard cards.removeValue(forKey: token) != nil else { return }
        log("card …\(token.suffix(6)) is the phone's own again")
    }

    /// Looks at every card each other second for as long as there are any.
    func keepClock() {
        guard clock == nil, !cards.isEmpty else { return }
        clock = Task { [weak self] in
            while let self, await self.goesOn() {
                await self.look(now: Date())
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func goesOn() -> Bool {
        if cards.isEmpty { clock = nil }
        return !cards.isEmpty
    }

    func look(now: Date) async {
        for token in cards.keys.sorted() {
            guard var card = cards[token] else { continue }
            let moments = card.files.indices.map { read(&card.files[$0], now: now) }
            cards[token] = card
            if card.files.allSatisfy({ now.timeIntervalSince($0.moved) > Self.lapse }) {
                forget(token: token)
                continue
            }
            guard let urgent = Self.owes(card.files.map(\.told), moments, totals: card.files.map(\.file.total), since: card.pushedAt, now: now)
            else { continue }
            for index in card.files.indices { card.files[index].told = moments[index] }
            card.pushedAt = now
            cards[token] = card
            await push(card, moments, urgent: urgent, now: now)
            if moments.allSatisfy({ $0.phase == .finishing }) { forget(token: token) }
        }
    }

    private func read(_ followed: inout Followed, now: Date) -> Moment {
        let reading = served.reading(followed.file.id)
        let received = min(followed.file.total, max(followed.file.received, (reading?.bytes ?? 0) - followed.base))
        if let last = followed.samples.last, received > last.received { followed.moved = now }
        followed.samples.append((now, received))
        while followed.samples.count > 2, now.timeIntervalSince(followed.samples[1].at) >= Self.speedWindow {
            followed.samples.removeFirst()
        }
        let first = followed.samples[0]
        let span = now.timeIntervalSince(first.at)
        let rate = span >= 2 ? Double(received - first.received) / span : followed.told.rate
        let phase: Phase =
            received >= followed.file.total ? .finishing
            : now.timeIntervalSince(followed.moved) >= Self.quietAfter ? .waiting : .running
        return Moment(received: received, rate: phase == .running ? rate : 0, phase: phase, at: now)
    }

    /// Whether the card has to hear something, and whether at once. Nil when what it says still holds.
    static func owes(
        _ told: [Moment], _ now: [Moment], totals: [Int], since pushed: Date, now moment: Date
    ) -> Bool? {
        let waited = moment.timeIntervalSince(pushed)
        if zip(told, now).contains(where: { $0.phase != $1.phase && $1.phase == .finishing }) { return true }
        guard waited >= gap else { return nil }
        if zip(told, now).contains(where: { $0.phase != $1.phase }) { return true }
        let running = now.contains { $0.phase == .running }
        if running, waited >= reassurance { return false }
        for (index, reading) in now.enumerated() {
            let off = abs(told[index].expected(at: moment) - Double(reading.received))
            if off > Double(max(1, totals[index])) * drift { return false }
        }
        return nil
    }

    /// The speed the phone itself had measured, so the card does not start over from none.
    private static func rate(of id: String, in state: Data) -> Double {
        let object = try? JSONSerialization.jsonObject(with: state) as? [String: Any]
        let items = object?["items"] as? [[String: Any]] ?? []
        return items.first { $0["id"] as? String == id }?["rate"] as? Double ?? 0
    }

    /// The push for a card: the phone's own state with where its downloads stand written over it.
    static func body(_ registration: DownloadCardRegistration, _ moments: [Moment], now: Date) -> Data? {
        guard var state = try? JSONSerialization.jsonObject(with: registration.state) as? [String: Any],
            var items = state["items"] as? [[String: Any]]
        else { return nil }
        for (file, moment) in zip(registration.files, moments) {
            guard let place = items.firstIndex(where: { $0["id"] as? String == file.id }) else { continue }
            items[place]["received"] = moment.received
            items[place]["rate"] = moment.rate
            items[place]["phase"] = moment.phase.rawValue
            items[place]["at"] = moment.at.timeIntervalSinceReferenceDate
        }
        state["items"] = items
        let aps: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970), "event": "update", "content-state": state,
            "stale-date": Int(now.addingTimeInterval(staleAfter).timeIntervalSince1970),
        ]
        return try? JSONSerialization.data(withJSONObject: ["aps": aps])
    }

    private func push(_ card: Card, _ moments: [Moment], urgent: Bool, now: Date) async {
        guard let transport, let body = Self.body(card.registration, moments, now: now) else { return }
        let token = card.registration.token
        let (status, reason) = await transport.pushLiveActivity(
            body: body, token: token, environment: card.registration.environment,
            priority: urgent ? "10" : "5")
        let said = moments.map { "\($0.phase.rawValue) \($0.received)" }.joined(separator: ", ")
        log("push \(status) for …\(token.suffix(6)): \(said)\(reason.map { " (\($0))" } ?? "")")
        if status == 410 || LiveActivityPusher.deadTokenReasons.contains(reason ?? "") { forget(token: token) }
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data("[downloads] \(message)\n".utf8))
    }
}

/// Which bytes a path holds right now, for a client that fetches a file in pieces: the pieces fit
/// together only while this stays the same. It goes out under a header of its own rather than as an
/// `ETag`, because a transfer daemon that sees one resumes a broken piece by itself with a range
/// counted from the file's start.
enum FileVersion {
    static let header = "X-File-Version"

    static func of(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
            let changed = info.st_mtimespec
        #else
            let changed = info.st_mtim
        #endif
        return "\(info.st_size)-\(changed.tv_sec)-\(changed.tv_nsec)"
    }
}
