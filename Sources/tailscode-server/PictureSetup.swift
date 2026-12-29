import Foundation
import SetupKit

/// What this machine would make pictures with, read from the machine and never remembered.
struct PictureMachine: Sendable, Equatable {
    /// Why this machine cannot be set up from the app. Clients read these words, so they are added to
    /// and never renamed.
    enum Obstacle: String, Sendable {
        /// Not Linux on an Intel or AMD processor, which is what the install is made for.
        case system
        /// No NVIDIA graphics card.
        case card
        /// An NVIDIA graphics card is in the machine and no driver answers for it.
        case driver
        /// The card has less memory than the model needs.
        case smallCard
        /// No systemd for this user to keep the renderer running with.
        case services
        /// No tailnet address, the only one besides its own a renderer with no sign-in may answer on.
        case tailnet
        /// Something that is not ours already holds the renderer's port.
        case taken
    }

    /// The least memory a card the model is offered on has. An 8 GB card says a little under it.
    static let leastMemoryMB = 7_600

    var card: String?
    var memoryMB: Int?
    var freeBytes: Int64
    var obstacle: Obstacle?
    /// The Linux it runs, as `/etc/os-release` names it (`ubuntu`, `arch`): how a driver is put on differs.
    var system: String?

    /// Whether an NVIDIA graphics card sits on the bus, driver or none.
    static func hasNvidiaCard(on bus: URL = URL(fileURLWithPath: "/sys/bus/pci/devices")) -> Bool {
        let devices = (try? FileManager.default.contentsOfDirectory(at: bus, includingPropertiesForKeys: nil)) ?? []
        return devices.contains { device in
            func word(_ name: String) -> String {
                ((try? String(contentsOf: device.appendingPathComponent(name), encoding: .utf8)) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            return word("vendor") == "0x10de" && word("class").hasPrefix("0x03")
        }
    }

    /// What `/etc/os-release` calls the system, and what it is made from when that is Ubuntu or Debian.
    static func system(in release: String) -> String? {
        var words: [String: String] = [:]
        for line in release.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            words[String(parts[0])] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).lowercased()
        }
        let family = (words["ID_LIKE"] ?? "").split(separator: " ").map(String.init)
        return family.contains("ubuntu") ? "ubuntu" : words["ID"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The card with the most memory of those `nvidia-smi` lists, one `name, megabytes` to a line.
    static func card(in listing: String) -> (name: String, memoryMB: Int)? {
        listing.split(separator: "\n").compactMap { line -> (name: String, memoryMB: Int)? in
            guard let comma = line.lastIndex(of: ","),
                let memory = Int(line[line.index(after: comma)...].trimmingCharacters(in: .whitespaces))
            else { return nil }
            let name = line[..<comma].trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : (name, memory)
        }.max { $0.memoryMB < $1.memoryMB }
    }
}

/// Making pictures possible on this machine because somebody pressed one button on a phone: what it
/// has, the install that is running or how the last one ended, and the service that came of it.
///
/// The install is a job of the service manager's own (`pictures-install.sh` says what it does), so a
/// server that restarts or updates itself in the middle of thirty gigabytes loses nothing. What is
/// known about it is read back from the folder every time, for the same reason.
actor PictureSetup {
    static let fix = "media.install"
    static let check = "media.install"

    struct Place: Sendable {
        /// The one folder everything goes in, and is removed with.
        var root: URL
        var port = 8188
        /// The unit the renderer runs as; the install runs as `<unit>-install`.
        var unit = "tailscode-pictures"

        var installUnit: String { "\(unit)-install" }
    }

    /// The bytes the folder comes to: the three model files, and Python with everything ComfyUI needs.
    static let modelBytes: Int64 = 17_283_091_112
    static let programBytes: Int64 = 7_560_000_000
    static let totalBytes = modelBytes + programBytes
    /// What has to be free beside that while packages are being unpacked.
    static let slackBytes: Int64 = 3_000_000_000

    private static let marker = ".tailscode-pictures"

    private let place: Place
    private let tailscale: String?
    private let run: @Sendable (String, [String]) async -> (status: Int32, output: String)
    private let free: @Sendable (URL) -> Int64
    private let holdsCard: @Sendable () -> Bool
    private let finished: @Sendable (Bool) async -> Void
    private var measured: (bytes: Int64, at: Date)?
    private var machine: (reading: PictureMachine, at: Date)?
    private var follower: Task<Void, Never>?

    init(
        place: Place, tailscale: String?,
        run: @escaping @Sendable (String, [String]) async -> (status: Int32, output: String) = PictureSetup.command,
        free: @escaping @Sendable (URL) -> Int64 = PictureSetup.freeBytes,
        holdsCard: @escaping @Sendable () -> Bool = { PictureMachine.hasNvidiaCard() },
        finished: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) {
        self.place = place
        self.tailscale = tailscale
        self.run = run
        self.free = free
        self.holdsCard = holdsCard
        self.finished = finished
    }

    /// Takes up an install that was running when this server was last stopped.
    func resume() async {
        if await isInstalling() { follow() }
    }

    func report() async -> SetupReport {
        if isInstalled, await isActive(place.unit) {
            return SetupReport(
                capability: SetupCapability.media, ready: true,
                checks: [SetupCheck(id: Self.check, state: .ok, facts: ["port": "\(place.port)"])])
        }
        let reading = await read()
        var facts = ["port": "\(place.port)", "freeMB": "\(reading.freeBytes / 1_048_576)"]
        facts["card"] = reading.card
        facts["memoryMB"] = reading.memoryMB.map(String.init)
        facts["system"] = reading.system
        if let job = await job(), !job.state.isSettled {
            facts["job"] = job.id
            return SetupReport(
                capability: SetupCapability.media, ready: false,
                checks: [SetupCheck(id: Self.check, state: .working, facts: facts)], job: job)
        }
        if let obstacle = reading.obstacle {
            facts["reason"] = obstacle.rawValue
            return SetupReport(
                capability: SetupCapability.media, available: false, ready: false,
                checks: [SetupCheck(id: Self.check, state: .unavailable, facts: facts)])
        }
        let left = max(0, Self.totalBytes - (isInstalled ? Self.totalBytes : await bytesHere()))
        let need = left == 0 ? 0 : left + Self.slackBytes
        if reading.freeBytes < need {
            facts["reason"] = "noDisk"
            facts["needMB"] = "\(need / 1_048_576)"
            return SetupReport(
                capability: SetupCapability.media, ready: false,
                checks: [SetupCheck(id: Self.check, state: .blocked, facts: facts)])
        }
        if let failure = word("failure") {
            facts["lastFailure"] = failure
            facts["lastJob"] = word("job")
        } else if word("job") != nil, !isInstalled {
            facts["lastFailure"] = "interrupted"
            facts["lastJob"] = word("job")
        }
        return SetupReport(
            capability: SetupCapability.media, ready: false,
            checks: [
                SetupCheck(
                    id: Self.check, state: .todo, facts: facts,
                    fix: SetupFix(id: Self.fix, kind: .job, bytes: left))
            ])
    }

    /// The install that is running, or how the last one ended.
    func job() async -> SetupJob? {
        guard let id = word("job") else { return nil }
        var job = SetupJob(
            id: id, fix: Self.fix, state: .running, step: word("step") ?? "starting",
            bytesTotal: Self.totalBytes, startedAt: Double(id.split(separator: "-").last ?? "") ?? 0)
        if isInstalled {
            job.state = .succeeded
            job.bytesDone = Self.totalBytes
        } else if await isInstalling() {
            job.bytesDone = job.step == "start" ? Self.totalBytes : min(await bytesHere(), Self.totalBytes * 99 / 100)
        } else {
            guard !isInstalled else { return await self.job() }
            job.state = .failed
            job.failure = word("failure") ?? "interrupted"
            job.bytesDone = await bytesHere()
        }
        job.fraction = job.bytesDone.map { Double($0) / Double(Self.totalBytes) }
        return job
    }

    /// Starts the install, or answers with the one that is running. Nil when this machine cannot.
    func start() async -> SetupJob? {
        if let running = await job(), !running.state.isSettled { return running }
        let report = await report()
        guard report.available, report.checks.first?.fix?.id == Self.fix else { return await job() }
        let files = FileManager.default
        do {
            try files.createDirectory(at: place.root, withIntermediateDirectories: true)
            try Data().write(to: file(Self.marker))
            for stale in ["failure", "step", "installed"] { try? files.removeItem(at: file(stale)) }
            try Data(PackageResources.pictures_install_sh).write(to: file("install.sh"))
            try Data("pictures-\(Int(Date().timeIntervalSince1970))\n".utf8).write(to: file("job"))
        } catch {
            return nil
        }
        measured = nil
        _ = await run("systemctl", ["--user", "reset-failed", "\(place.installUnit).service"])
        let started = await run(
            "systemd-run",
            [
                "--user", "--collect", "--quiet", "--unit", place.installUnit, "-p", "Nice=10",
                "-E", "PICTURES_ROOT=\(place.root.path)", "-E", "PICTURES_PORT=\(place.port)",
                "-E", "PICTURES_UNIT=\(place.unit)", "-E", "PICTURES_TAILSCALE=\(tailscale ?? "tailscale")",
                "bash", "-c", "exec bash \"$PICTURES_ROOT/install.sh\" >\"$PICTURES_ROOT/install.log\" 2>&1",
            ])
        if started.status != 0 { try? Data("service\n".utf8).write(to: file("failure")) }
        follow()
        return await job()
    }

    /// Stops the install and takes away what it had fetched. One that ended well is left alone: that is
    /// somebody's renderer by then.
    func cancel() async {
        guard !isInstalled else { return }
        follower?.cancel()
        follower = nil
        _ = await run("systemctl", ["--user", "stop", "\(place.installUnit).service"])
        guard !isInstalled, FileManager.default.fileExists(atPath: file(Self.marker).path) else { return }
        _ = await run("systemctl", ["--user", "disable", "--now", "\(place.unit).service"])
        try? FileManager.default.removeItem(at: place.root)
        measured = nil
    }

    private func follow() {
        guard follower == nil else { return }
        follower = Task { [weak self, finished] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                if await self.isInstalling() { continue }
                await self.settle()
                return await finished(await self.isInstalled)
            }
        }
    }

    private func settle() { follower = nil }

    private var isInstalled: Bool { FileManager.default.fileExists(atPath: file("installed").path) }

    private func isInstalling() async -> Bool { await isActive(place.installUnit) }

    private func isActive(_ unit: String) async -> Bool {
        let answer = await run("systemctl", ["--user", "is-active", "\(unit).service"])
        return ["active", "activating", "reloading"].contains(answer.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func file(_ name: String) -> URL { place.root.appendingPathComponent(name) }

    private func word(_ name: String) -> String? {
        guard let text = try? String(contentsOf: file(name), encoding: .utf8) else { return nil }
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return word.isEmpty ? nil : word
    }

    /// What the folder holds so far, asked of `du` at most every two seconds.
    private func bytesHere() async -> Int64 {
        if let measured, Date().timeIntervalSince(measured.at) < 2 { return measured.bytes }
        let answer = await run("du", ["-s", "--block-size=1", "--apparent-size", place.root.path])
        let bytes = answer.output.split(separator: "\t").first.flatMap { Int64($0) } ?? 0
        measured = (bytes, Date())
        return bytes
    }

    private func read() async -> PictureMachine {
        if let machine, Date().timeIntervalSince(machine.at) < 10 { return machine.reading }
        let reading = await look()
        machine = (reading, Date())
        return reading
    }

    private func look() async -> PictureMachine {
        var reading = PictureMachine(freeBytes: free(place.root))
        #if !(os(Linux) && arch(x86_64))
            reading.obstacle = .system
            return reading
        #else
            reading.system = (try? String(contentsOfFile: "/etc/os-release", encoding: .utf8)).flatMap(PictureMachine.system)
            let listing = await run("nvidia-smi", ["--query-gpu=name,memory.total", "--format=csv,noheader,nounits"])
            guard listing.status == 0, let card = PictureMachine.card(in: listing.output) else {
                reading.obstacle = holdsCard() ? .driver : .card
                return reading
            }
            reading.card = card.name
            reading.memoryMB = card.memoryMB
            if card.memoryMB < PictureMachine.leastMemoryMB {
                reading.obstacle = .smallCard
            } else if await run("systemctl", ["--user", "show", "--property=Version"]).status != 0 {
                reading.obstacle = .services
            } else if await !hasTailnetAddress() {
                reading.obstacle = .tailnet
            } else if await RenderQueue.isTaken(port: place.port), await !isActive(place.unit) {
                reading.obstacle = .taken
            }
            return reading
        #endif
    }

    private func hasTailnetAddress() async -> Bool {
        guard let tailscale else { return false }
        let answer = await run(tailscale, ["ip", "-4"])
        return answer.status == 0 && !answer.output.isEmpty
    }

    /// The room where the folder goes, which may not be there yet.
    static func freeBytes(at root: URL) -> Int64 {
        var directory = root
        while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
            directory.deleteLastPathComponent()
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// Runs one short program and gives back what it wrote; one that is not here answers 127.
    static func command(_ program: String, _ arguments: [String]) async -> (status: Int32, output: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [program] + arguments
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let output = Spawning.pipe()
                process.standardOutput = output
                do { try process.runAllowingBusyExecutable() } catch {
                    return continuation.resume(returning: (127, ""))
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
