import Foundation

/// Whether the server has stopped answering, decided from what it was last seen doing.
///
/// A process that is running is not a process that answers: a listener can accept nothing, and
/// every thread the actors run on can be held by one call that never returns, while the service
/// manager sees a live process and leaves it alone. Two things are asked every few seconds, on a
/// thread that takes part in neither: does the listener answer a request, and have the actors
/// run lately. A server that fails either for longer than `limit` is beyond what waiting mends.
struct WatchdogJudge: Sendable, Equatable {
    enum Verdict: Sendable, Equatable {
        case well
        case ailing(String, seconds: Double)
        case failed(String, seconds: Double)
    }

    /// How long the listener of a server that has been well may go without answering.
    var limit: Double
    /// How long a server may take to be well for the first time: a start reads every conversation
    /// back and decides what became of every turn, on a machine that may be busy.
    var startupLimit: Double
    /// How long ago the actors may last have run and still count as running.
    var actorsWithin: Double = 20
    var startedAt: Double
    private(set) var everWell = false
    private var lastAnswer: Double
    private var lastActors: Double

    init(limit: Double, startupLimit: Double = 900, startedAt: Double) {
        self.limit = limit
        self.startupLimit = max(startupLimit, limit)
        self.startedAt = startedAt
        lastAnswer = startedAt
        lastActors = startedAt
    }

    /// How long the actors may go without running. Twice the listener's: one of them writing
    /// every conversation to a disk that is itself stalled is slow, not stuck, and ending the
    /// server over it would cost every turn for nothing.
    var actorsLimit: Double { limit * 2 }

    mutating func judge(answers: Bool, actorsSilentFor: Double?, at now: Double) -> Verdict {
        let actors = actorsSilentFor.map { $0 <= actorsWithin } ?? false
        if answers { lastAnswer = now }
        if actors { lastActors = now }
        if answers, actors {
            everWell = true
            return .well
        }
        guard everWell else {
            let silent = now - startedAt
            return silent >= startupLimit
                ? .failed(Self.neverStarted, seconds: silent) : .ailing(Self.starting, seconds: silent)
        }
        let what = Self.complaint(answers: answers, actors: actors)
        if !answers, now - lastAnswer >= limit { return .failed(what, seconds: now - lastAnswer) }
        if !actors, now - lastActors >= actorsLimit { return .failed(what, seconds: now - lastActors) }
        return .ailing(what, seconds: max(answers ? 0 : now - lastAnswer, actors ? 0 : now - lastActors))
    }

    static let starting = "it is still starting"
    static let neverStarted = "it never finished starting"

    static func complaint(answers: Bool, actors: Bool) -> String {
        switch (answers, actors) {
        case (false, false): return "its listener does not answer and its actors do not run"
        case (false, true): return "its listener does not answer"
        default: return "its listener answers but its actors do not run"
        }
    }
}

/// The server watching itself, and ending itself when it has stopped answering.
///
/// Ending is the recovery: the service manager starts the server again within seconds, and the
/// start reads every open turn back from the journal. What is ended here is a server nobody can
/// reach, which until now stayed that way until a person at the machine restarted it by hand.
/// Before it goes it writes down what it saw, every thread's state and, where the machine has the
/// tool for it, every thread's stack, so the wedge it ended is one that can be found.
///
/// Under systemd it also keeps the manager's own watchdog fed from the same thread, armed from
/// here rather than in the unit so that a unit never outlives the program that feeds it. That one
/// catches what this one cannot: a process stopped whole.
final class Watchdog: @unchecked Sendable {
    struct Settings: Sendable {
        var port: Int
        var address: String
        var password: String
        var limit: Double
        var stateDirectory: String

        /// `BRIDGE_WATCHDOG` seconds, 90 unset, and 0 to leave the server unwatched.
        static func limit(environment: [String: String]) -> Double {
            guard let text = environment["BRIDGE_WATCHDOG"], let seconds = Double(text) else { return 90 }
            return seconds <= 0 ? 0 : max(seconds, 15)
        }
    }

    static let shared = Watchdog()
    static let tick: Double = 5

    private let lock = NSLock()
    private var lastBeat: Double?
    private var deadline: Double?
    private var deadlineCode: Int32 = 0
    private var started = false
    private var lastVerdict: WatchdogJudge.Verdict = .ailing(WatchdogJudge.starting, seconds: 0)

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    /// Said by the actors, from a task that has to cross them to say it.
    func beat() {
        let moment = Self.now()
        lock.withLock { lastBeat = moment }
    }

    /// Ends the process `seconds` from now whatever else is going on: a goodbye that waits on
    /// something that never comes still ends.
    func exit(within seconds: Double, code: Int32 = 0) {
        let moment = Self.now() + seconds
        lock.withLock {
            guard deadline == nil else { return }
            deadline = moment
            deadlineCode = code
        }
    }

