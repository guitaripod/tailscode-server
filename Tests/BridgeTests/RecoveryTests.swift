import Foundation
import Testing

@testable import tailscode_server

@Suite("What the work may take")
struct WorkLimitsTests {
    static let total: UInt64 = 64 << 30

    @Test(
        "A size is read the way a person writes one",
        arguments: [
            ("10G", UInt64(10) << 30), ("10g", UInt64(10) << 30), ("10GiB", UInt64(10) << 30),
            ("512M", UInt64(512) << 20), ("512mb", UInt64(512) << 20), ("4096", UInt64(4096)),
            ("1.5G", UInt64(1_610_612_736)), ("50%", UInt64(32) << 30), (" 2T ", UInt64(2) << 40),
        ])
    func readsSizes(text: String, bytes: UInt64) {
        #expect(WorkLimits.size(text, of: Self.total) == WorkLimits.Size(bytes: bytes))
    }

    @Test("No limit is said as max, and nonsense is nothing", arguments: ["max", "infinity", "none"])
    func readsNoLimit(text: String) {
        #expect(WorkLimits.size(text, of: Self.total) == WorkLimits.Size(bytes: nil))
    }

    @Test("What is not a size is not read as one", arguments: ["", "lots", "-4G", "0", "140%", "G"])
    func refusesNonsense(text: String) {
        #expect(WorkLimits.size(text, of: Self.total) == nil)
    }

    @Test("Unset, the work may take parts of the machine and half its soft limit again in swap")
    func defaults() {
        let limits = WorkLimits.read(environment: [:], totalMemory: Self.total)
        #expect(limits.memoryHigh == UInt64(Double(Self.total) * 0.6))
        #expect(limits.memoryMax == UInt64(Double(Self.total) * 0.8))
        #expect(limits.swapMax == limits.memoryHigh.map { $0 / 2 })
        #expect(limits.share == .weight(100))
    }

    @Test("Each limit is the machine's own when it says one")
    func readsTheEnvironment() {
        let limits = WorkLimits.read(
            environment: [
                "BRIDGE_WORK_MEMORY_HIGH": "16G", "BRIDGE_WORK_MEMORY_MAX": "24G",
                "BRIDGE_WORK_SWAP_MAX": "max", "BRIDGE_WORK_CPU": "idle",
            ], totalMemory: Self.total)
        #expect(limits.memoryHigh == UInt64(16) << 30)
        #expect(limits.memoryMax == UInt64(24) << 30)
        #expect(limits.swapMax == nil)
        #expect(limits.share == .idle)
    }

    @Test("A soft limit above the hard one is brought down to it")
    func keepsHighUnderMax() {
        let limits = WorkLimits.read(
            environment: ["BRIDGE_WORK_MEMORY_HIGH": "32G", "BRIDGE_WORK_MEMORY_MAX": "8G"],
            totalMemory: Self.total)
        #expect(limits.memoryHigh == UInt64(8) << 30)
    }

    @Test("A share of the processor is idle or a weight the kernel takes")
    func readsShares() {
        #expect(WorkLimits.share("idle") == .idle)
        #expect(WorkLimits.share("20") == .weight(20))
        #expect(WorkLimits.share("0") == nil)
        #expect(WorkLimits.share("20000") == nil)
        #expect(WorkLimits.share("fast") == nil)
    }
}

/// A control group tree made of ordinary folders and files, which is all the kernel's is to a
/// program that only reads and writes it.
struct FakeGroupTree {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("groups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try put("cpu memory pids", "cgroup.controllers")
        for name in ["cgroup.procs", "cgroup.subtree_control"] { try put("", name) }
    }

