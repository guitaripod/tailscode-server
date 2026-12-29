import Foundation

#if canImport(Glibc)
    import Glibc
#endif

/// The machine's processors as the person's apps see them: which are fast and which are
/// efficient, which ones agents may run on, and how fast each one measured.
///
/// A hybrid processor (Intel's P- and E-cores, an Arm big.LITTLE part) is shared between the
/// person sitting at the machine and the agents this server runs. Agents rarely need an answer in
/// the next second; a game or an editor does. With `yielding` on, everything this server starts
/// runs on the efficient cores only and the fast ones are left to the person.
struct MachineCores: Codable, Sendable, Equatable {
    struct CPU: Codable, Sendable, Equatable {
        var id: Int
        var kind: String
        /// The lowest-numbered sibling sharing its physical core, so threads of one core sit together.
        var core: Int
    }

    struct Score: Codable, Sendable, Equatable {
        var id: Int
        /// Speed alone on its core, relative to the fastest one measured (1).
        var score: Double
    }

    struct Probe: Codable, Sendable, Equatable {
        var at: Date
        var scores: [Score]
    }

    var platform: String
    var cpus: [CPU]
    var canYield: Bool
    var yielding: Bool
    /// The processors this server's work may run on right now, whoever set that.
    var agents: [Int]
    var probe: Probe?
    /// The second switch: while the person is away, agents get every core. Absent where the
    /// machine has nothing to yield.
    var away: Away?
    /// Fast physical cores agents may also use while the person is here, counted from the last
    /// one, so the first fast cores always stay theirs. 0 leaves every fast core to the person.
    var lend: Int?
    /// Fast physical cores this server could lend: the most `lend` can be.
    var fastCores: Int?
    /// Game mode: while a game Steam started runs, agents keep to the efficient cores whatever
    /// the other switches say. Absent where the machine has nothing to yield.
    var game: Game?

    struct Game: Codable, Sendable, Equatable {
        var enabled: Bool
        /// A game runs right now, so agents are on the efficient cores until it ends.
        var playing: Bool
        /// The game's name from Steam's records, or its program's; nil when neither says.
        var title: String?
        var since: Date?
    }

    /// Away is what the desktop says: nobody at the keyboard, mouse or pad for `after` seconds
    /// with nothing holding the screen awake, or a locked screen.
    struct Away: Codable, Sendable, Equatable {
        /// A desktop session that says when the person steps away is there to listen to.
        var available: Bool
        var enabled: Bool
        var after: Int
        /// Away right now, so agents run on every core.
        var isAway: Bool
        var since: Date?
        /// A locked screen counts as away at once.
        var onLock: Bool?
        /// A film or game holding the screen awake counts as the person being here.
        var holds: Bool?
        /// The desktop can tell input apart from something holding the screen awake, so `holds`
        /// can be turned off.
        var canIgnoreHolds: Bool?
    }

    static let fast = "fast"
    static let efficient = "efficient"
}

struct CoreYieldRequest: Decodable {
    let enabled: Bool?
    let lend: Int?
}

struct CoreGameRequest: Decodable {
    let enabled: Bool
}

struct CoreAwayRequest: Decodable {
    let enabled: Bool?
    let after: Int?
    let onLock: Bool?
    let holds: Bool?
}

/// Reads which logical processors are fast and which efficient from sysfs: Intel hybrid parts
/// list them under `cpu_core` and `cpu_atom`, Arm parts give each a `cpu_capacity`. A processor
/// with one kind of core has nothing to yield.
enum CoreTopology {
    static func read(sysfs: String = "/sys") -> [MachineCores.CPU] {
        let online = cpuList(at: "\(sysfs)/devices/system/cpu/online")
        guard !online.isEmpty else { return [] }
        let efficient = efficientSet(sysfs: sysfs, online: online)
        return online.sorted().map { id in
            MachineCores.CPU(
                id: id, kind: efficient.contains(id) ? MachineCores.efficient : MachineCores.fast,
                core: cpuList(at: "\(sysfs)/devices/system/cpu/cpu\(id)/topology/thread_siblings_list").min() ?? id)
        }
    }

