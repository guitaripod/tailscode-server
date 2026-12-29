import Foundation
import SetupKit
import Testing

@testable import tailscode_server

/// A machine whose programs answer what a test says they do.
private final class ScriptedMachine: @unchecked Sendable {
    private let lock = NSLock()
    private var active: Set<String> = []
    private var calls: [[String]] = []
    var card: String? = "NVIDIA GeForce RTX 4090, 24564\n"
    var tailnet = "100.64.0.1\n"
    var startWorks = true
    var isCardOnBus = false

    func run(_ program: String, _ arguments: [String]) -> (status: Int32, output: String) {
        lock.withLock {
            calls.append([program] + arguments)
            switch program {
            case "nvidia-smi": return card.map { (0, $0) } ?? (127, "")
            case "tailscale": return tailnet.isEmpty ? (1, "") : (0, tailnet)
            case "du": return (0, "1000000000\t/x\n")
            case "systemd-run":
                guard startWorks else { return (1, "") }
                active.insert("test-pictures-install.service")
                return (0, "")
            case "systemctl":
                let unit = arguments.last ?? ""
                if arguments.contains("is-active") { return active.contains(unit) ? (0, "active\n") : (3, "inactive\n") }
                if arguments.contains("stop") { active.remove(unit) }
                return (0, "")
            default: return (127, "")
            }
        }
    }

    func set(_ unit: String, active on: Bool) {
        lock.withLock { if on { active.insert(unit) } else { active.remove(unit) } }
    }

    func called(_ program: String) -> [String]? { lock.withLock { calls.last { $0.first == program } } }
}

/// Setting a machine up to make pictures from a phone: what it says before, while and after, with the
/// service manager, the card and the disk played by a script.
@Suite struct PictureSetupTests {
    private let machine = ScriptedMachine()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("pictures-\(UUID().uuidString)")

    private func setup(free: Int64 = 900_000_000_000) -> PictureSetup {
        PictureSetup(
            place: PictureSetup.Place(root: root, port: 47_188, unit: "test-pictures"), tailscale: "tailscale",
            run: { [machine] in machine.run($0, $1) }, free: { _ in free }, holdsCard: { [machine] in machine.isCardOnBus })
    }

    private func write(_ word: String, _ name: String) throws {
        try Data("\(word)\n".utf8).write(to: root.appendingPathComponent(name))
    }

    @Test func theCardWithTheMostMemoryIsTheOne() {
        let card = PictureMachine.card(in: "NVIDIA T400, 2048\nNVIDIA RTX 4090, 24564\nnonsense\n")
        #expect(card?.name == "NVIDIA RTX 4090")
        #expect(card?.memoryMB == 24_564)
        #expect(PictureMachine.card(in: "NVIDIA-SMI has failed") == nil)
    }

    @Test func aCardOnTheBusIsSeenWithNoDriver() throws {
        let bus = root.appendingPathComponent("bus")
        defer { try? FileManager.default.removeItem(at: root) }
        func device(_ name: String, vendor: String, kind: String) throws {
            let folder = bus.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("\(vendor)\n".utf8).write(to: folder.appendingPathComponent("vendor"))
            try Data("\(kind)\n".utf8).write(to: folder.appendingPathComponent("class"))
        }
        #expect(!PictureMachine.hasNvidiaCard(on: bus))
        try device("0000:00:02.0", vendor: "0x8086", kind: "0x030000")
        try device("0000:01:00.1", vendor: "0x10de", kind: "0x040300")
        #expect(!PictureMachine.hasNvidiaCard(on: bus), "the sound part of a card is not a card")
        try device("0000:01:00.0", vendor: "0x10de", kind: "0x030000")
        #expect(PictureMachine.hasNvidiaCard(on: bus))
    }

    @Test func theSystemIsNamedByWhatItIsMadeFrom() {
        #expect(PictureMachine.system(in: "NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\n") == "ubuntu")
        #expect(PictureMachine.system(in: "ID=linuxmint\nID_LIKE=\"ubuntu debian\"\n") == "ubuntu")
        #expect(PictureMachine.system(in: "ID=arch\n") == "arch")
        #expect(PictureMachine.system(in: "") == nil)
    }

    #if os(Linux) && arch(x86_64)
        @Test func aMachineThatCanOffersOneFix() async {
            let report = await setup().report()
            #expect(report.capability == "media")
            #expect(report.available)
            #expect(!report.ready)
            #expect(report.checks.count == 1)
            #expect(report.checks[0].facts["card"] == "NVIDIA GeForce RTX 4090")
            #expect(report.checks[0].state == .todo)
            #expect(report.checks[0].fix?.id == "media.install")
            #expect(report.checks[0].fix?.kind == .job)
        }

