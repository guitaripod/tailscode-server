import Foundation
import Testing

@testable import tailscode_server

/// Which cores are fast and which efficient is read from sysfs, and leaving the fast ones to the
/// person moves this server and everything it already started, and only that, onto the others.
@Suite struct MachineCoresTests {
    private func sysfs(online: String, core: String? = nil, atom: String? = nil, capacities: [Int: Int] = [:], siblings: [Int: String] = [:]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cores-\(UUID().uuidString)").path
        func write(_ path: String, _ text: String) throws {
            let url = URL(fileURLWithPath: root + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        try write("/devices/system/cpu/online", online)
        if let core { try write("/devices/cpu_core/cpus", core) }
        if let atom { try write("/devices/cpu_atom/cpus", atom) }
        for (id, capacity) in capacities { try write("/devices/system/cpu/cpu\(id)/cpu_capacity", String(capacity)) }
        for (id, list) in siblings { try write("/devices/system/cpu/cpu\(id)/topology/thread_siblings_list", list) }
        return root
    }

    @Test func readsKernelCPULists() {
        #expect(CoreTopology.cpuList("0-3,8,10-11\n") == [0, 1, 2, 3, 8, 10, 11])
        #expect(CoreTopology.cpuList("") == [])
        #expect(CoreTopology.cpuList("5-2") == [])
    }

    @Test func anIntelHybridPartNamesItsAtomCoresEfficient() throws {
        let root = try sysfs(
            online: "0-5", core: "0-3", atom: "4-5",
            siblings: [0: "0-1", 1: "0-1", 2: "2-3", 3: "2-3", 4: "4", 5: "5"])
        let cpus = CoreTopology.read(sysfs: root)
        #expect(cpus.map(\.kind) == ["fast", "fast", "fast", "fast", "efficient", "efficient"])
        #expect(cpus.map(\.core) == [0, 0, 2, 2, 4, 5])
    }

    @Test func anArmPartIsSplitByCapacity() throws {
        let root = try sysfs(online: "0-3", capacities: [0: 446, 1: 446, 2: 1024, 3: 1024])
        #expect(CoreTopology.read(sysfs: root).map(\.kind) == ["efficient", "efficient", "fast", "fast"])
    }

    @Test func oneKindOfCoreHasNothingToYield() async throws {
        let root = try sysfs(online: "0-3", capacities: [0: 1024, 1: 1024, 2: 1024, 3: 1024])
        #expect(CoreTopology.read(sysfs: root).allSatisfy { $0.kind == "fast" })
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let service = CoreService(file: file, sysfs: root)
        #expect(await service.status().canYield == false)
        #expect(await service.setYield(true).yielding == false)
    }

    /// A hybrid processor made of the processors this test may run on, half fast and half
    /// efficient, since the service only offers what it is allowed.
    private func hybridWithinReach() throws -> String {
        let allowed = (Affinity.get() ?? [0, 1, 2, 3]).sorted()
        let efficient = Array(allowed.suffix(max(1, allowed.count / 2)))
        let fast = Array(allowed.prefix(allowed.count - efficient.count))
        let list = { (ids: [Int]) in ids.map(String.init).joined(separator: ",") }
        return try sysfs(online: list(allowed), core: list(fast), atom: list(efficient))
    }

    @Test func theAwaySwitchKeepsItsChoiceAndSnapsTheTime() async throws {
        let root = try hybridWithinReach()
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let service = CoreService(file: file, sysfs: root) { [] }
        let before = try #require(await service.status().away)
        #expect(!before.enabled && !before.isAway && before.after == 300 && !before.available)

        let on = try #require(await service.setAway(enabled: true, after: 400).away)
        #expect(on.enabled && on.after == 300 && !on.isAway)
        #expect(try #require(await service.setAway(enabled: nil, after: 5000).away).after == 5400)
        #expect(try #require(await service.setAway(enabled: nil, after: 99_999).away).after == 7200)
        #expect(try #require(await service.setAway(enabled: nil, after: 0).away).after == 60)

        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("\"away\":true") && saved.contains("\"awayAfter\":60"))
        let again = CoreService(file: file, sysfs: root) { [] }
        #expect(
            await again.status().away
                == MachineCores.Away(
                    available: false, enabled: true, after: 60, isAway: false, onLock: true, holds: true,
                    canIgnoreHolds: false))
    }

