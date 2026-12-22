import Foundation

/// The launch agent on a Mac, brought up to what the server needs of it.
///
/// launchd holds a job whose plist names no `ProcessType`, and every process the job starts, to
/// the scheduling of background work: on an Apple silicon Mac with eighteen cores a build an agent
/// ran was packed onto six of them while the other twelve stood idle, and took eight times as long
/// as the same build in a terminal. Nothing a running process can ask for lifts that, only the
/// plist can, so a plist written by an earlier installer is given the one key it lacks. launchd
/// reads a plist when the job is loaded and never again, and unloading the job ends the server, so
/// the change is made by a job of its own at the server's start, before a single conversation is
/// read. That job puts the plist back as it was when launchd will not take the new one.
struct LaunchAgentSettings: Sendable {
    static let key = "ProcessType"
    static let value = "Interactive"
    static let word = "settle-service"

    /// How long after it was asked for the job may still stop the server. Past it the server has
    /// begun to serve, and a turn may be under way.
    static let patience: TimeInterval = 60
    /// How long the server waits for a job that never says it is done before it serves as it is:
    /// longer than the job may still stop it, so the two never overlap.
    static let wait: Duration = .seconds(90)

    enum Outcome: Sendable, Equatable {
        case settled
        /// Nothing was changed, or the plist was put back and loaded; with the reason.
        case kept(String)
    }

    var home: String
    var stateDirectory: String
    var user: String
    /// The label the service is loaded under.
    var label: String
    var run: @Sendable (_ executable: String, _ arguments: [String]) -> ServiceAnswer
    /// The seconds between two questions to a launchd that is still settling.
    var pause: TimeInterval = 1

    static func machine(home: String, stateDirectory: String, label: String) -> LaunchAgentSettings {
        LaunchAgentSettings(
            home: home, stateDirectory: stateDirectory, user: String(getuid()), label: label,
            run: { Shell.answer($0, $1, timeout: 40) })
    }

    var plist: String {
        URL(fileURLWithPath: "\(home)/Library/LaunchAgents/\(label).plist").resolvingSymlinksInPath().path
    }
    var jobLabel: String { "\(label).settle" }
    private var jobFile: String { "\(stateDirectory)/settle.plist" }
    private var markerPath: String { "\(stateDirectory)/\(ServiceSettings.marker)" }
    private var domain: String { "gui/\(user)" }

    /// The plist with the key it lacks, every other byte of it as it was. Nil when the plist says
    /// a `ProcessType` already, whichever it is, and when it cannot be read as one.
    static func completed(_ text: String) -> String? {
        guard let before = dictionary(text), before[key] == nil,
            let end = text.range(of: "</dict>", options: .backwards)
        else { return nil }
        var after = text
        after.insert(contentsOf: "  <key>\(key)</key><string>\(value)</string>\n", at: end.lowerBound)
        guard let read = dictionary(after), read[key] as? String == value, read.count == before.count + 1
        else { return nil }
        return after
    }