    var verdict: WatchdogJudge.Verdict { lock.withLock { lastVerdict } }

    func start(_ settings: Settings) {
        let already = lock.withLock { () -> Bool in
            defer { started = true }
            return started
        }
        guard !already else { return }
        let thread = Thread { [self] in run(settings) }
        thread.name = "watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Ends the process and, first, the work it started: the service manager gives what is left
    /// in the service its whole patience before it starts the server again, and nothing a turn
    /// was running outlives the server it spoke through anyway.
    private static func end(_ code: Int32) -> Never {
        WorkGroups.current?.endAll()
        _exit(code)
    }

    private func run(_ settings: Settings) {
        var judge = WatchdogJudge(limit: settings.limit, startedAt: Self.now())
        if settings.limit > 0 {
            ServiceNotify.send("WATCHDOG_USEC=\(Int(max(settings.limit * 2, 30)) * 1_000_000)")
        }
        while true {
            ServiceNotify.send("WATCHDOG=1")
            let now = Self.now()
            let (beat, due, code) = lock.withLock { (lastBeat, deadline, deadlineCode) }
            if let due, now >= due { Self.end(code) }
            if settings.limit > 0 {
                let answers = HealthProbe.answers(
                    address: settings.address, port: settings.port, password: settings.password)
                let verdict = judge.judge(
                    answers: answers, actorsSilentFor: beat.map { Self.now() - $0 }, at: Self.now())
                lock.withLock { lastVerdict = verdict }
                if case .failed(let what, let seconds) = verdict {
                    WedgeReport.record(what: what, seconds: seconds, stateDirectory: settings.stateDirectory)
                    OwnEndings.note(stateDirectory: settings.stateDirectory)
                    Self.end(70)
                }
            }
            Thread.sleep(forTimeInterval: due == nil ? Self.tick : 0.5)
        }
    }
}

/// The server asked to stop, and stopping.
///
/// The listener's own way out waits for every request in flight, and a stream a client holds
/// open never ends, so a stop used to run into the service manager's patience: it killed every
/// process in the service before the server had written down what it knew. Here the goodbye
/// starts the moment the signal lands and the process ends ten seconds later whether or not the
/// goodbye has finished.
enum StopRequest {
    static let patience: Double = 10
    nonisolated(unsafe) private static var source: DispatchSourceSignal?

    static func answer(with farewell: @escaping @Sendable () async -> Void) {
        signal(SIGTERM, SIG_IGN)
        let asked = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        asked.setEventHandler {
            Watchdog.shared.exit(within: patience)
            Task {
                await farewell()
                exit(0)
            }
        }
        asked.resume()
        source = asked
    }
}

/// The times the server ended itself because it had stopped answering.
///
/// A turn cut off by that was cut off by the server's own fault, at no moment the person chose,
/// so the start that follows picks every such turn back up without being asked. Once: a server
/// that ended itself twice inside half an hour is being wedged by something a turn does, and
/// picking the turns up again would be how it gets wedged a third time.
enum OwnEndings {
    static let name = "watchdog-endings.json"
    static let fresh: TimeInterval = 300
    static let calm: TimeInterval = 1800
    static let kept = 8

    static func read(stateDirectory: String, file: String = name) -> [Double] {
        guard let data = FileManager.default.contents(atPath: "\(stateDirectory)/\(file)"),
            let times = try? JSONDecoder().decode([Double].self, from: data)
        else { return [] }
        return times
    }

    static func note(stateDirectory: String, file: String = name, at moment: Date = Date()) {
        let earlier = read(stateDirectory: stateDirectory, file: file)
        let times = Array((earlier + [moment.timeIntervalSince1970]).suffix(kept))
        guard let data = try? JSONEncoder().encode(times) else { return }
        try? data.write(to: URL(fileURLWithPath: "\(stateDirectory)/\(file)"), options: .atomic)
    }

    /// Whether this start follows the server ending itself, and it is the first such start in a
    /// while.
    static func owesResume(_ times: [Double], now: Date = Date()) -> Bool {
        guard let last = times.last else { return false }
        let age = now.timeIntervalSince1970 - last
        guard age >= 0, age < fresh else { return false }
        return !times.dropLast().contains { last - $0 < calm }
    }
}

/// The times a person asked the server to restart now rather than wait for the machine to go quiet.
///
/// That press is made on a machine too busy to ever be idle, to read a config again or to get out
/// from under the load, never to throw the work away: a turn the person wants gone is stopped, not
/// restarted. So the start that follows picks every turn it cut off back up without being asked,
/// under the same once-in-half-an-hour rule as the server's own endings: a second press inside it
/// says the turns themselves are what is being restarted away from.
enum ChosenRestarts {
    static let name = "chosen-restarts.json"