    @Test func theLockAndWakeHoldChoicesAreKept() async throws {
        let root = try hybridWithinReach()
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let service = CoreService(file: file, sysfs: root) { [] }
        let changed = try #require(await service.setAway(enabled: nil, after: nil, onLock: false, holds: false).away)
        #expect(changed.onLock == false && changed.holds == false && !changed.enabled && changed.after == 300)
        let again = try #require(await CoreService(file: file, sysfs: root) { [] }.status().away)
        #expect(again.onLock == false && again.holds == false)
    }

    @Test func lendingGivesAgentsTheLastFastCoresAndNeverTheFirst() async throws {
        let allowed = (Affinity.get() ?? [0, 1, 2, 3]).sorted()
        guard allowed.count >= 4 else { return }
        let root = try hybridWithinReach()
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let service = CoreService(file: file, sysfs: root) { [] }
        let efficient = Array(allowed.suffix(max(1, allowed.count / 2)))
        let fast = Array(allowed.prefix(allowed.count - efficient.count))

        let on = await service.setYield(true, lend: 1)
        #expect(on.lend == 1 && on.fastCores == fast.count)
        #expect(on.agents == (efficient + [fast.last!]).sorted())

        let most = await service.setYield(nil, lend: 99)
        #expect(most.lend == fast.count - 1)
        #expect(!most.agents.contains(fast[0]))

        let none = await service.setYield(nil, lend: -3)
        #expect(none.lend == 0 && none.agents == efficient)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"lend\":0"))

        let off = await service.setYield(false)
        #expect(off.agents == allowed && off.lend == 0)
    }

