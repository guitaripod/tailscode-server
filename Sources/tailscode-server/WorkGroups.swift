import Foundation

/// How much of the machine the work this server starts may take, apart from the server itself.
struct WorkLimits: Sendable, Equatable {
    enum Share: Sendable, Equatable {
        case weight(Int)
        case idle
    }

    /// Bytes past which the kernel slows the work down and takes memory back from it.
    var memoryHigh: UInt64?
    /// Bytes the work can never pass: the kernel ends the conversation that asks for more.
    var memoryMax: UInt64?
    /// Bytes of the work that may be written out to swap. Work that has used this up and still
    /// wants more than `memoryHigh` is held back by the kernel, which is the stall the server
    /// reads and ends a conversation for; with no bound here it goes on trading pages with the
    /// swap device for hours instead, and takes the machine's disk with it.
    var swapMax: UInt64?
    var share: Share = .weight(100)

    static let highDefault = 0.6
    static let maxDefault = 0.8
    static let swapOfHigh = 0.5

    /// Read from `BRIDGE_WORK_MEMORY_HIGH`, `BRIDGE_WORK_MEMORY_MAX`, `BRIDGE_WORK_SWAP_MAX` and
    /// `BRIDGE_WORK_CPU`, each falling back to a part of the machine's memory or an ordinary
    /// share of the processor.
    static func read(environment: [String: String], totalMemory: UInt64) -> WorkLimits {
        var limits = WorkLimits(
            memoryHigh: UInt64(Double(totalMemory) * highDefault),
            memoryMax: UInt64(Double(totalMemory) * maxDefault))
        if let high = size(environment["BRIDGE_WORK_MEMORY_HIGH"], of: totalMemory) {
            limits.memoryHigh = high.bytes
        }
        if let most = size(environment["BRIDGE_WORK_MEMORY_MAX"], of: totalMemory) {
            limits.memoryMax = most.bytes
        }
        if let high = limits.memoryHigh, let most = limits.memoryMax, high > most {
            limits.memoryHigh = most
        }
        limits.swapMax = limits.memoryHigh.map { UInt64(Double($0) * swapOfHigh) }
        if let swap = size(environment["BRIDGE_WORK_SWAP_MAX"], of: totalMemory) {
            limits.swapMax = swap.bytes
        }
        if let share = share(environment["BRIDGE_WORK_CPU"]) { limits.share = share }
        return limits
    }

    struct Size: Equatable {
        /// Absent for `max`, which is no limit at all.
        var bytes: UInt64?
    }

    /// `10G`, `512M`, `60%`, a count of bytes, or `max`. Nothing for a value that is none of them.
    static func size(_ text: String?, of total: UInt64) -> Size? {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else {
            return nil
        }
        if text == "max" || text == "infinity" || text == "none" { return Size(bytes: nil) }
        if text.hasSuffix("%") {
            guard let percent = Double(text.dropLast()), percent > 0, percent <= 100 else { return nil }
            return Size(bytes: UInt64(Double(total) * percent / 100))
        }
        let units: [(suffix: String, factor: Double)] = [
            ("k", 1024), ("m", 1_048_576), ("g", 1_073_741_824), ("t", 1_099_511_627_776),
        ]
        var number = text
        var factor = 1.0
        for unit in units {
            for suffix in [unit.suffix + "ib", unit.suffix + "b", unit.suffix] where number.hasSuffix(suffix) {
                number = String(number.dropLast(suffix.count))
                factor = unit.factor
                break
            }
            if factor != 1 { break }
        }
        guard let value = Double(number.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return Size(bytes: UInt64(value * factor))
    }

    /// `idle`, or a weight from 1 to 10000 as the kernel counts them.
    static func share(_ text: String?) -> Share? {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else {
            return nil
        }
        if text == "idle" { return .idle }
        guard let weight = Int(text), (1...10_000).contains(weight) else { return nil }
        return .weight(weight)
    }
}

/// What one conversation's processes hold, as the kernel counts it.
struct WorkGroupReading: Sendable, Equatable, Codable {
    var label: String
    /// Memory nothing can be given back from without writing it out: the processes' own and shared.
    var resident: UInt64
    var swapped: UInt64
    var processes: Int
    /// How long ago the last process the server started in it ended, while others it left behind
    /// still run. Absent while one the server started is alive.
    var abandonedFor: TimeInterval?