    func put(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    func read(_ path: String) -> String {
        ((try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The files a kernel puts in every group, so a write to one has something to open.
    func makeGroup(_ path: String, procs: String = "") throws {
        for name in [
            "cgroup.subtree_control", "cpu.weight", "cpu.idle", "memory.high", "memory.max",
            "memory.swap.max", "memory.oom.group", "cgroup.kill", "memory.pressure",
        ] { try put("", "\(path)/\(name)") }
        try put(procs, "\(path)/cgroup.procs")
        try put("anon 0\nfile 0\nshmem 0\n", "\(path)/memory.stat")
        try put("0", "\(path)/memory.swap.current")
    }

    func groups(_ limits: WorkLimits = WorkLimits()) throws -> WorkGroups {
        for path in ["server", "work", "work/strays"] { try makeGroup(path) }
        return WorkGroups(root: root.path, limits: limits, totalMemory: 64 << 30)
    }
}

@Suite("The server apart from its work")
struct WorkGroupsTests {
    @Test("Dividing moves the server, hands the controllers down and puts each limit in its place")
    func divides() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups(
            WorkLimits(memoryHigh: 10 << 30, memoryMax: 24 << 30, swapMax: 4 << 30, share: .idle))
        #expect(groups.divide(pid: 4242))
        #expect(tree.read("server/cgroup.procs") == "4242")
        #expect(tree.read("cgroup.subtree_control") == "+cpu +memory +pids")
        #expect(tree.read("work/cgroup.subtree_control") == "+cpu +memory +pids")
        #expect(tree.read("server/cpu.weight") == "10000")
        #expect(tree.read("server/memory.swap.max") == "0")
        #expect(tree.read("work/cpu.idle") == "1")
        #expect(tree.read("work/memory.high") == "\(UInt64(10) << 30)")
        #expect(tree.read("work/memory.max") == "\(UInt64(24) << 30)")
        #expect(tree.read("work/memory.swap.max") == "\(UInt64(4) << 30)")
    }

    @Test("No limit is written as max and a weight as itself")
    func writesNoLimit() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups(WorkLimits(share: .weight(40)))
        #expect(groups.divide(pid: 1))
        #expect(tree.read("work/memory.high") == "max")
        #expect(tree.read("work/memory.swap.max") == "max")
        #expect(tree.read("work/cpu.weight") == "40")
    }

    @Test("A group that cannot be entered leaves everything as it was")
    func refusesWithoutAGroup() throws {
        let tree = try FakeGroupTree()
        let groups = WorkGroups(root: tree.root.path + "/missing", limits: WorkLimits(), totalMemory: 1)
        #expect(!groups.divide(pid: 1))
    }

    @Test("A command is wrapped to step into its chat's group, and a program that cannot run is not")
    func wrapsCommands() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.makeGroup("work/CHAT-1")
        let entered = groups.entering("CHAT-1", executable: "/bin/sh", arguments: ["-c", "true"])
        #expect(entered.executable == WorkEntry.program)
        #expect(entered.arguments == [
            WorkEntry.command, "\(tree.root.path)/work/CHAT-1/cgroup.procs", "/bin/sh", "-c", "true",
        ])
        #expect(tree.read("work/CHAT-1/memory.oom.group") == "1")
        let missing = groups.entering("CHAT-1", executable: "/no/such/program", arguments: ["x"])
        #expect(missing.executable == "/no/such/program")
        #expect(missing.arguments == ["x"])
    }

    @Test("A label becomes a name a group may carry")
    func namesLeaves() {
        #expect(WorkGroups.leafName("0C9A-11") == "0C9A-11")
        #expect(WorkGroups.leafName("../../etc") == "______etc")
        #expect(WorkGroups.leafName("") == WorkGroups.strays)
        #expect(WorkGroups.leafName(String(repeating: "a", count: 300)).count == 96)
    }

    @Test("What a chat holds is its own memory, what it shares and what was written out")
    func reads() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.makeGroup("work/CHAT-1", procs: "10\n11\n12\n")
        try tree.put("anon 3000\nfile 999999\nshmem 500\n", "work/CHAT-1/memory.stat")
        try tree.put("1500\n", "work/CHAT-1/memory.swap.current")
        try tree.makeGroup("work/CHAT-2")
        _ = groups.admit("CHAT-1")
        let readings = groups.readings()
        #expect(readings.count == 1)
        #expect(readings.first?.label == "CHAT-1")
        #expect(readings.first?.resident == 3500)
        #expect(readings.first?.swapped == 1500)
        #expect(readings.first?.footprint == 5000)
        #expect(readings.first?.processes == 3)
        #expect(readings.first?.abandonedFor == nil)
    }

    @Test("A chat whose started processes are all over is abandoned from that moment")
    func tellsAbandonment() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.makeGroup("work/CHAT-1", procs: "77\n")
        _ = groups.admit("CHAT-1")
        _ = groups.admit("CHAT-1")
        let moment = Date()
        groups.closed("CHAT-1", at: moment)
        #expect(groups.readings(now: moment.addingTimeInterval(50)).first?.abandonedFor == nil)
        groups.closed("CHAT-1", at: moment)
        #expect(groups.readings(now: moment.addingTimeInterval(700)).first?.abandonedFor == 700)
        _ = groups.admit("CHAT-1")
        #expect(groups.readings(now: moment.addingTimeInterval(900)).first?.abandonedFor == nil)
    }

    @Test("The strays are never called abandoned: nothing the server counts ever started there")
    func straysAreNotAbandoned() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.put("5\n", "work/strays/cgroup.procs")
        #expect(groups.readings().first?.abandonedFor == nil)
    }

    @Test("A process is moved out of the server's group only once it has stayed there")
    func sweepsStraysOnTheSecondPass() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.put("1\n900001\n", "server/cgroup.procs")
        groups.sweep(own: 1)
        #expect(tree.read("work/strays/cgroup.procs") == "")
        groups.sweep(own: 1)
        #expect(tree.read("work/strays/cgroup.procs") == "900001")
    }

    @Test("Ending a chat's work is one write, and ending all of it another")
    func ends() throws {
        let tree = try FakeGroupTree()
        let groups = try tree.groups()
        try tree.makeGroup("work/CHAT-1")
        #expect(groups.end("CHAT-1"))
        #expect(tree.read("work/CHAT-1/cgroup.kill") == "1")
        #expect(!groups.end("CHAT-9"))
        #expect(groups.endAll())
        #expect(tree.read("work/cgroup.kill") == "1")
    }

    @Test("The kernel's pressure line is read for the part of ten seconds nothing ran")
    func readsPressure() {
        let text = """
            some avg10=67.49 avg60=26.80 avg300=11.00 total=10028069672
            full avg10=61.50 avg60=24.22 avg300=9.10 total=9041904874
            """
        #expect(Pressure.full10(text) == 61.5)
        #expect(Pressure.full10("") == 0)
        #expect(Pressure.full10("some avg10=5.00 avg60=1.00 avg300=0.10 total=5") == 0)
    }

    @Test("Stepping into a group is asked for by its own command and nothing shorter")
    func recognisesEntry() {
        #expect(WorkEntry.isRequest(["server", "enter-work", "/g/cgroup.procs", "/bin/true"]))
        #expect(!WorkEntry.isRequest(["server", "enter-work", "/g/cgroup.procs"]))
        #expect(!WorkEntry.isRequest(["server", "--version"]))
        #expect(!WorkEntry.isRequest(["server"]))
    }
}