    private static func dictionary(_ text: String) -> [String: Any]? {
        try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any]
    }

    /// Whether this process is the one launchd runs as the service. The label a job hands down in
    /// its environment says nothing: every agent's shell inherits it, and a server started there
    /// for a test must never have the real one unloaded.
    func isService(process: Int32 = getpid()) -> Bool {
        servicePID == process
    }

    private var servicePID: Int32? {
        for line in run("launchctl", ["print", "\(domain)/\(label)"]).output.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count == 3, words[0] == "pid", words[1] == "=" { return Int32(words[2]) }
        }
        return nil
    }

    /// Whether the plist lacks the key and nothing was tried for it lately.
    func isOwed(now: Date = Date()) -> Bool {
        guard let text = read(plist), Self.completed(text) != nil else { return false }
        return !ServiceSettings.triedLately(markerPath, now: now)
    }

    /// Writes down that a change is under way and for which process, then has launchd run the
    /// job. False when launchd would not take the job, with nothing changed.
    func start(executable: String, process: Int32 = getpid(), now: Date = Date()) -> Bool {
        let request = Request(at: now.timeIntervalSince1970, pid: process)
        guard let marker = try? JSONEncoder().encode(request),
            (try? marker.write(to: URL(fileURLWithPath: markerPath), options: .atomic)) != nil,
            let job = try? PropertyListSerialization.data(
                fromPropertyList: [
                    "Label": jobLabel,
                    "ProgramArguments": [executable, Self.word, label, home],
                    "RunAtLoad": true,
                    "StandardOutPath": "\(stateDirectory)/settle.log",
                    "StandardErrorPath": "\(stateDirectory)/settle.log",
                ] as [String: Any], format: .xml, options: 0),
            (try? job.write(to: URL(fileURLWithPath: jobFile), options: .atomic)) != nil
        else { return false }
        _ = run("launchctl", ["bootout", "\(domain)/\(jobLabel)"])
        return load(jobFile, attempts: 10)
    }

    /// Whether the job has yet to say it is done. Once it has, it stops nothing any more.
    var isUnderWay: Bool { FileManager.default.fileExists(atPath: jobFile) }

    /// The change itself, made by the job: the plist is completed, and the service is unloaded
    /// and loaded again under it.
    func settle(now: () -> Date = Date.init) -> Outcome {
        guard let marker = FileManager.default.contents(atPath: markerPath),
            let request = try? JSONDecoder().decode(Request.self, from: marker)
        else { return .kept("nothing asked for it") }
        guard servicePID == request.pid else { return .kept("the server that asked for it has ended") }
        guard let before = read(plist), let after = Self.completed(before) else {
            return .kept("\(plist) needs nothing")
        }
        guard (0..<Self.patience).contains(now().timeIntervalSince1970 - request.at) else {
            return .kept("the server asked too long ago and is serving by now")
        }
        guard write(after) else { return .kept("\(plist) could not be written") }
        unload()
        if load(plist, attempts: 15) { return .settled }
        let restored = write(before)
        guard load(plist, attempts: 60) else {
            return .kept("launchd took neither the new \(plist) nor the one it had\(restored ? "" : ", which could not be put back")")
        }
        return .kept("launchd would not take \(plist) with \(Self.key); it is as it was")
    }

    /// The last thing the job does: it takes itself out of launchd, which ends it.
    func leave() {
        try? FileManager.default.removeItem(atPath: jobFile)
        _ = run("launchctl", ["bootout", "\(domain)/\(jobLabel)"])
    }

    private struct Request: Codable {
        var at: Double
        var pid: Int32
    }

    /// launchd answers a bootout before the job is gone and refuses to load it again until it is.
    private func unload() {
        _ = run("launchctl", ["bootout", "\(domain)/\(label)"])
        for _ in 0..<60 {
            guard run("launchctl", ["print", "\(domain)/\(label)"]).succeeded else { return }
            Thread.sleep(forTimeInterval: pause / 2)
        }
    }

    private func load(_ file: String, attempts: Int) -> Bool {
        for _ in 0..<attempts {
            if run("launchctl", ["bootstrap", domain, file]).succeeded { return true }
            Thread.sleep(forTimeInterval: pause)
        }
        return false
    }

    private func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// Puts the text in the plist's place whole, readable by whoever could read it before: a
    /// person may have written the server's password into it.
    private func write(_ text: String) -> Bool {
        let files = FileManager.default
        let mode = (try? files.attributesOfItem(atPath: plist))?[.posixPermissions] as? NSNumber
        let draft = "\(plist).\(getpid())"
        guard
            files.createFile(
                atPath: draft, contents: Data(text.utf8), attributes: [.posixPermissions: mode ?? 0o600])
        else { return false }
        guard rename(draft, plist) == 0 else {
            try? files.removeItem(atPath: draft)
            return false
        }
        return true
    }
}

extension LaunchAgentSettings {
    /// Looks once, at the server's start. A server launchd runs under a plist that lacks the key
    /// has it added and waits to be stopped for it; every other goes straight on to serve.
    static func atStartup(
        home: String, stateDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async {
        #if os(macOS)
            guard environment["BRIDGE_SERVICE_SETTINGS"] != "0", let label = environment["XPC_SERVICE_NAME"],
                [ServerIdentity.label, ServerIdentity.Former.label].contains(label),
                let executable = Bundle.main.executablePath
            else { return }
            let settings = machine(home: home, stateDirectory: stateDirectory, label: label)
            guard settings.isOwed(), settings.isService() else { return }
            guard settings.start(executable: executable) else {
                log("launchd would not take the job that adds \(key) to \(settings.plist); serving without it")
                return
            }
            log("adding \(key) to \(settings.plist), so that agents get every core; this service is stopped and started again under it")
            let deadline = ContinuousClock.now + wait
            while ContinuousClock.now < deadline, settings.isUnderWay {
                try? await Task.sleep(for: .milliseconds(200))
            }
            log("this service was not stopped; serving without \(key), see \(stateDirectory)/settle.log")
        #endif
    }

    fileprivate static func log(_ message: String) {
        FileHandle.standardError.write(Data("[service-settings] \(message)\n".utf8))
    }
}

/// `tailscode-server settle-service <label> <home>`: the change to the launch agent, run as a job
/// of its own. A job starts with none of the environment the server has, so it is told which home
/// the server took for its own.
enum LaunchAgentSettingsCommand {
    static func isRequest(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first == LaunchAgentSettings.word
    }

    static func run(
        arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        guard arguments.count == 4 else { return 2 }
        let settings = LaunchAgentSettings.machine(
            home: arguments[3], stateDirectory: ServerIdentity.homeFolder(home: arguments[3]), label: arguments[2])
        guard environment["XPC_SERVICE_NAME"] == settings.jobLabel else {
            print("\(ServerIdentity.program): only the server itself asks for this, as a job of its own.")
            return 2
        }
        let outcome = settings.settle()
        LaunchAgentSettings.log(sentence(outcome, plist: settings.plist))
        settings.leave()
        return outcome == .settled ? 0 : 1
    }

    /// What the log is told. It is written before the job takes itself out of launchd, which ends
    /// this process with whatever it had not written yet.
    private static func sentence(_ outcome: LaunchAgentSettings.Outcome, plist: String) -> String {
        switch outcome {
        case .settled: "\(plist) says \(LaunchAgentSettings.key) now; the service was loaded again under it"
        case .kept(let reason): "the service stays as it is: \(reason)"
        }
    }
}
