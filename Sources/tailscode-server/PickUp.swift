import Foundation

/// A chat whose work was ended to free memory and goes on by itself, as a list says it.
struct PendingWork: Codable, Sendable, Equatable {
    static let memory = "memory"

    var since: Date
    var reason: String
    /// What its processes held when they were ended.
    var bytes: UInt64?
    /// False once it was ended so often in a row that it waits for the person instead.
    var picksUp: Bool
}

/// Which chats' work was just ended to free memory, known before the turn that ending closes is
/// settled.
///
/// The thread that ends the work is not the one that hears the process go, and the turn may be
/// settled before word of the ending arrives. A turn that is closing asks here why.
final class ReliefMarks: @unchecked Sendable {
    static let shared = ReliefMarks()
    static let fresh: TimeInterval = 60

    private let lock = NSLock()
    private var marks: [String: ReliefEvent] = [:]
    private var counted: [String: UInt64] = [:]

    func mark(_ event: ReliefEvent) {
        guard let label = event.label else { return }
        lock.withLock { marks[label] = event }
    }

    func unmark(_ label: String) {
        lock.withLock { marks[label] = nil }
    }

    /// Notes how often the kernel has ended the work of `label`. False when a closing turn already
    /// asked and was told, so the same ending is never told to the turn after it.
    func note(kernelKills count: UInt64, of label: String) -> Bool {
        lock.withLock {
            guard count > (counted[label] ?? 0) else { return false }
            counted[label] = count
            return true
        }
    }

    /// Forgets the counts of groups that are gone: a group made again counts from nothing.
    func keepCounts(of labels: Set<String>) {
        lock.withLock { counted = counted.filter { labels.contains($0.key) } }
    }

    /// The ending that closed the turn `label` began at `start`, told once.
    func claim(_ label: String, since start: Date, groups: WorkGroups? = .current) -> ReliefEvent? {
        if let mark = lock.withLock({ marks.removeValue(forKey: label) }), mark.at >= start,
            Date().timeIntervalSince(mark.at) < Self.fresh
        {
            return mark
        }
        guard let groups, let kills = groups.memoryKills(of: label), note(kernelKills: kills, of: label) else {
            return nil
        }
        return ReliefEvent(
            at: Date(), kind: "out-of-memory", label: label, bytes: groups.limits.memoryMax, processes: nil,
            machineStall: Pressure.machineStall(), workStall: groups.workStall())
    }
}

/// A chat waiting for memory, as the one who decides when it goes on sees it.
struct WaitingWork: Sendable, Equatable {
    var id: String
    var waited: TimeInterval
    var bytes: UInt64
    /// How often in a row its work was ended, this time included.
    var endings: Int
}

/// When a chat that was ended to free memory is picked back up.
///
/// The machine has to have been quiet for a while, not only a moment, and to have room for what
/// the chat held. One goes at a time and the next waits until what the first starts has shown
/// itself. A chat that is ended again right away waits longer each time, and after `attempts` it
/// is left to the person. No chat asks for more than half of what all of them may take, and it asks
/// for less the longer it waits: its model is told to hold less, and one that held more than is
/// ever free must not wait on a machine that is doing nothing.
struct PickUpJudge: Sendable, Equatable {
    static let attempts = 3
    /// How long an ending counts towards the ones in a row.
    static let remembered: TimeInterval = 3 * 3_600

    var quiet = 60.0
    var quietLimit = 5.0
    var rest = 120.0

    private(set) var quietSince: Double?
    private(set) var restUntil = 0.0

    /// `BRIDGE_PICK_UP`: seconds the machine must have been quiet, `0` to leave every chat to the
    /// person.
    static func quiet(environment: [String: String]) -> Double {
        environment["BRIDGE_PICK_UP"].flatMap(Double.init).map { max(0, $0) } ?? 60
    }

    static func delay(afterEndings endings: Int) -> TimeInterval {
        switch endings {
        case ...1: return 0
        case 2: return 300
        default: return 900
        }
    }

    static func room(for work: WaitingWork, most: UInt64 = .max) -> UInt64 {
        let asked = min(work.bytes, most / 2)
        switch work.waited {
        case ..<600: return asked
        case ..<1_800: return asked / 2
        default: return 0
        }
    }

    /// The chat to pick up now, if any: the one that has waited longest of those that fit.
    mutating func next(
        _ waiting: [WaitingWork], stall: Double, room: UInt64, most: UInt64 = .max, at now: Double
    ) -> String? {
        guard stall < quietLimit else {
            quietSince = nil
            return nil
        }
        let since = quietSince ?? now
        quietSince = since
        guard now - since >= quiet, now >= restUntil else { return nil }
        let ready = waiting.filter {
            $0.waited >= Self.delay(afterEndings: $0.endings) && Self.room(for: $0, most: most) <= room
        }
        guard let chosen = ready.max(by: { $0.waited < $1.waited }) else { return nil }
        restUntil = now + min(rest, quiet * 2)
        return chosen.id
    }
}

/// How much memory a chat may take now: what the machine has free, and what the work together may
/// still take before the kernel holds it back.
enum MemoryRoom {
    static func now(groups: WorkGroups? = .current) -> UInt64 {
        let free = available(ProcessProbe.readProcText("/proc/meminfo") ?? "") ?? .max
        guard let groups, let high = groups.limits.memoryHigh else { return free }
        let held = groups.readings().reduce(UInt64(0)) { $0 + $1.resident }
        return min(free, high > held ? high - held : 0)
    }

    /// The most the work of every chat together may ever take.
    static func most(groups: WorkGroups? = .current) -> UInt64 {
        groups?.limits.memoryHigh ?? total(ProcessProbe.readProcText("/proc/meminfo") ?? "") ?? .max
    }

    static func available(_ text: String) -> UInt64? { field("MemAvailable:", of: text) }

    static func total(_ text: String) -> UInt64? { field("MemTotal:", of: text) }

    private static func field(_ name: String, of text: String) -> UInt64? {
        for line in text.split(separator: "\n") where line.hasPrefix(name) {
            return line.split(separator: " ").dropFirst().first.flatMap { UInt64($0) }.map { $0 * 1024 }
        }
        return nil
    }
}

/// Picks up the chats that wait for memory, for as long as the server runs.
func runPickUps(_ store: SessionStore, warden: Warden?, every seconds: Double = 5) async {
    var judge = PickUpJudge()
    judge.quiet = PickUpJudge.quiet(environment: ProcessInfo.processInfo.environment)
    guard judge.quiet > 0 else { return }
    while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(seconds))
        let waiting = await store.waitingForMemory()
        let stall = max(Pressure.machineStall(), warden?.reading?.workStall ?? 0)
        guard
            let id = judge.next(
                waiting, stall: stall, room: waiting.isEmpty ? 0 : MemoryRoom.now(), most: MemoryRoom.most(),
                at: Watchdog.now())
        else { continue }
        FileHandle.standardError.write(Data("[relief] the machine is quiet again; picking \(id) back up\n".utf8))
        await store.pickUp(id)
    }
}