    private static func efficientSet(sysfs: String, online: Set<Int>) -> Set<Int> {
        let atom = cpuList(at: "\(sysfs)/devices/cpu_atom/cpus").intersection(online)
        if !atom.isEmpty, !cpuList(at: "\(sysfs)/devices/cpu_core/cpus").intersection(online).isEmpty {
            return atom
        }
        var capacities: [Int: Int] = [:]
        for id in online {
            let text = (try? String(contentsOfFile: "\(sysfs)/devices/system/cpu/cpu\(id)/cpu_capacity", encoding: .utf8)) ?? ""
            if let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) { capacities[id] = value }
        }
        guard capacities.count == online.count, let top = capacities.values.max(),
            Set(capacities.values).count > 1
        else { return [] }
        return Set(capacities.filter { $0.value < top }.keys)
    }

    /// Parses a kernel CPU list such as `0-7,16-27`; empty when the file is missing.
    static func cpuList(at path: String) -> Set<Int> {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return cpuList(text)
    }

    static func cpuList(_ text: String) -> Set<Int> {
        var cpus = Set<Int>()
        for part in text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",") {
            let bounds = part.split(separator: "-").compactMap { Int($0) }
            guard let first = bounds.first else { continue }
            let last = bounds.count > 1 ? bounds[1] : first
            guard last >= first else { continue }
            cpus.formUnion(first...last)
        }
        return cpus
    }
}

/// Thread affinity and priority, which Linux keeps per thread. glibc's calls for them are behind
/// `_GNU_SOURCE`, which Swift's Glibc module does not import, so they are looked up by name.
enum Affinity {
    #if os(Linux)
        private typealias Call = @convention(c) (pid_t, Int, UnsafeMutableRawPointer) -> Int32
        private static let words = 16
        private static let setCall: Call? = lookup("sched_setaffinity")
        private static let getCall: Call? = lookup("sched_getaffinity")

        private static func lookup(_ name: String) -> Call? {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: 0), name) else { return nil }
            return unsafeBitCast(symbol, to: Call.self)
        }

        /// The processors a thread may run on; 0 is the calling thread.
        static func get(_ tid: Int32 = 0) -> Set<Int>? {
            guard let getCall else { return nil }
            var mask = [UInt64](repeating: 0, count: words)
            let result = mask.withUnsafeMutableBytes { getCall(tid, $0.count, $0.baseAddress!) }
            guard result == 0 else { return nil }
            var cpus = Set<Int>()
            for (index, word) in mask.enumerated() where word != 0 {
                for bit in 0..<64 where word & (1 << UInt64(bit)) != 0 { cpus.insert(index * 64 + bit) }
            }
            return cpus
        }

        @discardableResult
        static func set(_ tid: Int32, _ cpus: Set<Int>) -> Bool {
            guard let setCall, !cpus.isEmpty else { return false }
            var mask = [UInt64](repeating: 0, count: words)
            for cpu in cpus where cpu >= 0 && cpu < words * 64 { mask[cpu / 64] |= 1 << UInt64(cpu % 64) }
            return mask.withUnsafeMutableBytes { setCall(tid, $0.count, $0.baseAddress!) } == 0
        }

        static func threads(of pid: Int32) -> [Int32] {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task")) ?? []
            return entries.compactMap { Int32($0) }
        }
    #else
        static func get(_ tid: Int32 = 0) -> Set<Int>? { nil }
        @discardableResult static func set(_ tid: Int32, _ cpus: Set<Int>) -> Bool { false }
        static func threads(of pid: Int32) -> [Int32] { [] }
    #endif

    /// How nice agents run: low enough that anything the person starts wins a contended core,
    /// high enough that an agent on an idle machine runs at full speed, since niceness only
    /// matters when something else wants the same core. On a Mac that holds only under a launch
    /// agent with a `ProcessType`: without one launchd keeps every agent to a few of the cores,
    /// however nice it is (``LaunchAgentSettings``).
    static let agentNiceness: Int32 = 10

    /// Lowers this server, and so everything it will start, to `agentNiceness`. Never raises
    /// anything already lower: only root may, and a person who set it lower meant it.
    static func lowerPriority() {
        #if os(Linux)
            for tid in threads(of: getpid()) { renice(tid) }
        #else
            renice(0)
        #endif
    }

    private static func renice(_ id: Int32) {
        #if os(Linux)
            let which = __priority_which_t(PRIO_PROCESS.rawValue)
        #else
            let which = PRIO_PROCESS
        #endif
        errno = 0
        let current = getpriority(which, id_t(id))
        guard errno == 0, current < agentNiceness else { return }
        _ = setpriority(which, id_t(id), agentNiceness)
    }
}

