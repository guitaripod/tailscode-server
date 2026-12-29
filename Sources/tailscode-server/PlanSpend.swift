import Foundation
import TranscriptKit

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// What the turns in this machine's transcripts would have cost at list prices, by when they ran.
///
/// A plan's limits are read as a percent of something Anthropic never names. Their percent follows
/// the list price of what was used, to within the rounding of a whole percent, so the money spent
/// since a window opened, over the share of it that is gone, is what the whole window is worth. This
/// machine knows only its own part of that money: an app adds up every machine on the account.
///
/// Every figure lands in a five-minute slot, so a window that opened at any moment can be added up
/// without another look at the transcripts, which only ever give up what they gained.
struct SpendSlots: Codable, Sendable, Equatable {
    static let slot: TimeInterval = 300
    /// A week, and a day for the reading that is taken just after one ended.
    static let keeps: TimeInterval = 8 * 86_400
    /// Counted up when a price or the way of counting changes, so what was saved is read again.
    static let version = 1

    var version = Self.version
    /// How far each transcript has been read.
    var offsets: [String: Int] = [:]
    /// Dollars by model, by slot.
    private(set) var dollars: [String: [Int: Double]] = [:]
    /// The calls already counted, with the slot each fell in. A call is one line for every block of
    /// its answer, and a fork copies the whole conversation it left, so the id is what counts once.
    private(set) var counted: [UInt64: Int] = [:]

    static func index(_ date: Date) -> Int { Int((date.timeIntervalSince1970 / slot).rounded(.down)) }

    mutating func count(id: String?, model: String, usd: Double, at: Date) {
        let slot = Self.index(at)
        if let id, counted.updateValue(slot, forKey: Self.hash(id)) != nil { return }
        dollars[model, default: [:]][slot, default: 0] += usd
    }

    /// What was spent from `start` on, by every model or by those whose id names `family`.
    func spent(since start: Date, family: String? = nil) -> Double {
        let first = Int((start.timeIntervalSince1970 / Self.slot).rounded())
        return dollars.reduce(0) { sum, entry in
            if let family, !entry.key.lowercased().contains(family.lowercased()) { return sum }
            return entry.value.reduce(sum) { $1.key >= first ? $0 + $1.value : $0 }
        }
    }

    /// Everything held, one model at a time: the last hours slot by slot, where a short window opens
    /// at any minute, and the days before them by the hour, where a week does.
    func table(now: Date) -> [UsageSpend] {
        let recent = Self.index(now.addingTimeInterval(-6 * 3600))
        return dollars.sorted { $0.key < $1.key }.map { model, slots in
            let points = slots.reduce(into: [Int: Double]()) { points, slot in
                points[slot.key >= recent ? slot.key : slot.key / 12 * 12, default: 0] += slot.value
            }.sorted { $0.key < $1.key }
            return UsageSpend(
                model: model, at: points.map { $0.key * Int(Self.slot) },
                usd: points.map { ($0.value * 10_000).rounded() / 10_000 })
        }
    }

    /// Forgets what no window still open can reach, and the transcripts that are gone.
    mutating func prune(now: Date, isThere: (String) -> Bool) {
        let first = Self.index(now.addingTimeInterval(-Self.keeps))
        dollars = dollars.mapValues { $0.filter { $0.key >= first } }.filter { !$0.value.isEmpty }
        counted = counted.filter { $0.value >= first }
        offsets = offsets.filter { isThere($0.key) }
    }

    /// FNV-1a, because a set of ids kept across restarts needs a hash that is the same in each.
    static func hash(_ id: String) -> UInt64 {
        id.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }
}

/// Reads what the transcripts gained into ``SpendSlots``.
enum PlanSpendScan {
    static func pass(root: URL, from slots: SpendSlots, now: Date) -> SpendSlots {
        var slots = slots
        let floor = now.addingTimeInterval(-SpendSlots.keeps)
        for transcript in WorkScan.transcripts(under: root) where transcript.modifiedAt >= floor {
            let path = transcript.url.path
            var offset = slots.offsets[path] ?? 0
            if transcript.size < offset { offset = 0 }
            guard transcript.size > offset else { continue }
            pooled {
                guard let data = try? Data(contentsOf: transcript.url, options: .mappedIfSafe) else { return }
                let end = read(data, from: offset, since: floor, into: &slots)
                slots.offsets[path] = end
            }
        }
        return slots
    }

    /// Counts the whole lines from `offset` on and answers where the last of them ended.
    static func read(_ data: Data, from offset: Int, since floor: Date, into slots: inout SpendSlots) -> Int {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return offset }
            var cursor = offset
            while cursor < raw.count, let newline = memchr(base + cursor, 0x0a, raw.count - cursor) {
                let length = base.distance(to: UnsafeRawPointer(newline)) - cursor
                let line = UnsafeRawBufferPointer(start: base + cursor, count: length)
                cursor += length + 1
                guard ByteSearch.contains(line, "\"output_tokens\""), ByteSearch.contains(line, "claude-") else {
                    continue
                }
                pooled { count(line, since: floor, into: &slots) }
            }
            return cursor
        }
    }

    private static func count(_ line: UnsafeRawBufferPointer, since floor: Date, into slots: inout SpendSlots) {
        if let at = WorkScan.timestamp(in: line), at < floor { return }
        guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            entry["type"] as? String == "assistant",
            let message = entry["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any],
            let model = message["model"] as? String, model.hasPrefix("claude-"),
            let at = (entry["timestamp"] as? String).flatMap(TranscriptParser.parseTimestamp), at >= floor
        else { return }
        slots.count(
            id: message["id"] as? String, model: model,
            usd: Rate.forModel(model).cost(of: TokenCounts(usage: usage)), at: at)
    }
}