@Suite("When a stalling machine is the server's to mend")
struct ReliefJudgeTests {
    static let total: UInt64 = 64 << 30

    static func group(_ label: String, gigabytes: Double, abandonedFor: TimeInterval? = nil) -> WorkGroupReading {
        WorkGroupReading(
            label: label, resident: UInt64(gigabytes * Double(1 << 30)), swapped: 0, processes: 3,
            abandonedFor: abandonedFor)
    }

    static func reading(machine: Double = 0, work: Double = 0, _ groups: [WorkGroupReading]) -> ReliefReading {
        ReliefReading(machineStall: machine, workStall: work, groups: groups, totalMemory: total)
    }

    @Test("A machine that is not stalling is left alone however much the work holds")
    func leavesACalmMachine() {
        var judge = ReliefJudge()
        let reading = Self.reading(machine: 10, work: 20, [Self.group("a", gigabytes: 40)])
        for second in stride(from: 0.0, through: 300, by: 3) {
            #expect(judge.judge(reading, at: second) == .nothing)
        }
    }

    @Test("A stall has to hold before anything is ended, and a pause in it starts the count again")
    func waitsForTheStallToHold() {
        var judge = ReliefJudge()
        let stalled = Self.reading(machine: 60, [Self.group("a", gigabytes: 12)])
        #expect(judge.judge(stalled, at: 0) == .nothing)
        #expect(judge.judge(stalled, at: 27) == .nothing)
        #expect(judge.judge(Self.reading(machine: 5, [Self.group("a", gigabytes: 12)]), at: 28) == .nothing)
        #expect(judge.judge(stalled, at: 30) == .nothing)
        #expect(judge.judge(stalled, at: 59) == .nothing)
        #expect(judge.judge(stalled, at: 60) == .end(Self.group("a", gigabytes: 12)))
    }