    static func read(stateDirectory: String) -> [Double] {
        OwnEndings.read(stateDirectory: stateDirectory, file: name)
    }

    static func note(stateDirectory: String, at moment: Date = Date()) {
        OwnEndings.note(stateDirectory: stateDirectory, file: name, at: moment)
    }
}

/// A wedge made on purpose, to rehearse the watchdog on a real service: `BRIDGE_REHEARSE_WEDGE`
/// seconds after the server starts, the store's actor is taken and never given back, which is
/// what a call that never returns does to it. Nothing sets this but a test.
enum Rehearsal {
    static func wedge(
        _ store: SessionStore, environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let text = environment["BRIDGE_REHEARSE_WEDGE"], let seconds = Double(text), seconds > 0 else {
            return
        }
        Task.detached {
            try? await Task.sleep(for: .seconds(seconds))
            await store.holdForGood()
        }
    }
}

/// One request to the server's own listener, made with nothing the server itself runs on.
enum HealthProbe {
    static let timeoutMilliseconds: Int32 = 4000

    /// Whether the listener answered anything that reads as HTTP inside the timeout. A refusal for
    /// want of a password is an answer: the question is whether the server is there.
    static func answers(address: String, port: Int, password: String) -> Bool {
        let host = address == "0.0.0.0" || address.isEmpty ? "127.0.0.1" : address
        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = in_port_t(UInt16(truncatingIfNeeded: port)).bigEndian
        guard inet_pton(AF_INET, host, &target.sin_addr) == 1 else { return true }
        #if os(Linux)
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
        let connected = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 || errno == EINPROGRESS else { return false }
        guard wait(descriptor, for: Int16(POLLOUT)) else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length) == 0, failure == 0 else {
            return false
        }
        var request = "GET /health HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n"
        if !password.isEmpty {
            request += "Authorization: Basic \(Data("claude:\(password)".utf8).base64EncodedString())\r\n"
        }
        request += "\r\n"
        let sent = request.withCString { send(descriptor, $0, strlen($0), Int32(MSG_NOSIGNAL_OR_ZERO)) }
        guard sent > 0, wait(descriptor, for: Int16(POLLIN)) else { return false }
        var buffer = [UInt8](repeating: 0, count: 16)
        let received = recv(descriptor, &buffer, buffer.count, 0)
        return received >= 5 && String(decoding: buffer.prefix(5), as: UTF8.self) == "HTTP/"
    }

    private static func wait(_ descriptor: Int32, for events: Int16) -> Bool {
        var watched = pollfd(fd: descriptor, events: events, revents: 0)
        return poll(&watched, 1, timeoutMilliseconds) == 1 && watched.revents & events != 0
    }

    #if os(Linux)
        private static let MSG_NOSIGNAL_OR_ZERO = Int(MSG_NOSIGNAL)
    #else
        private static let MSG_NOSIGNAL_OR_ZERO = 0
    #endif
}

/// Words for the service manager, where there is one listening: systemd hands a service the
/// address of a socket to say them to (`NotifyAccess=`), and nothing is said anywhere else.
enum ServiceNotify {
    private static let address = ProcessInfo.processInfo.environment["NOTIFY_SOCKET"]

    static func send(_ words: String) {
        #if os(Linux)
            guard let address, !address.isEmpty else { return }
            let descriptor = socket(AF_UNIX, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            var target = sockaddr_un()
            target.sun_family = sa_family_t(AF_UNIX)
            var bytes = Array(address.utf8)
            let capacity = MemoryLayout.size(ofValue: target.sun_path)
            guard bytes.count < capacity else { return }
            if bytes.first == UInt8(ascii: "@") { bytes[0] = 0 }
            withUnsafeMutableBytes(of: &target.sun_path) { path in
                for (index, byte) in bytes.enumerated() { path[index] = byte }
            }
            let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count)
            _ = words.withCString { text in
                withUnsafePointer(to: &target) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(descriptor, text, strlen(text), Int32(MSG_NOSIGNAL), $0, length)
                    }
                }
            }
        #endif
    }
}

/// What a server that stopped answering looked like, written down before it is ended.
enum WedgeReport {
    static let logName = "watchdog.log"
    static let stacksName = "watchdog-stacks.txt"
    static let stackSeconds: Double = 10