    var footprint: UInt64 { resident + swapped }
}

/// The server standing apart from the work it starts.
///
/// Under systemd every process a turn starts lands in the service's one control group, beside the
/// server. A limit on that group slows the server down with the builds it hosts, and a hundred
/// busy children each take the same share of the processor as the server does, so the one process
/// a person has to reach to stop a runaway is the one that stops answering. A service handed its
/// own subtree (`Delegate=yes`) divides it: the server in one leaf, never swapped out and first
/// at the processor, and each conversation's processes in a leaf of their own under `work`, where
/// the limits belong, where what a conversation holds can be read, and where one can be ended
/// whole without touching another.
final class WorkGroups: @unchecked Sendable {
    static let serverLeaf = "server"
    static let workBranch = "work"
    static let strays = "strays"

    let root: String
    let limits: WorkLimits
    let totalMemory: UInt64
    private let lock = NSLock()
    private var living: [String: Int] = [:]
    private var emptiedAt: [String: Date] = [:]
    private var seenInServer: Set<Int32> = []

    /// The groups of this process, once made. Absent wherever the server was not handed a subtree
    /// of its own: another system, a terminal, a unit without `Delegate=yes`.
    nonisolated(unsafe) private(set) static var current: WorkGroups?

    init(root: String, limits: WorkLimits, totalMemory: UInt64 = Machine.totalMemory()) {
        self.root = root
        self.limits = limits
        self.totalMemory = totalMemory
    }

    var serverPath: String { "\(root)/\(Self.serverLeaf)" }
    var workPath: String { "\(root)/\(Self.workBranch)" }

    func path(of label: String) -> String { "\(workPath)/\(Self.leafName(label))" }

    /// A label as a directory name: a conversation's id is one already, anything else is cut down
    /// to the characters a control group may be called by.
    static func leafName(_ label: String) -> String {
        let kept = label.unicodeScalars.map { scalar -> Character in
            let allowed =
                scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
            return allowed ? Character(scalar) : "_"
        }
        let name = String(String(kept).prefix(96))
        return name.isEmpty ? strays : name
    }