    @Test("The chat holding the most is the one ended, and one at a time with a rest between")
    func endsTheHeaviestThenRests() {
        var judge = ReliefJudge()
        let groups = [Self.group("small", gigabytes: 2), Self.group("big", gigabytes: 14), Self.group("mid", gigabytes: 6)]
        let stalled = Self.reading(machine: 61, groups)
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .end(Self.group("big", gigabytes: 14)))
        let after = Self.reading(machine: 61, [groups[0], groups[2]])
        #expect(judge.judge(after, at: 33) == .nothing)
        #expect(judge.judge(after, at: 74) == .nothing)
        #expect(judge.judge(after, at: 75) == .end(Self.group("mid", gigabytes: 6)))
    }

    @Test("What chats left behind long ago goes first, all of it, before any living chat")
    func endsAbandonedFirst() {
        var judge = ReliefJudge()
        let left = Self.group("left", gigabytes: 0.2, abandonedFor: 4000)
        let recent = Self.group("recent", gigabytes: 9, abandonedFor: 30)
        let live = Self.group("live", gigabytes: 20)
        let stalled = Self.reading(machine: 50, [left, recent, live])
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .endAbandoned([left]))
        #expect(judge.judge(Self.reading(machine: 50, [recent, live]), at: 75) == .end(live))
    }

    @Test("A stall the work is too small to have caused is said once and nothing is ended")
    func leavesAStallThatIsNotOurs() {
        var judge = ReliefJudge()
        let stalled = Self.reading(machine: 70, [Self.group("a", gigabytes: 1), Self.group("b", gigabytes: 2)])
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .notOurs)
        #expect(judge.judge(stalled, at: 33) == .nothing)
        #expect(judge.judge(stalled, at: 600) == .nothing)
        _ = judge.judge(Self.reading(machine: 0, []), at: 603)
        _ = judge.judge(stalled, at: 606)
        #expect(judge.judge(stalled, at: 636) == .notOurs)
    }

    @Test("Many chats that together hold the machine count together, though none does alone")
    func countsTheWorkTogether() {
        var judge = ReliefJudge()
        let groups = (1...5).map { Self.group("c\($0)", gigabytes: Double($0)) }
        let stalled = Self.reading(machine: 61, groups)
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .end(Self.group("c5", gigabytes: 5)))
    }

    @Test("Work stalling against its own limit is ended whatever its size")
    func endsWorkStalledOnItsOwnLimit() {
        var judge = ReliefJudge()
        let stalled = Self.reading(machine: 3, work: 81, [Self.group("a", gigabytes: 0.25)])
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .end(Self.group("a", gigabytes: 0.25)))
    }

    @Test("With nothing running there is nothing to end")
    func hasNothingToEnd() {
        var judge = ReliefJudge()
        let stalled = Self.reading(machine: 90, work: 90, [])
        _ = judge.judge(stalled, at: 0)
        #expect(judge.judge(stalled, at: 30) == .notOurs)
    }

    @Test("What was ended is told in words that carry the numbers")
    func words() {
        let event = ReliefEvent(
            at: Date(), kind: "ended", label: "CHAT", bytes: UInt64(14.2 * Double(1 << 30)), processes: 37,
            machineStall: 61.4, workStall: 12)
        for outlook in [Warden.Outlook.picksUp, .waits, .nothingLost] {
            #expect(Warden.notice(event, outlook).contains("61% of the time"))
            #expect(Warden.notice(event, outlook).contains("37 processes held 14.2 GB"))
        }
        #expect(Warden.notice(event, .picksUp).contains("goes on by itself"))
        #expect(Warden.notice(event, .waits).contains("pinned until you unpin it"))
        #expect(!Warden.notice(event, .nothingLost).contains("Send a message"))
        #expect(Warden.brief(event).contains("14.2 GB"))
        #expect(Warden.size(640 << 20) == "640 MB")
    }
}