/// Times one processor at a time doing the same integer work, alone, so the person sees what a
/// fast core is worth against an efficient one on their own machine rather than a spec sheet's
/// figure. Each processor gets a few short slices and keeps its best, which reads past a moment
/// where something else held the core.
enum CoreProbe {
    static let slice: TimeInterval = 0.025
    static let rounds = 3

    static func run(_ cpus: [Int]) async -> [MachineCores.Score] {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                let original = Affinity.get()
                var rates: [(Int, Double)] = []
                for cpu in cpus {
                    guard Affinity.set(0, [cpu]) else { continue }
                    rates.append((cpu, (0..<rounds).map { _ in rate() }.max() ?? 0))
                }
                if let original { Affinity.set(0, original) }
                let best = rates.map(\.1).max() ?? 0
                continuation.resume(
                    returning: best > 0
                        ? rates.map { .init(id: $0.0, score: (($0.1 / best) * 1000).rounded() / 1000) } : [])
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    /// Steps of a xorshift-multiply chain per second the thread actually ran. Every step waits on
    /// the one before, so it measures the core's clock and how much it does per tick rather than
    /// memory, and counting the thread's own time rather than the wall's means a moment another
    /// process held the core is not charged to the core. A core so busy the thread barely runs
    /// gives up after a few slices of wall time and is judged on what it did get.
    private static func rate() -> Double {
        let budget = UInt64(slice * 1_000_000_000)
        let started = threadTime()
        let wallStarted = DispatchTime.now().uptimeNanoseconds
        var steps = 0
        var value: UInt64 = 0x9E37_79B9_7F4A_7C15
        var ran: UInt64 = 0
        repeat {
            value = chain(value, 20_000)
            steps += 20_000
            ran = threadTime() - started
        } while ran < budget && DispatchTime.now().uptimeNanoseconds - wallStarted < budget * 8
        sink = value
        return ran > 0 ? Double(steps) / (Double(ran) / 1_000_000_000) : 0
    }

    private static func threadTime() -> UInt64 {
        var now = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now)
        return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
    }

    nonisolated(unsafe) private static var sink: UInt64 = 0

    @inline(never)
    private static func chain(_ seed: UInt64, _ count: Int) -> UInt64 {
        var value = seed
        for _ in 0..<count {
            value ^= value << 13
            value ^= value >> 7
            value ^= value << 17
            value = value &* 0x2545_F491_4F6C_DD1D
        }
        return value
    }
}