    /// Divides the service's control group and moves this process into its own leaf. Returns
    /// nothing, changing nothing, when the group is not this process's to divide.
    @discardableResult
    static func arrange(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> WorkGroups? {
        #if os(Linux)
            guard environment["BRIDGE_WORK_GROUPS"] != "0" else { return nil }
            guard let own = ownGroup(), isDelegated(environment: environment) else { return nil }
            let total = Machine.totalMemory()
            let groups = WorkGroups(
                root: own, limits: .read(environment: environment, totalMemory: total), totalMemory: total)
            guard groups.divide(pid: getpid()) else { return nil }
            current = groups
            return groups
        #else
            return nil
        #endif
    }

    /// Makes the two branches, moves `pid` into the server's, anything else found beside it into
    /// the strays, and puts every limit where it belongs. A group can hand its controllers down
    /// only once no process stands in it, so the moves come first. False when the kernel refuses
    /// the server's own move, which leaves everything as it was.
    func divide(pid: Int32) -> Bool {
        let manager = FileManager.default
        for path in [serverPath, workPath, "\(workPath)/\(Self.strays)"] {
            try? manager.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        guard Self.put("\(pid)", to: "\(serverPath)/cgroup.procs") else { return false }
        for other in Self.pids(in: root) where other != pid {
            Self.put("\(other)", to: "\(workPath)/\(Self.strays)/cgroup.procs")
        }
        let controllers = Self.read("\(root)/cgroup.controllers")?
            .split(whereSeparator: \.isWhitespace).map { "+\($0)" }.joined(separator: " ") ?? ""
        if !controllers.isEmpty {
            Self.put(controllers, to: "\(root)/cgroup.subtree_control")
            Self.put(controllers, to: "\(workPath)/cgroup.subtree_control")
        }
        Self.put("10000", to: "\(serverPath)/cpu.weight")
        Self.put("0", to: "\(serverPath)/memory.swap.max")
        switch limits.share {
        case .idle: Self.put("1", to: "\(workPath)/cpu.idle")
        case .weight(let weight): Self.put("\(weight)", to: "\(workPath)/cpu.weight")
        }
        Self.put(limits.memoryHigh.map(String.init) ?? "max", to: "\(workPath)/memory.high")
        Self.put(limits.memoryMax.map(String.init) ?? "max", to: "\(workPath)/memory.max")
        Self.put(limits.swapMax.map(String.init) ?? "max", to: "\(workPath)/memory.swap.max")
        return true
    }

    /// The command that starts `executable` inside the group named `label`: this program, asked
    /// to step into the group and become the other. A program that cannot be run is handed back
    /// untouched, so the caller hears of it the way it always did.
    func entering(
        _ label: String, executable: String, arguments: [String]
    ) -> (executable: String, arguments: [String]) {
        guard access(executable, X_OK) == 0, let procs = admit(label) else {
            return (executable, arguments)
        }
        return (WorkEntry.program, [WorkEntry.command, procs, executable] + arguments)
    }

    /// Makes the group for `label` and counts one more process the server started in it. The path
    /// a process writes its id to in order to join, or nothing when the group could not be made.
    func admit(_ label: String) -> String? {
        let name = Self.leafName(label)
        let path = "\(workPath)/\(name)"
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        guard FileManager.default.fileExists(atPath: "\(path)/cgroup.procs") else { return nil }
        Self.put("1", to: "\(path)/memory.oom.group")
        lock.withLock {
            living[name, default: 0] += 1
            emptiedAt[name] = nil
        }
        return "\(path)/cgroup.procs"
    }

    /// A process the server started in `label`'s group has ended.
    func closed(_ label: String, at moment: Date = Date()) {
        let name = Self.leafName(label)
        lock.withLock {
            let left = (living[name] ?? 1) - 1
            if left > 0 {
                living[name] = left
            } else {
                living[name] = nil
                emptiedAt[name] = moment
            }
        }
    }

    /// Moves whatever the server started without saying whose it was (a terminal's shell, a
    /// helper) out of the server's leaf, and removes the groups nothing is left in.
    ///
    /// A process is moved only once it has been seen in the server's leaf on two passes running,
    /// and never while it is still this program stepping into a group: that one moves itself, and
    /// a move made here from a list read a moment earlier would land after its own and undo it.
    func sweep(own: Int32 = getpid()) {
        let inServer = Set(Self.pids(in: serverPath).filter { $0 != own })
        let lingering = lock.withLock { () -> Set<Int32> in
            defer { seenInServer = inServer }
            return inServer.intersection(seenInServer)
        }
        let strays = lingering.filter { !Self.isEntering($0) }
        if !strays.isEmpty, let procs = strayProcs() {
            for pid in strays { Self.put("\(pid)", to: procs) }
        }
        for name in groupNames() where Self.pids(in: "\(workPath)/\(name)").isEmpty {
            let held = lock.withLock { living[name] != nil }
            guard !held, rmdir("\(workPath)/\(name)") == 0 else { continue }
            lock.withLock { emptiedAt[name] = nil }
        }
    }

    /// Whether `pid` is this program on its way into a group (``WorkEntry``), not yet the program
    /// it is about to become.
    static func isEntering(_ pid: Int32) -> Bool {
        guard let data = ProcessProbe.readProcFile("/proc/\(pid)/cmdline") else { return false }
        let words = data.split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false)
        return words.count > 1 && String(decoding: words[1], as: UTF8.self) == WorkEntry.command
    }

    private func strayProcs() -> String? {
        let path = "\(workPath)/\(Self.strays)"
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        let procs = "\(path)/cgroup.procs"
        return FileManager.default.fileExists(atPath: procs) ? procs : nil
    }

    private func groupNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: workPath)) ?? []).filter { name in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: "\(workPath)/\(name)", isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }

    /// What every conversation's group holds right now.
    func readings(now: Date = Date()) -> [WorkGroupReading] {
        let (alive, emptied) = lock.withLock { (living, emptiedAt) }
        return groupNames().compactMap { name in
            let path = "\(workPath)/\(name)"
            let processes = Self.pids(in: path).count
            guard processes > 0 else { return nil }
            let stat = Self.fields(Self.read("\(path)/memory.stat") ?? "")
            let abandoned: TimeInterval? =
                alive[name] == nil && name != Self.strays
                ? emptied[name].map { max(0, now.timeIntervalSince($0)) } : nil
            return WorkGroupReading(
                label: name, resident: (stat["anon"] ?? 0) + (stat["shmem"] ?? 0),
                swapped: Self.number("\(path)/memory.swap.current") ?? 0, processes: processes,
                abandonedFor: abandoned)
        }
    }

    /// How much of the last ten seconds every process of the work stood waiting for memory.
    func workStall() -> Double { Pressure.full10(Self.read("\(workPath)/memory.pressure") ?? "") }

    /// Ends every process in `label`'s group at once, children and all. False when nothing was
    /// there to end.
    @discardableResult
    func end(_ label: String) -> Bool {
        let group = path(of: label)
        return Self.put("1", to: "\(group)/cgroup.kill") || Self.endEach(in: group)
    }

    /// Ends all the work, every conversation's at once: the way out at shutdown.
    @discardableResult
    func endAll() -> Bool {
        if Self.put("1", to: "\(workPath)/cgroup.kill") { return true }
        return groupNames().reduce(false) { Self.endEach(in: "\(workPath)/\($1)") || $0 }
    }

    /// Ends a group's processes one by one, for a kernel from before a group could be ended by
    /// one write (5.14). Asked three times, since a process can start another between the
    /// reading and the signal.
    private static func endEach(in group: String) -> Bool {
        var ended = false
        for _ in 0..<3 {
            let pids = Self.pids(in: group)
            guard !pids.isEmpty else { break }
            for pid in pids where kill(pid, SIGKILL) == 0 { ended = true }
            usleep(50_000)
        }
        return ended
    }

    /// How many times the kernel has ended a process in each group for reaching the limit on
    /// the work's memory.
    func memoryKills() -> [String: UInt64] {
        var kills: [String: UInt64] = [:]
        for name in groupNames() {
            let events = Self.fields(Self.read("\(workPath)/\(name)/memory.events") ?? "")
            if let count = events["oom_group_kill"] ?? events["oom_kill"], count > 0 { kills[name] = count }
        }
        return kills
    }

    /// The same for one group, nothing when it was never ended or is gone.
    func memoryKills(of label: String) -> UInt64? {
        guard let text = Self.read("\(path(of: label))/memory.events") else { return nil }
        let events = Self.fields(text)
        return (events["oom_group_kill"] ?? events["oom_kill"]).flatMap { $0 > 0 ? $0 : nil }
    }

    /// The control group this process stands in, as a directory.
    static func ownGroup() -> String? {
        guard let text = ProcessProbe.readProcText("/proc/self/cgroup") else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("0::") {
            let path = "/sys/fs/cgroup" + line.dropFirst(3)
            return FileManager.default.fileExists(atPath: "\(path)/cgroup.procs") ? path : nil
        }
        return nil
    }

    /// Whether the service manager says the group is the service's own to divide. systemd moves
    /// processes back and removes what it finds in a group it was not told to leave alone.
    static func isDelegated(environment: [String: String]) -> Bool {
        if environment["BRIDGE_WORK_GROUPS"] == "1" { return true }
        guard environment["INVOCATION_ID"] != nil, let unit = UpdateService.systemdUnit() else {
            return false
        }
        return Shell.run("systemctl", ["--user", "show", unit, "-p", "Delegate", "--value"], timeout: 10)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
    }

    static func pids(in group: String) -> [Int32] {
        (read("\(group)/cgroup.procs") ?? "").split(separator: "\n").compactMap { Int32($0) }
    }

    static func number(_ path: String) -> UInt64? {
        read(path).flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// `name value` lines as a table, the way the kernel writes a group's statistics.
    static func fields(_ text: String) -> [String: UInt64] {
        var table: [String: UInt64] = [:]
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ")
            guard words.count == 2, let value = UInt64(words[1]) else { continue }
            table[String(words[0])] = value
        }
        return table
    }

    static func read(_ path: String) -> String? {
        ProcessProbe.readProcText(path)
    }

    /// One write to a kernel file, which takes a value whole or refuses it.
    @discardableResult
    static func put(_ value: String, to path: String) -> Bool {
        let descriptor = open(path, O_WRONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return value.withCString { write(descriptor, $0, strlen($0)) } >= 0
    }
}