@Suite("Whether the server has stopped answering")
struct WatchdogJudgeTests {
    @Test("A server that answers and whose actors run is well")
    func well() {
        var judge = WatchdogJudge(limit: 90, startedAt: 0)
        #expect(judge.judge(answers: true, actorsSilentFor: 2, at: 5) == .well)
        #expect(judge.judge(answers: true, actorsSilentFor: 19, at: 500) == .well)
    }

    @Test("A start is given a quarter of an hour, then it has failed")
    func startup() {
        var judge = WatchdogJudge(limit: 90, startedAt: 0)
        #expect(judge.judge(answers: false, actorsSilentFor: nil, at: 600) == .ailing("it is still starting", seconds: 600))
        #expect(judge.judge(answers: true, actorsSilentFor: nil, at: 899) == .ailing("it is still starting", seconds: 899))
        #expect(judge.judge(answers: false, actorsSilentFor: nil, at: 900) == .failed("it never finished starting", seconds: 900))
    }

    @Test("A listener that stops answering has failed once the limit has passed")
    func listener() {
        var judge = WatchdogJudge(limit: 90, startedAt: 0)
        _ = judge.judge(answers: true, actorsSilentFor: 1, at: 10)
        #expect(judge.judge(answers: false, actorsSilentFor: 1, at: 60) == .ailing("its listener does not answer", seconds: 50))
        #expect(judge.judge(answers: false, actorsSilentFor: 1, at: 99) == .ailing("its listener does not answer", seconds: 89))
        #expect(judge.judge(answers: false, actorsSilentFor: 1, at: 100) == .failed("its listener does not answer", seconds: 90))
    }

    @Test("Actors that stop running are given twice as long as the listener")
    func actors() {
        var judge = WatchdogJudge(limit: 90, startedAt: 0)
        _ = judge.judge(answers: true, actorsSilentFor: 1, at: 10)
        let what = "its listener answers but its actors do not run"
        #expect(judge.judge(answers: true, actorsSilentFor: 95, at: 105) == .ailing(what, seconds: 95))
        #expect(judge.judge(answers: true, actorsSilentFor: 179, at: 189) == .ailing(what, seconds: 179))
        #expect(judge.judge(answers: true, actorsSilentFor: 180, at: 190) == .failed(what, seconds: 180))
    }

    @Test("One good moment starts both counts again")
    func recovers() {
        var judge = WatchdogJudge(limit: 90, startedAt: 0)
        _ = judge.judge(answers: true, actorsSilentFor: 1, at: 10)
        _ = judge.judge(answers: false, actorsSilentFor: 60, at: 80)
        #expect(judge.judge(answers: true, actorsSilentFor: 0, at: 85) == .well)
        #expect(judge.judge(answers: false, actorsSilentFor: 0, at: 170) == .ailing("its listener does not answer", seconds: 85))
    }