/// When each of the plan's windows really opened.
///
/// A window opens where the one before it ended, except that a plan can change and an account can be
/// signed out of: the percent then falls, or its reset moves, before the window was over. What was
/// spent before that moment is no part of what the percent says now.
struct WindowOpenings: Codable, Sendable, Equatable {
    struct Seen: Codable, Sendable, Equatable {
        var resetsAt: Date
        var fraction: Double
        var openedAt: Date?
        /// The window was already partly used when it was first seen this way, by turns that cannot
        /// be told from the ones before it, so nothing can be worked out until it ends.
        var isUnknown = false
    }

    static let fall = 0.05
    static let sameReset: TimeInterval = 1800

    private(set) var seen: [String: Seen] = [:]

    static func span(_ key: String) -> TimeInterval? {
        switch key {
        case "session", "five_hour": 5 * 3600
        case "weekly_all", "weekly_scoped", "seven_day": 7 * 86_400
        default: nil
        }
    }

    /// Notes a reading and answers from when its spend counts, nil where that cannot be said.
    mutating func opening(of gauge: UsageGauge, now: Date) -> Date? {
        guard let span = Self.span(gauge.key), let resetsAt = gauge.resetsAt.flatMap(BridgeTimestamps.date),
            resetsAt > now
        else { return nil }
        let name = gauge.key + "/" + gauge.label
        var next = Seen(resetsAt: resetsAt, fraction: gauge.fraction)
        if let before = seen[name], before.resetsAt > now {
            let isMoved = abs(before.resetsAt.timeIntervalSince(resetsAt)) >= Self.sameReset
            if isMoved || gauge.fraction < before.fraction - Self.fall {
                next.openedAt = now
                next.isUnknown = gauge.fraction > 0.02
            } else {
                next.openedAt = before.openedAt
                next.isUnknown = before.isUnknown
            }
        }
        seen[name] = next
        guard !next.isUnknown else { return nil }
        return next.openedAt ?? resetsAt.addingTimeInterval(-span)
    }
}

/// Keeps ``SpendSlots`` up with the transcripts and lays each window's spend beside its percent.
actor PlanSpend {
    static let shared = PlanSpend(
        root: URL(fileURLWithPath: ClaudeFolder.path()).appending(path: "projects"),
        file: URL(fileURLWithPath: ServerIdentity.homeFolder()).appending(path: "plan-spend.json"))

    private struct Saved: Codable {
        var slots: SpendSlots
        var openings: WindowOpenings
        var machine: String?
    }

    /// The least time between two looks at the transcripts, and between two writes of what was read.
    private static let rescanAfter: TimeInterval = 20
    private static let saveAfter: TimeInterval = 600
    /// How long a reading of the limits waits for the money. The first look at a machine's week can
    /// take longer, and the percent goes out without it.
    private static let patience: TimeInterval = 2

    /// Names the transcripts counted here, whatever address an app reaches this machine by.
    private(set) var machine = UUID().uuidString

    private let root: URL
    private let file: URL
    private var slots = SpendSlots()
    private var openings = WindowOpenings()
    private var isLoaded = false
    private var isComplete = false
    private var scanning: Task<Void, Never>?
    private var scannedAt: Date?
    private var savedAt = Date.distantPast

    init(root: URL, file: URL) {
        self.root = root
        self.file = file
    }

    /// Starts reading in the background, so the first app to ask finds the money already counted.
    func warm() { _ = scan() }

    /// `gauges` with what this machine spent in each window, where that is known.
    func counted(_ gauges: [UsageGauge], now: Date = Date()) async -> [UsageGauge] {
        if let scan = scan(now: now) { await PassWait.wait(for: scan, atMost: Self.patience) }
        guard isComplete else { return gauges }
        return gauges.map { gauge in
            guard let opened = openings.opening(of: gauge, now: now) else { return gauge }
            var gauge = gauge
            let family = gauge.key == "weekly_scoped" ? gauge.label.components(separatedBy: " · ").last : nil
            gauge.spentUSD = (slots.spent(since: opened, family: family) * 100).rounded() / 100
            gauge.spentSince = BridgeTimestamps.string(opened)
            return gauge
        }
    }

    /// What this machine spent and when, nil until the first count is done.
    func table(now: Date = Date()) async -> [UsageSpend]? {
        if let scan = scan(now: now) { await PassWait.wait(for: scan, atMost: Self.patience) }
        return isComplete ? slots.table(now: now) : nil
    }

    private func scan(now: Date = Date()) -> Task<Void, Never>? {
        if let scanning { return scanning }
        if let scannedAt, now.timeIntervalSince(scannedAt) < Self.rescanAfter { return nil }
        load()
        let (root, slots) = (root, slots)
        let task = Task.detached(priority: .utility) { [weak self] in
            let read = PlanSpendScan.pass(root: root, from: slots, now: now)
            await self?.absorb(read)
        }
        scanning = task
        return task
    }

    private func absorb(_ read: SpendSlots) {
        slots = read
        scanning = nil
        scannedAt = Date()
        let isFirst = !isComplete
        isComplete = true
        guard isFirst || Date().timeIntervalSince(savedAt) >= Self.saveAfter else { return }
        slots.prune(now: Date()) { access($0, F_OK) == 0 }
        savedAt = Date()
        guard let data = try? JSONEncoder().encode(Saved(slots: slots, openings: openings, machine: machine))
        else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func load() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data)
        else { return }
        openings = saved.openings
        machine = saved.machine ?? machine
        if saved.slots.version == SpendSlots.version { slots = saved.slots }
    }
}
