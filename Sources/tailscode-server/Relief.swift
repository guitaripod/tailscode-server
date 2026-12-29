import Foundation

/// What the machine and the work on it look like at one moment.
struct ReliefReading: Sendable, Equatable {
    /// The part of the last ten seconds, in percent, in which nothing on the machine that wanted
    /// to run could, for want of memory.
    var machineStall: Double
    /// The same for the processes this server started alone.
    var workStall: Double
    var groups: [WorkGroupReading]
    var totalMemory: UInt64
}

enum ReliefAct: Sendable, Equatable {
    case nothing
    /// End what conversations left behind: processes still running long after the CLI that
    /// started them went away.
    case endAbandoned([WorkGroupReading])
    /// End one conversation's processes, the one holding the most.
    case end(WorkGroupReading)
    /// The machine is stalling and nothing this server started is large enough to be why.
    case notOurs
}

/// When a machine stalling on memory is this server's work to mend, and what to end to mend it.
///
/// A machine out of memory does not stop: it spends its time moving pages to disk and back, every
/// process a little slower each second, until somebody restarts the server and takes every
/// conversation down to free what one of them held. That somebody can be the server, and it can
/// take one. It acts only on a stall that has held for `hold` seconds, first on what was left
/// behind by conversations that are over, then on the single conversation holding the most, and
/// between acts it rests so the kernel's ten-second figure can come down before it is read again.
/// A stall the work is too small to have caused is left alone and said once.
struct ReliefJudge: Sendable, Equatable {
    var machineLimit = 25.0
    var workLimit = 40.0
    var hold = 30.0
    var rest = 45.0
    /// How long a conversation's processes must have been without the CLI that started them
    /// before they count as left behind.
    var abandonedAfter = 600.0
    /// The least all the work together must hold, as a part of the machine's memory, for a stall
    /// the whole machine is in to be the work's doing.
    var causeShare = 0.1
    var causeFloor: UInt64 = 1 << 30

    private(set) var strainedSince: Double?
    private(set) var restUntil = 0.0
    private var saidNotOurs = false

    mutating func judge(_ reading: ReliefReading, at now: Double) -> ReliefAct {
        let byWork = reading.workStall >= workLimit
        let byMachine = reading.machineStall >= machineLimit
        guard byWork || byMachine else {
            strainedSince = nil
            saidNotOurs = false
            return .nothing
        }
        let since = strainedSince ?? now
        strainedSince = since
        guard now - since >= hold, now >= restUntil else { return .nothing }
        let abandoned = reading.groups.filter { ($0.abandonedFor ?? 0) >= abandonedAfter }
        if !abandoned.isEmpty {
            restUntil = now + rest
            return .endAbandoned(abandoned)
        }
        let least = byWork ? 1 : max(causeFloor, UInt64(Double(reading.totalMemory) * causeShare))
        let held = reading.groups.reduce(UInt64(0)) { $0 + $1.footprint }
        guard held >= least, let heaviest = reading.groups.max(by: { $0.footprint < $1.footprint }),
            heaviest.footprint > 0
        else {
            guard !saidNotOurs else { return .nothing }
            saidNotOurs = true
            return .notOurs
        }
        restUntil = now + rest
        return .end(heaviest)
    }
}

/// One thing the server did to keep the machine answering, as it is told afterwards.
struct ReliefEvent: Sendable, Equatable, Codable {
    var at: Date
    /// `ended`, `abandoned` or `not-ours` for what the server decided, and `out-of-memory` for a
    /// conversation the kernel ended at the limit on the work's memory.
    var kind: String
    var label: String?
    var bytes: UInt64?
    var processes: Int?
    var machineStall: Double
    var workStall: Double
}

/// The thread that keeps the work in its place: moves strays out of the server's group, removes
/// groups nothing is left in, reads the pressure and carries out what ``ReliefJudge`` decides.
///
/// A thread of its own, like the watchdog, and for the same reason: it has to act at the moment
/// the rest of the process is least able to.
final class Warden: @unchecked Sendable {
    static let tick: Double = 3
    static let kept = 40

    private let groups: WorkGroups
    private let relieves: Bool
    private let lock = NSLock()
    private var events: [ReliefEvent] = []
    private var listener: (@Sendable (ReliefEvent) -> Void)?
    private var lastReading: ReliefReading?
    private var kernelKills: [String: UInt64] = [:]

    /// `BRIDGE_RELIEF=0` leaves a stalling machine to the person, as it was.
    init(groups: WorkGroups, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.groups = groups
        relieves = environment["BRIDGE_RELIEF"] != "0"
    }

    func observe(_ listener: @escaping @Sendable (ReliefEvent) -> Void) {
        lock.withLock { self.listener = listener }
    }

    var recent: [ReliefEvent] { lock.withLock { events } }
    var reading: ReliefReading? { lock.withLock { lastReading } }