    @Test("The limit is the machine's to set, never below fifteen seconds, and zero turns it off")
    func limit() {
        #expect(Watchdog.Settings.limit(environment: [:]) == 90)
        #expect(Watchdog.Settings.limit(environment: ["BRIDGE_WATCHDOG": "300"]) == 300)
        #expect(Watchdog.Settings.limit(environment: ["BRIDGE_WATCHDOG": "3"]) == 15)
        #expect(Watchdog.Settings.limit(environment: ["BRIDGE_WATCHDOG": "0"]) == 0)
        #expect(Watchdog.Settings.limit(environment: ["BRIDGE_WATCHDOG": "soon"]) == 90)
    }

    @Test("A listener that is there answers, and a port nothing listens on does not")
    func probes() throws {
        #if os(Linux)
            let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var isListening = true
        defer { if isListening { close(listener) } }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target -> Bool in
                bind(listener, target, length) == 0 && getsockname(listener, target, &length) == 0
            }
        }
        try #require(bound && listen(listener, 4) == 0)
        let port = Int(UInt16(bigEndian: address.sin_port))
        let server = Thread {
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return }
            var request = [UInt8](repeating: 0, count: 512)
            _ = recv(peer, &request, request.count, 0)
            let answer = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"
            _ = answer.withCString { send(peer, $0, strlen($0), 0) }
            close(peer)
        }
        server.start()
        #expect(HealthProbe.answers(address: "0.0.0.0", port: port, password: "secret"))
        close(listener)
        isListening = false
        #expect(!HealthProbe.answers(address: "127.0.0.1", port: port, password: ""))
    }
}

@Suite("Turns picked back up after the server ended itself")
struct OwnEndingsTests {
    @Test("The start after the server ended itself owes its turns a resume")
    func owes() {
        let now = Date(timeIntervalSince1970: 100_000)
        #expect(OwnEndings.owesResume([99_990], now: now))
        #expect(OwnEndings.owesResume([10_000, 99_990], now: now))
    }

    @Test("A start long after, or with no ending at all, owes nothing")
    func owesNothing() {
        let now = Date(timeIntervalSince1970: 100_000)
        #expect(!OwnEndings.owesResume([], now: now))
        #expect(!OwnEndings.owesResume([99_000], now: now))
        #expect(!OwnEndings.owesResume([100_500], now: now))
    }

    @Test("A second ending inside half an hour is a wedge a turn makes, and nothing is picked up")
    func stopsAtTheSecond() {
        let now = Date(timeIntervalSince1970: 100_000)
        #expect(!OwnEndings.owesResume([99_000, 99_990], now: now))
    }

    @Test("Endings are kept, the newest eight")
    func keeps() throws {
        let directory = NSTemporaryDirectory() + "endings-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for second in 1...11 {
            OwnEndings.note(stateDirectory: directory, at: Date(timeIntervalSince1970: Double(second)))
        }
        #expect(OwnEndings.read(stateDirectory: directory) == (4...11).map(Double.init))
    }
}

@Suite("The unit brought up to date")
struct ServiceSettingsTests {
    @Test("The lines systemd is asked for are the four the server needs")
    func text() {
        for line in ["[Service]", "Delegate=yes", "NotifyAccess=main", "WatchdogSignal=SIGKILL", "OOMPolicy=continue"] {
            #expect(ServiceSettings.text.split(separator: "\n").contains(Substring(line)))
        }
    }

    @Test("A change made in the last ten minutes is not made again")
    func triesOnce() throws {
        let path = NSTemporaryDirectory() + "settings-\(UUID().uuidString).json"
        #expect(!ServiceSettings.triedLately(path))
        try "{\"at\":1000}".write(toFile: path, atomically: true, encoding: .utf8)
        #expect(ServiceSettings.triedLately(path, now: Date(timeIntervalSince1970: 1500)))
        #expect(!ServiceSettings.triedLately(path, now: Date(timeIntervalSince1970: 1700)))
    }
}