/// One process's place in a conversation's group, from the command that starts it there to the
/// moment it has ended.
struct WorkSeat: Sendable {
    private let label: String?

    /// The command to run in place of `executable` so that it starts in `label`'s group, and the
    /// seat to leave when the process ends or fails to start. Both are the caller's own where
    /// there are no groups or no label.
    static func take(
        _ label: String?, executable: String, arguments: [String]
    ) -> (executable: String, arguments: [String], seat: WorkSeat) {
        guard let label, let groups = WorkGroups.current else {
            return (executable, arguments, WorkSeat(label: nil))
        }
        let entered = groups.entering(label, executable: executable, arguments: arguments)
        let seated = entered.executable != executable
        return (entered.executable, entered.arguments, WorkSeat(label: seated ? label : nil))
    }

    func leave() {
        guard let label else { return }
        WorkGroups.current?.closed(label)
    }
}

/// How long processes stood waiting for memory, as the kernel reports pressure.
enum Pressure {
    /// The `full avg10` figure of a pressure file: the part of the last ten seconds in which
    /// nothing that wanted to run could, in percent.
    static func full10(_ text: String) -> Double {
        for line in text.split(separator: "\n") where line.hasPrefix("full ") {
            for word in line.split(separator: " ") where word.hasPrefix("avg10=") {
                return Double(word.dropFirst(6)) ?? 0
            }
        }
        return 0
    }