    func start() {
        let thread = Thread { [self] in
            var judge = ReliefJudge()
            while true {
                pass(&judge, at: Watchdog.now())
                Thread.sleep(forTimeInterval: Self.tick)
            }
        }
        thread.name = "warden"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func pass(_ judge: inout ReliefJudge, at now: Double) {
        tellOfKernelKills()
        groups.sweep()
        let reading = ReliefReading(
            machineStall: Pressure.machineStall(), workStall: groups.workStall(),
            groups: groups.readings(), totalMemory: groups.totalMemory)
        lock.withLock { lastReading = reading }
        guard relieves else { return }
        switch judge.judge(reading, at: now) {
        case .nothing:
            return
        case .notOurs:
            tell(ReliefEvent(
                at: Date(), kind: "not-ours", label: nil, bytes: nil, processes: nil,
                machineStall: reading.machineStall, workStall: reading.workStall))
        case .endAbandoned(let left):
            for group in left where groups.end(group.label) {
                tell(Self.event("abandoned", group, reading))
            }
        case .end(let group):
            let event = Self.event("ended", group, reading)
            ReliefMarks.shared.mark(event)
            guard groups.end(group.label) else {
                ReliefMarks.shared.unmark(group.label)
                return
            }
            tell(event)
        }
    }

    /// Says which conversations the kernel ended since the last pass. Read before the sweep,
    /// which removes the group such a conversation leaves empty, and its count with it.
    private func tellOfKernelKills() {
        let kills = groups.memoryKills()
        for (label, count) in kills where count > (kernelKills[label] ?? 0) {
            let event = ReliefEvent(
                at: Date(), kind: "out-of-memory", label: label, bytes: groups.limits.memoryMax, processes: nil,
                machineStall: Pressure.machineStall(), workStall: groups.workStall())
            if ReliefMarks.shared.note(kernelKills: count, of: label) { ReliefMarks.shared.mark(event) }
            tell(event)
        }
        kernelKills = kills
        ReliefMarks.shared.keepCounts(of: Set(kills.keys))
    }

    private static func event(_ kind: String, _ group: WorkGroupReading, _ reading: ReliefReading) -> ReliefEvent {
        ReliefEvent(
            at: Date(), kind: kind, label: group.label, bytes: group.footprint,
            processes: group.processes, machineStall: reading.machineStall, workStall: reading.workStall)
    }

    private func tell(_ event: ReliefEvent) {
        FileHandle.standardError.write(Data("[relief] \(Self.line(event))\n".utf8))
        let listener = lock.withLock { () -> (@Sendable (ReliefEvent) -> Void)? in
            events.append(event)
            if events.count > Self.kept { events.removeFirst(events.count - Self.kept) }
            return self.listener
        }
        listener?(event)
    }

    static func line(_ event: ReliefEvent) -> String {
        let stall = "the machine stalled on memory \(Int(event.machineStall.rounded()))% of the time"
            + ", this server's work \(Int(event.workStall.rounded()))%"
        switch event.kind {
        case "not-ours":
            return "\(stall); nothing this server started holds enough to be why, so nothing was ended"
        case "out-of-memory":
            return "the kernel ended the work of \(event.label ?? "a conversation"): all the work together reached its limit of \(Self.size(event.bytes ?? 0))"
        case "abandoned":
            return "\(stall); ended \(event.processes ?? 0) processes left behind by \(event.label ?? "a conversation") holding \(Self.size(event.bytes ?? 0))"
        default:
            return "\(stall); ended the work of \(event.label ?? "a conversation"), \(event.processes ?? 0) processes holding \(Self.size(event.bytes ?? 0)), the most of any"
        }
    }

    /// `14.2 GB`, `640 MB`: memory at the size a person reads it.
    static func size(_ bytes: UInt64) -> String {
        let gigabytes = Double(bytes) / 1_073_741_824
        if gigabytes >= 1 { return String(format: "%.1f GB", gigabytes) }
        return "\(Int((Double(bytes) / 1_048_576).rounded())) MB"
    }

    /// What becomes of a conversation whose work was ended.
    enum Outlook: Sendable, Equatable {
        /// It goes on by itself once there is memory for it.
        case picksUp
        /// It was cut off and waits for the person.
        case waits
        /// Nothing was under way in it.
        case nothingLost
    }

    /// What the person reads in the conversation whose work was ended.
    static func notice(_ event: ReliefEvent, _ outlook: Outlook) -> String {
        let what: String
        if event.kind == "out-of-memory" {
            what = "everything the server's chats were running reached the limit on their memory together "
                + "(\(size(event.bytes ?? 0))), and this chat asked for more."
        } else {
            what = "it stalled on memory \(Int(max(event.machineStall, event.workStall).rounded()))% of the time, "
                + "and this chat's \(event.processes ?? 0) processes held \(size(event.bytes ?? 0)), the most of "
                + "any chat here."
        }
        switch outlook {
        case .picksUp:
            return "⏸ Paused this chat to keep the machine answering: \(what) It goes on by itself once there is "
                + "memory for it. Send a message to go on now."
        case .waits:
            return "⏹ Ended this chat's work to keep the machine answering: \(what) It does not go on by itself. "
                + "Send a message to go on from where it was. The chat is pinned until you unpin it."
        case .nothingLost:
            return "⏹ Ended what this chat had left running to keep the machine answering: \(what)"
        }
    }

    /// What the model reads at the head of the next message in that conversation.
    static func brief(_ event: ReliefEvent) -> String {
        let why = event.kind == "out-of-memory"
            ? "the kernel ended every process this conversation had started, your own included, because the "
                + "work on this machine reached its memory limit (\(size(event.bytes ?? 0))) and this "
                + "conversation asked for more. "
            : "the server ended every process this conversation had started, your own included, because the "
                + "machine was stalling on memory and they held \(size(event.bytes ?? 0)), more than any "
                + "other conversation. "
        return "[\(ServerIdentity.program)] Your last turn did not end by itself: \(why)Anything you had running "
            + "(builds, tests, servers, background commands) is gone and may have left work half done. Check the "
            + "state of what you were doing before you touch it, and do it this time in a way that holds less "
            + "memory at once: fewer jobs in parallel, one build at a time."
    }
}