    /// The game a test says is running, which the test starts and ends by hand.
    private final class FakeSteam: @unchecked Sendable {
        private let lock = NSLock()
        private var current: RunningGame?
        var game: RunningGame? {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    @Test func gameModeKeepsAgentsOnTheEfficientCoresWhileAGameRuns() async throws {
        let allowed = (Affinity.get() ?? [0, 1, 2, 3]).sorted()
        guard allowed.count >= 4 else { return }
        let root = try hybridWithinReach()
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let steam = FakeSteam()
        let service = CoreService(
            file: file, sysfs: root, members: { [] }, findGame: { steam.game },
            gameStillRunning: { game in steam.game?.pid == game.pid })
        let efficient = Array(allowed.suffix(max(1, allowed.count / 2)))
        let fast = Array(allowed.prefix(allowed.count - efficient.count))

        let idle = await service.setYield(true, lend: 1)
        #expect(idle.game == MachineCores.Game(enabled: true, playing: false))
        #expect(idle.agents == (efficient + [fast.last!]).sorted())

        steam.game = RunningGame(pid: 4242, appID: "1091500", title: "Cyberpunk 2077", since: Date())
        await service.checkGame()
        let playing = await service.status()
        #expect(playing.game?.playing == true && playing.game?.title == "Cyberpunk 2077")
        #expect(playing.agents == efficient)

        _ = await service.setAway(enabled: true, after: 60)
        #expect(await service.status().agents == efficient)

        steam.game = nil
        await service.checkGame()
        let ended = await service.status()
        #expect(ended.game?.playing == false && ended.game?.title == nil)
        #expect(ended.agents == (efficient + [fast.last!]).sorted())

        _ = await service.setYield(false)
        steam.game = RunningGame(pid: 7, appID: nil, title: nil, since: Date())
        await service.checkGame()
        #expect(await service.status().agents == efficient)

        let off = await service.setGame(false)
        #expect(off.game == MachineCores.Game(enabled: false, playing: false) && off.agents == allowed)
        await service.checkGame()
        #expect(await service.status().agents == allowed)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"game\":false"))

        let again = CoreService(file: file, sysfs: root, members: { [] }, findGame: { steam.game })
        #expect(await again.status().game?.enabled == false)
        #expect(await again.setGame(true).agents == efficient)
    }

    @Test func steamsReaperIsTheGameAndAShellMentioningItIsNot() throws {
        let reaper = [
            "/home/u/.local/share/Steam/steamrt64/reaper", "SteamLaunch", "AppId=2856804401", "--",
            "/mnt/Games/AlbaRecomp/AlbaRecomp",
        ]
        #expect(SteamGames.isLaunch(reaper))
        #expect(SteamGames.appID(in: reaper) == "2856804401")
        #expect(!SteamGames.isLaunch(["/bin/sh", "-c", "steam-launch-wrapper -- reaper SteamLaunch AppId=1 -- game"]))
        #expect(SteamGames.title(appID: "2856804401", args: reaper, roots: []) == "AlbaRecomp")

        let proton = [
            "reaper", "SteamLaunch", "AppId=99", "--", "/steam/steam-launch-wrapper", "--", "/proton/proton",
            "waitforexitandrun", "/games/Elden Ring/eldenring.exe", "-windowed",
        ]
        #expect(SteamGames.title(appID: "99", args: proton, roots: []) == "eldenring")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("steam-\(UUID().uuidString)").path
        let library = root + "/library"
        try FileManager.default.createDirectory(atPath: root + "/steamapps", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: library + "/steamapps", withIntermediateDirectories: true)
        try "\"libraryfolders\"\n{\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"\(library)\"\n\t}\n}\n"
            .write(toFile: root + "/steamapps/libraryfolders.vdf", atomically: true, encoding: .utf8)
        try "\"AppState\"\n{\n\t\"appid\"\t\t\"99\"\n\t\"name\"\t\t\"ELDEN RING\"\n}\n"
            .write(toFile: library + "/steamapps/appmanifest_99.acf", atomically: true, encoding: .utf8)
        #expect(SteamGames.title(appID: "99", args: proton, roots: [root]) == "ELDEN RING")
        let mine = try #require(SteamGames.started(getpid()))
        #expect(mine <= Date() && mine > Date().addingTimeInterval(-3600))
    }

    @Test func aProcessorOfOneKindOffersNoAwaySwitch() async throws {
        let root = try sysfs(online: "0-3")
        let service = CoreService(file: URL(fileURLWithPath: root).appendingPathComponent("cores.json"), sysfs: root) { [] }
        #expect(await service.status().away == nil)
        #expect(await service.setAway(enabled: true, after: 60).away == nil)
    }

    #if os(Linux)
        /// A child started before the switch is moved to the efficient cores, and moved back after.
        @Test func yieldingMovesWorkAlreadyRunningAndGivesItBack() async throws {
            let allowed = try #require(Affinity.get()).sorted()
            guard allowed.count >= 2 else { return }
            let efficient = Array(allowed.suffix(allowed.count / 2))
            let fast = Array(allowed.prefix(allowed.count - efficient.count))
            let list = { (ids: [Int]) in ids.map(String.init).joined(separator: ",") }
            let root = try sysfs(online: list(allowed), core: list(fast), atom: list(efficient))
            let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            try child.run()
            defer { child.terminate() }
            let pid = child.processIdentifier
            let service = CoreService(file: file, sysfs: root) { [pid] }

            let on = await service.setYield(true)
            #expect(on.yielding)
            #expect(on.agents == efficient)
            #expect(Affinity.get(child.processIdentifier) == Set(efficient))

            let off = await service.setYield(false)
            #expect(!off.yielding)
            #expect(Affinity.get(child.processIdentifier) == Set(allowed))
            let saved = try String(contentsOf: file, encoding: .utf8)
            #expect(saved.contains("\"yield\":false"))
        }

        @Test func theProbeScoresEveryCoreAgainstTheFastest() async throws {
            let allowed = try #require(Affinity.get()).sorted()
            let scores = await CoreProbe.run(Array(allowed.prefix(2)))
            #expect(scores.map(\.id) == Array(allowed.prefix(2)))
            #expect(scores.map(\.score).max() == 1)
            #expect(scores.allSatisfy { $0.score > 0 && $0.score <= 1 })
            #expect(Affinity.get() == Set(allowed))
        }
    #endif
}