    static func machineStall() -> Double {
        full10(ProcessProbe.readProcText("/proc/pressure/memory") ?? "")
    }
}

enum Machine {
    static func totalMemory() -> UInt64 { ProcessInfo.processInfo.physicalMemory }
}

/// This program stepping into a control group and then becoming another program.
///
/// A child is born into its parent's group, and the server's is the one group the work must not
/// be in. Moving a child after it starts leaves whatever it started in the meantime behind, so
/// the child moves itself before it is anything: `enter-work <cgroup.procs> <program> [args]`
/// writes its own id into the group, makes itself the first thing the kernel ends when the
/// machine runs out of memory, and replaces itself with the program, which keeps the process id,
/// the pipes and the working directory the server gave it. It also takes back the one thing a
/// child must not inherit from a server: the server reads its request to stop off a queue and so
/// ignores the signal, and a program started ignoring it cannot be asked to stop at all.
enum WorkEntry {
    static let command = "enter-work"
    static let program = "/proc/self/exe"
    static let killFirst = "600"
    private static let busyAttempts = 5

    static func isRequest(_ arguments: [String]) -> Bool {
        arguments.count >= 4 && arguments[1] == command
    }

    /// Never returns: the process becomes the program, or ends saying why it could not.
    static func run() -> Never {
        let arguments = CommandLine.arguments
        WorkGroups.put("\(getpid())", to: arguments[2])
        WorkGroups.put(killFirst, to: "/proc/self/oom_score_adj")
        signal(SIGTERM, SIG_DFL)
        let argv = CommandLine.unsafeArgv + 3
        for attempt in 1...busyAttempts {
            execv(arguments[3], argv)
            guard errno == ETXTBSY, attempt < busyAttempts else { break }
            usleep(useconds_t(attempt * 40_000))
        }
        let reason = String(cString: strerror(errno))
        FileHandle.standardError.write(Data("\(ServerIdentity.program): could not run \(arguments[3]): \(reason)\n".utf8))
        exit(127)
    }
}