/// Keeps the machine's choice and puts this server's work where it says. Threads inherit their
/// creator's processors and children their parent's, so pinning every thread of this process and
/// of whatever it already started covers everything it will ever start, with nothing polling.
actor CoreService {
    private struct Saved: Codable {
        var yield: Bool
        var probe: MachineCores.Probe?
        var away: Bool?
        var awayAfter: Int?
        var lend: Int?
        var awayOnLock: Bool?
        var awayHolds: Bool?
        var game: Bool?
    }

    /// The choices for how long counts as away, shortest to longest; five minutes unless chosen.
    static let awayChoices = [60, 120, 180, 300, 600, 900, 1200, 1800, 2700, 3600, 5400, 7200]
    static let awayDefault = 300

    private let file: URL
    private let cpus: [MachineCores.CPU]
    /// What this process was allowed when it started, which turning the setting off goes back to.
    private let allowed: Set<Int>
    private var saved: Saved
    private var probing: Task<[MachineCores.Score], Never>?
    private let members: @Sendable () -> Set<Int32>
    private var watch: AwayWatch?
    private var idle = false
    private var locked = false
    private var awaySince: Date?
    private var watching: Task<Void, Never>?
    /// Where this server last put its work; every core until it moves anything.
    private var placed: Set<Int>
    private let findGame: @Sendable () -> RunningGame?
    private let gameStillRunning: @Sendable (RunningGame) -> Bool
    private var game: RunningGame?
    private var gameWatching: Task<Void, Never>?
    private let onScreen: @Sendable () -> Set<Int32>
    /// The person's own programs and what those started, as of the last look; never confined.
    private var apps: Set<Int32> = []
    /// Scopes outside the service that hold agents' work, by control group.
    private var adopted: Set<String> = []
    /// Whether this service places the server's real work, rather than a test's own child.
    private let ownsWork: Bool
    /// How many looks for a game pass between two looks for the person's apps, which cost more.
    private static let appLookEvery = 3

    /// `members` names the processes a choice moves; a test hands its own child so the switch
    /// never reaches the test runner's other work, nor the apps on the screen it runs beside.
    init(
        file: URL, sysfs: String = "/sys", members: (@Sendable () -> Set<Int32>)? = nil,
        findGame: @escaping @Sendable () -> RunningGame? = { SteamGames.running() },
        gameStillRunning: @escaping @Sendable (RunningGame) -> Bool = { SteamGames.stillRunning($0) },
        onScreen: (@Sendable () -> Set<Int32>)? = nil
    ) {
        #if os(Linux)
            let cpus = CoreTopology.read(sysfs: sysfs)
        #else
            let cpus: [MachineCores.CPU] = []
        #endif
        self.file = file
        self.cpus = cpus
        self.members = members ?? { Self.family() }
        ownsWork = members == nil
        if let onScreen {
            self.onScreen = onScreen
        } else if members == nil {
            self.onScreen = { DeskApps.onScreen() }
        } else {
            self.onScreen = { [] }
        }
        self.findGame = findGame
        self.gameStillRunning = gameStillRunning
        allowed = Affinity.get() ?? Set(cpus.map(\.id))
        placed = allowed
        saved =
            (try? Data(contentsOf: file)).flatMap { try? JSONCoding.decoder.decode(Saved.self, from: $0) }
            ?? Saved(yield: false, probe: nil)
    }

    private var efficient: Set<Int> {
        Set(cpus.filter { $0.kind == MachineCores.efficient }.map(\.id)).intersection(allowed)
    }

    private var canYield: Bool {
        !efficient.isEmpty && cpus.contains { $0.kind == MachineCores.fast && allowed.contains($0.id) }
    }

    /// Applies the saved choice, called before anything is started so nothing escapes it.
    func start() {
        Affinity.lowerPriority()
        if saved.yield, canYield { place() }
        if canYield {
            watchForAway()
            watchForGames()
        }
    }

    private var gameEnabled: Bool { saved.game ?? true }

    /// Looks for a game every few seconds while game mode is on: the whole process list until one
    /// is found, then only that game's own process until it ends.
    private func watchForGames() {
        guard gameWatching == nil else { return }
        gameWatching = Task { [weak self] in
            var looks = 0
            while !Task.isCancelled, let self {
                await self.checkGame()
                if looks % Self.appLookEvery == 0 { await self.checkApps() }
                looks += 1
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// One look at what agents started since the last: a program that has since come up on the
    /// person's screen gets every core back, and a build that stepped out into a scope of its own
    /// is followed there. Nothing is read while no switch holds the agents to some of the cores.
    func checkApps() async {
        guard canYield, saved.yield || playing else { return }
        let look = onScreen
        let found = await Task.detached(priority: .utility) { look() }.value
        let tree = await Task.detached(priority: .utility) { Lineage.read() }.value
        noteApps(found, tree)
        if ownsWork { await adoptScopes(tree) }
    }

    /// Remembers the person's programs and gives every core back to those that stand where this
    /// server puts agents, with what they started. One in the server's own work may also have
    /// narrowed itself further, as Steam does to the fast cores it was given, and is freed whole.
    /// A program that stands elsewhere is left alone and so is everything it started: a build the
    /// person confined in their own terminal is their choice.
    ///
    /// The server listens to the display itself, for whether the person is away, so it and what
    /// only it started are never taken for one of their programs.
    private func noteApps(_ found: Set<Int32>, _ tree: Lineage) {
        let server: Set<Int32> = [getpid()]
        apps = tree.family(of: found, excluding: server)
        let confined: Set<Set<Int>> = Set([placed, shared, efficient]).subtracting([allowed])
        guard !confined.isEmpty, !apps.isEmpty else { return }
        let reach = confined.reduce(into: Set<Int>()) { $0.formUnion($1) }
        let started = members()
        let held = found.filter { pid in
            started.contains(pid) || Affinity.get(pid).map(confined.contains) == true
        }
        for pid in tree.family(of: held, excluding: server) {
            for tid in Affinity.threads(of: pid) {
                guard let current = Affinity.get(tid), current != allowed else { continue }
                if confined.contains(current) || (started.contains(pid) && current.isSubset(of: reach)) {
                    Affinity.set(tid, allowed)
                }
            }
        }
    }

    private func adoptScopes(_ tree: Lineage) async {
        let known = self.adopted
        let apps = self.apps
        adopted = await Task.detached(priority: .utility) {
            StrayScopes.follow(known: known, apps: apps, tree: tree)
        }.value
    }

    /// One look: notes a game that started or ended and moves the work if that changed where it
    /// belongs.
    func checkGame() async {
        guard gameEnabled, canYield else {
            if game != nil {
                game = nil
                place()
            }
            return
        }
        let known = game
        let found: RunningGame?
        if let known {
            let alive = await Task.detached(priority: .utility) { [gameStillRunning] in gameStillRunning(known) }.value
            found = alive ? known : nil
        } else {
            found = await Task.detached(priority: .utility) { [findGame] in findGame() }.value
        }
        guard found != game, gameEnabled else { return }
        game = found
        place()
        if found == nil, known != nil { await checkGame() }
    }

    /// Game mode is on and a game runs, so agents keep to the efficient cores.
    private var playing: Bool { gameEnabled && canYield && game != nil }

    func setGame(_ enabled: Bool) async -> MachineCores {
        guard canYield else { return status() }
        saved.game = enabled
        write()
        if enabled {
            await checkGame()
        } else if game != nil {
            game = nil
            place()
        }
        return status()
    }

    private var awayEnabled: Bool { saved.away ?? false }
    private var awayAfter: Int { saved.awayAfter ?? Self.awayDefault }
    private var awayOnLock: Bool { saved.awayOnLock ?? true }
    private var awayHolds: Bool { saved.awayHolds ?? true }

    /// Away counts only while both switches are on.
    private var isAway: Bool {
        saved.yield && canYield && awayEnabled && watch != nil && (idle || (awayOnLock && locked))
    }

    /// Fast cores by physical core, last first: the ones lent go from the end, so the person
    /// keeps the first ones whatever they lend.
    private var fastPhysical: [[Int]] {
        let fast = cpus.filter { $0.kind == MachineCores.fast && allowed.contains($0.id) }
        return Dictionary(grouping: fast, by: \.core).sorted { $0.key > $1.key }.map { $0.value.map(\.id) }
    }

    private var lend: Int { min(max(saved.lend ?? 0, 0), max(fastPhysical.count - 1, 0)) }

    /// Where agents run while the person is here: the efficient cores and whatever fast cores
    /// they chose to lend.
    private var shared: Set<Int> {
        efficient.union(fastPhysical.prefix(lend).flatMap { $0 })
    }

    /// Where this server's work belongs right now.
    private var target: Set<Int> {
        if playing { return efficient }
        return saved.yield && canYield && !isAway ? shared : allowed
    }

    /// Keeps a line open to the desktop for as long as the server runs: tries a session every half
    /// minute until one answers (a server started before anybody logged in), asks the lock every
    /// few seconds while the switch is on, and starts over when the session ends.
    private func watchForAway() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            var tries = 0
            while !Task.isCancelled, let self {
                if await self.connectIfNeeded() {
                    tries = 0
                    await self.checkLock()
                    try? await Task.sleep(for: .seconds(3))
                } else {
                    tries += 1
                    try? await Task.sleep(for: .seconds(tries < 4 ? 5 : 30))
                }
            }
        }
    }

    private func connectIfNeeded() -> Bool {
        if watch != nil { return true }
        let watch = AwayWatch { [weak self] idle in
            Task { await self?.idleChanged(idle) }
        }
        guard watch.start(after: awayAfter, inputOnly: !awayHolds) else { return false }
        self.watch = watch
        return true
    }

    private func idleChanged(_ idle: Bool?) {
        let was = isAway
        if let idle {
            self.idle = idle
        } else {
            watch = nil
            self.idle = false
        }
        settle(was: was)
    }

    private func checkLock() async {
        guard awayEnabled, saved.yield else {
            locked = false
            return
        }
        let locked = await Task.detached(priority: .utility) { AwayWatch.screenLocked() ?? false }.value
        guard locked != self.locked else { return }
        let was = isAway
        self.locked = locked
        settle(was: was)
    }

    /// Moves the work when away flipped: onto every core when the person left, back onto the
    /// shared ones when they came back.
    private func settle(was: Bool) {
        let now = isAway
        guard now != was else { return }
        awaySince = now ? Date() : nil
        place()
    }

    func setAway(enabled: Bool?, after: Int?, onLock: Bool? = nil, holds: Bool? = nil) -> MachineCores {
        guard canYield else { return status() }
        let was = isAway
        if let enabled { saved.away = enabled }
        if let after {
            let chosen = Self.awayChoices.min { abs($0 - after) < abs($1 - after) } ?? Self.awayDefault
            saved.awayAfter = chosen
            idle = false
            watch?.setAfter(chosen)
        }
        if let onLock { saved.awayOnLock = onLock }
        if let holds, holds != awayHolds {
            saved.awayHolds = holds
            idle = false
            watch?.setInputOnly(!holds)
        }
        if !awayEnabled { locked = false }
        write()
        settle(was: was)
        return status()
    }

    func status() -> MachineCores {
        #if os(Linux)
            let platform = "linux"
        #else
            let platform = "macos"
        #endif
        let yielding = saved.yield && canYield
        let away = isAway
        return MachineCores(
            platform: platform, cpus: cpus, canYield: canYield, yielding: yielding,
            agents: target.sorted(), probe: saved.probe,
            away: canYield
                ? MachineCores.Away(
                    available: watch != nil, enabled: awayEnabled, after: awayAfter, isAway: away,
                    since: away ? awaySince : nil, onLock: awayOnLock, holds: awayHolds,
                    canIgnoreHolds: watch?.hearsInputOnly ?? false)
                : nil,
            lend: canYield ? lend : nil, fastCores: canYield ? fastPhysical.count : nil,
            game: canYield
                ? MachineCores.Game(
                    enabled: gameEnabled, playing: playing, title: playing ? game?.title : nil,
                    since: playing ? game?.since : nil)
                : nil)
    }

    func setYield(_ enabled: Bool?, lend: Int? = nil) -> MachineCores {
        guard canYield else { return status() }
        if let enabled { saved.yield = enabled }
        if let lend { saved.lend = min(max(lend, 0), max(fastPhysical.count - 1, 0)) }
        write()
        if isAway {
            if awaySince == nil { awaySince = Date() }
        } else {
            awaySince = nil
        }
        place()
        return status()
    }

    /// One measurement at a time: a second asker waits for the one already running, since two
    /// at once would each time the other.
    func probe() async -> MachineCores {
        let task =
            probing
            ?? Task.detached(priority: .utility) { [cpus] in await CoreProbe.run(cpus.map(\.id)) }
        probing = task
        let scores = await task.value
        probing = nil
        if !scores.isEmpty {
            saved.probe = MachineCores.Probe(at: Date(), scores: scores)
            write()
        }
        return status()
    }

    /// Every thread of this server and of the processes it started moves to where its work
    /// belongs now. A thread only moves from where this server last put things, from every core,
    /// or from the efficient cores alone, so a choice somebody else made for one is kept, and one
    /// of the person's programs never moves with the work.
    private func place() {
        let target = self.target
        guard target != placed else { return }
        let movable: Set<Set<Int>> = [placed, allowed, efficient]
        noteApps(onScreen(), .read())
        for pid in members().union(adopted.flatMap(WorkGroups.pids(in:))).subtracting(apps) {
            for tid in Affinity.threads(of: pid) {
                guard let current = Affinity.get(tid), movable.contains(current) else { continue }
                Affinity.set(tid, target)
            }
        }
        placed = target
    }

    /// This process, every descendant, and every process in its own service's control group,
    /// which also holds work that was handed to init when its parent went.
    private static func family() -> Set<Int32> {
        #if os(Linux)
            return Lineage.read().family(of: [getpid()]).union(Self.serviceGroup())
        #else
            return []
        #endif
    }

    /// The processes in this server's own control group subtree: the service's groups the server
    /// divided for its chats when it has them, else its own group only when that is its service's,
    /// never a terminal's scope that also holds the person's shell.
    private static func serviceGroup() -> Set<Int32> {
        #if os(Linux)
            guard let root = WorkGroups.current?.root ?? WorkGroups.ownGroup().flatMap({ $0.hasSuffix(".service") ? $0 : nil })
            else { return [] }
            var groups = [root]
            let enumerator = FileManager.default.enumerator(atPath: root)
            while let entry = enumerator?.nextObject() as? String {
                if entry.hasSuffix("cgroup.procs") { groups.append("\(root)/\(entry.dropLast("/cgroup.procs".count))") }
            }
            return Set(groups.flatMap(WorkGroups.pids(in:)))
        #else
            return []
        #endif
    }

    private func write() {
        guard let data = try? JSONCoding.encoder.encode(saved) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