    static func record(what: String, seconds: Double, stateDirectory: String) {
        var lines = [
            "[watchdog] \(ServerIdentity.program) \(BridgeVersion.running?.version ?? BridgeVersion.fallback) "
                + "(pid \(getpid())) stopped answering: \(what), for \(Int(seconds))s. "
                + "Ending it so the service manager starts it again.",
            "[watchdog] machine: \(machineLine())",
        ]
        lines += threadLines()
        let stacks = "\(stateDirectory)/\(stacksName)"
        if saveStacks(to: stacks) { lines.append("[watchdog] every thread's stack: \(stacks)") }
        let text = lines.joined(separator: "\n") + "\n"
        FileHandle.standardError.write(Data(text.utf8))
        append("\(stamp()) \(text)", to: "\(stateDirectory)/\(logName)")
    }

    private static func stamp() -> String { ISO8601DateFormatter().string(from: Date()) }

    private static func append(_ text: String, to path: String) {
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        if size > 1 << 20 { try? FileManager.default.removeItem(atPath: path) }
        let descriptor = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        _ = text.withCString { write(descriptor, $0, strlen($0)) }
    }

    static func machineLine() -> String {
        #if os(Linux)
            let memory = Pressure.full10(ProcessProbe.readProcText("/proc/pressure/memory") ?? "")
            let io = Pressure.full10(ProcessProbe.readProcText("/proc/pressure/io") ?? "")
            let load = (ProcessProbe.readProcText("/proc/loadavg") ?? "").split(separator: " ").prefix(3)
                .joined(separator: " ")
            return "stalled on memory \(memory)% and on disk \(io)% of the last 10s, load \(load)"
        #else
            return "\(ProcessInfo.processInfo.activeProcessorCount) processors"
        #endif
    }

    /// Every thread by name, state and the processor time it has used: a thread that is running
    /// and one that waits on a lock that never opens read differently here.
    static func threadLines(limit: Int = 80) -> [String] {
        #if os(Linux)
            let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
            var states: [Character: Int] = [:]
            var rows: [String] = []
            for task in tasks.sorted() {
                guard let stat = ProcessProbe.readProcText("/proc/self/task/\(task)/stat"),
                    let open = stat.firstIndex(of: "("), let close = stat.lastIndex(of: ")")
                else { continue }
                let name = stat[stat.index(after: open)..<close]
                let fields = stat[stat.index(after: close)...].split(separator: " ")
                guard fields.count > 13, let state = fields[0].first else { continue }
                states[state, default: 0] += 1
                let ticks = (Double(fields[11]) ?? 0) + (Double(fields[12]) ?? 0)
                rows.append("[watchdog]   \(task) \(name) \(state) \(String(format: "%.1f", ticks / 100))s")
            }
            let summary = states.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
                .joined(separator: ", ")
            return ["[watchdog] threads: \(tasks.count) (\(summary))"] + rows.prefix(limit)
        #else
            return []
        #endif
    }

    /// Every thread's stack, taken by the tool the system has for it: `eu-stack` where elfutils
    /// is installed, `sample` on a Mac. False where there is none or it did not finish in time.
    static func saveStacks(to path: String) -> Bool {
        #if os(Linux)
            let tool = "/usr/bin/eu-stack"
            let arguments = [tool, "-p", "\(getpid())"]
            Tracing.allowAnyTracer()
        #else
            let tool = "/usr/bin/sample"
            let arguments = [tool, "\(getpid())", "1", "-mayDie"]
        #endif
        guard access(tool, X_OK) == 0 else { return false }
        var actions = SpawnActions()
        posix_spawn_file_actions_init(&actions.value)
        defer { posix_spawn_file_actions_destroy(&actions.value) }
        posix_spawn_file_actions_addopen(&actions.value, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions.value, 1, path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions.value, 1, 2)
        let argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, tool, &actions.value, nil, argv, nil) == 0 else { return false }
        let until = Watchdog.now() + stackSeconds
        var status: Int32 = 0
        while Watchdog.now() < until {
            if waitpid(pid, &status, WNOHANG) == pid { return status == 0 }
            usleep(100_000)
        }
        kill(pid, SIGKILL)
        waitpid(pid, &status, 0)
        return false
    }

    private struct SpawnActions {
        #if os(Linux)
            var value = posix_spawn_file_actions_t()
        #else
            var value: posix_spawn_file_actions_t?
        #endif
    }
}

#if os(Linux)
    /// Lets a tool this process starts read this process's threads. A machine that only lets a
    /// parent trace its children (the kernel's default on most systems) otherwise refuses the one
    /// reader a wedged server can start: its own child.
    enum Tracing {
        private typealias Control = @convention(c) (Int32, UInt, UInt, UInt, UInt) -> Int32
        private static let setTracer: Int32 = 0x5961_6d61
        private static let anyTracer = UInt.max

        static func allowAnyTracer() {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: 0), "prctl") else { return }
            _ = unsafeBitCast(symbol, to: Control.self)(setTracer, anyTracer, 0, 0, 0)
        }
    }
#endif