        @Test func aFullDiskIsSaidBeforeAnythingIsFetched() async {
            let setup = setup(free: 5_000_000_000)
            let check = await setup.report().checks[0]
            #expect(check.state == .blocked)
            #expect(check.facts["reason"] == "noDisk")
            #expect(check.fix == nil)
            #expect(await setup.start() == nil)
            #expect(!FileManager.default.fileExists(atPath: root.path))
        }

        @Test func eachObstacleIsNamed() async {
            func reason(_ change: (ScriptedMachine) -> Void) async -> String? {
                let other = ScriptedMachine()
                change(other)
                let setup = PictureSetup(
                    place: PictureSetup.Place(root: root, port: 47_188, unit: "test-pictures"),
                    tailscale: "tailscale", run: { other.run($0, $1) }, holdsCard: { other.isCardOnBus })
                let report = await setup.report()
                #expect(!report.available)
                return report.checks.first?.facts["reason"]
            }
            #expect(await reason { $0.card = nil } == "card")
            #expect(await reason { ($0.card, $0.isCardOnBus) = (nil, true) } == "driver")
            #expect(await reason { $0.card = "NVIDIA T400, 2048\n" } == "smallCard")
            #expect(await reason { $0.tailnet = "" } == "tailnet")
        }

        @Test func anInstallIsFollowedAndEndsReady() async throws {
            let setup = setup()
            let job = try #require(await setup.start())
            #expect(job.state == .running)
            #expect(job.id.hasPrefix("pictures-"))
            #expect(machine.called("systemd-run")?.contains("PICTURES_PORT=47188") == true)
            let script = try String(contentsOf: root.appendingPathComponent("install.sh"), encoding: .utf8)
            #expect(script.hasPrefix("#!/usr/bin/env bash"))

            try write("download", "step")
            let running = try #require(await setup.job())
            #expect(running.step == "download")
            #expect(running.bytesDone == 1_000_000_000)
            #expect(running.bytesTotal == PictureSetup.totalBytes)
            #expect(await setup.start()?.id == job.id)
            let report = await setup.report()
            #expect(report.checks[0].state == .working)
            #expect(report.job?.id == job.id)

            try write("1", "installed")
            machine.set("test-pictures-install.service", active: false)
            machine.set("test-pictures.service", active: true)
            #expect(await setup.job()?.state == .succeeded)
            #expect(await setup.report().ready)
            await setup.cancel()
            #expect(FileManager.default.fileExists(atPath: root.path))
        }

        @Test func oneThatStoppedSaysWhyAndCanBeTakenUp() async throws {
            let setup = setup()
            let job = try #require(await setup.start())
            machine.set("test-pictures-install.service", active: false)
            #expect(await setup.job()?.failure == "interrupted")
            try write("noDisk", "failure")
            #expect(await setup.job()?.failure == "noDisk")
            let check = await setup.report().checks[0]
            #expect(check.facts["lastFailure"] == "noDisk")
            #expect(check.facts["lastJob"] == job.id)
            let again = await setup.start()
            #expect(again?.state == .running)
            #expect(again?.failure == nil)
        }

        @Test func stoppingTakesAwayWhatWasFetched() async throws {
            let setup = setup()
            _ = await setup.start()
            #expect(FileManager.default.fileExists(atPath: root.path))
            await setup.cancel()
            #expect(!FileManager.default.fileExists(atPath: root.path))
            #expect(await setup.job() == nil)
            #expect(await setup.report().checks[0].facts["lastFailure"] == nil)
        }

        @Test func aServiceManagerThatRefusesIsAFailure() async throws {
            machine.startWorks = false
            let job = try #require(await setup().start())
            #expect(job.state == .failed)
            #expect(job.failure == "service")
        }

        /// A picture takes a quarter of a minute and the renderer is asked once a minute, so its line is
        /// always empty when it is looked at. It used to keep fifteen gigabytes for good after one.
        @Test func aPictureBetweenTwoLooksIsStillLetGoOf() throws {
            let script = String(decoding: PackageResources.pictures_install_sh, as: UTF8.self)
            let from = try #require(script.range(of: "let_go() {"))
            let to = try #require(script.range(of: "let_go &"))
            let watcher = script[from.lowerBound..<to.lowerBound]
                .replacingOccurrences(of: "\\$", with: "$").replacingOccurrences(of: "\\\\", with: "\\")
            let minutes = """
                T=0; PORT=1
                sleep() { T=$((T + 1)); [ "$T" -le 40 ]; }
                curl() {
                  case "$*" in
                    *history*) if [ "$T" -ge 3 ]; then echo two; else echo one; fi ;;
                    *queue*) echo '{"queue_running": [], "queue_pending": []}' ;;
                    *free*) echo "$T" >&3 ;;
                  esac
                }

                """
            let shell = Process()
            let said = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/bash")
            shell.arguments = ["-c", "exec 3>&1\n" + minutes + watcher + "let_go"]
            shell.standardOutput = said
            try shell.run()
            let output = String(decoding: said.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            shell.waitUntilExit()
            #expect(output == "13\n")
        }
    #endif
}
