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

    @Test(.enabled(if: TestMachine.isLinux)) func theAwaySwitchKeepsItsChoiceAndSnapsTheTime() async throws {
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

    @Test(.enabled(if: TestMachine.isLinux)) func theLockAndWakeHoldChoicesAreKept() async throws {
        let root = try hybridWithinReach()
        let file = URL(fileURLWithPath: root).appendingPathComponent("cores.json")
        let service = CoreService(file: file, sysfs: root) { [] }
        let changed = try #require(await service.setAway(enabled: nil, after: nil, onLock: false, holds: false).away)
        #expect(changed.onLock == false && changed.holds == false && !changed.enabled && changed.after == 300)
        let again = try #require(await CoreService(file: file, sysfs: root) { [] }.status().away)
        #expect(again.onLock == false && again.holds == false)
    }

    @Test(.enabled(if: TestMachine.isLinux)) func lendingGivesAgentsTheLastFastCoresAndNeverTheFirst() async throws {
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

    @Test(.enabled(if: TestMachine.isLinux)) func gameModeKeepsAgentsOnTheEfficientCoresWhileAGameRuns() async throws {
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
    }

    @Test(.enabled(if: TestMachine.isLinux)) func aGameIsAsOldAsItsProcess() throws {
        let mine = try #require(SteamGames.started(getpid()))
        #expect(mine <= Date() && mine > Date().addingTimeInterval(-3600))
    }

    @Test func aProcessorOfOneKindOffersNoAwaySwitch() async throws {
        let root = try sysfs(online: "0-3")
        let service = CoreService(file: URL(fileURLWithPath: root).appendingPathComponent("cores.json"), sysfs: root) { [] }
        #expect(await service.status().away == nil)
        #expect(await service.setAway(enabled: true, after: 60).away == nil)
    }

    @Test func theDesktopNamesItsOwnDisplays() {
        #expect(
            DeskApps.sockets(environment: "XDG_RUNTIME_DIR=/run/user/1000\nWAYLAND_DISPLAY=wayland-1\nDISPLAY=:0.0\n")
                == ["/run/user/1000/wayland-1", "/tmp/.X11-unix/X0", "@/tmp/.X11-unix/X0"])
        #expect(DeskApps.sockets(environment: "WAYLAND_DISPLAY=/tmp/mine\nDISPLAY=elsewhere:0\n") == ["/tmp/mine"])
        #expect(DeskApps.sockets(environment: "WAYLAND_DISPLAY=wayland-0\nDISPLAY=\n").isEmpty)
    }

    /// The compositor's own row names no process when it holds a capability, as KWin does, and a
    /// program on a virtual display is an agent's test rather than something on the screen.
    @Test func aProgramOnTheScreenIsFoundThroughItsSocketsPeer() {
        let table = """
            u_str ESTAB 0 0 /run/user/1000/wayland-1 500 * 501
            u_str ESTAB 0 0 * 501 * 500 users:(("editor",pid=71,fd=5),("editor",pid=72,fd=5))
            u_str ESTAB 0 0 @/tmp/.X11-unix/X0 600 * 601 users:(("Xwayland",pid=9,fd=34))
            u_str ESTAB 0 0 * 601 * 600 users:(("steam",pid=73,fd=8))
            u_str ESTAB 0 0 @/tmp/.X11-unix/X77 700 * 701 users:(("Xvfb",pid=10,fd=3))
            u_str ESTAB 0 0 * 701 * 700 users:(("test-app",pid=74,fd=3))
            u_str ESTAB 0 0 * 801 * 800 users:(("busy",pid=75,fd=3))
            """
        let desk: Set<String> = ["/run/user/1000/wayland-1", "@/tmp/.X11-unix/X0"]
        #expect(DeskApps.clients(in: table, of: desk) == [71, 72, 73])
        #expect(DeskApps.clients(in: "", of: desk).isEmpty)
    }

    @Test func anAppBringsWhatItStartedButNeverThroughTheServer() {
        let tree = Lineage(parents: [2: 1, 3: 2, 4: 3, 5: 2, 6: 5, 7: 1])
        #expect(tree.family(of: [2]) == [2, 3, 4, 5, 6])
        #expect(tree.family(of: [2], excluding: [5]) == [2, 3, 4])
        #expect(tree.family(of: [5], excluding: [5]).isEmpty)
    }

    @Test func onlyAScopeHoldingNothingButAgentsWorkIsFollowed() {
        let base = "/sys/fs/cgroup/user.slice/app.slice"
        let service = "\(base)/tailscode-server.service"
        let groups: [Int32: String] = [
            1: "\(service)/server", 2: "\(service)/work/chat", 3: "\(base)/run-build.scope",
            4: "\(base)/run-shared.scope", 5: "\(base)/app-editor.scope", 6: "\(base)/run-window.scope",
            7: "\(base)/other.service",
        ]
        let inside: [String: [Int32]] = [
            "\(base)/run-build.scope": [3], "\(base)/run-shared.scope": [4, 99], "\(base)/app-editor.scope": [5],
            "\(base)/run-window.scope": [6],
        ]
        let found = StrayScopes.adoptable(
            groups: groups, work: [1, 2, 3, 4, 5, 6, 7], apps: [6], ownRoot: service, members: { inside[$0] ?? [] })
        #expect(found == ["\(base)/run-build.scope"])
        #expect(StrayScopes.unit("\(base)/run-build.scope") == "run-build.scope")
        #expect(
            StrayScopes.adoptable(
                groups: [3: "\(base)/run-build.scope"], work: [3], apps: [], ownRoot: "\(base)/run-build.scope",
                members: { _ in [3] }
            ).isEmpty)
    }

    #if os(Linux)
        private func sleeper(on cpus: Set<Int>? = nil) throws -> Process {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            try child.run()
            if let cpus { #expect(Affinity.set(child.processIdentifier, cpus)) }
            return child
        }

        /// The app and the build were both started by an agent; only the build gives up the fast
        /// cores, and an app that came up later on the agents' cores, or narrowed itself further
        /// there, is given every core at the next look.
        @Test func anAppOnTheScreenKeepsEveryCoreWhileWorkGivesThemUp() async throws {
            let allowed = try #require(Affinity.get())
            guard allowed.count >= 4 else { return }
            let efficient = Set(allowed.sorted().suffix(allowed.count / 2))
            let root = try hybridWithinReach()
            let (app, build) = (try sleeper(), try sleeper())
            let (late, narrowed) = (try sleeper(on: efficient), try sleeper(on: [efficient.min()!]))
            let chosen = try sleeper(on: [allowed.min()!])
            let everyone = [app, build, late, narrowed, chosen]
            defer { everyone.forEach { $0.terminate() } }
            let ids = Set(everyone.map(\.processIdentifier))
            let screen = OnScreen([app.processIdentifier])
            let service = CoreService(
                file: URL(fileURLWithPath: root).appendingPathComponent("cores.json"), sysfs: root,
                members: { ids }, findGame: { nil }, onScreen: { screen.pids })

            _ = await service.setYield(true)
            #expect(Affinity.get(app.processIdentifier) == allowed)
            #expect(Affinity.get(build.processIdentifier) == efficient)
            #expect(Affinity.get(late.processIdentifier) == efficient)

            screen.pids = Set([app, late, narrowed, chosen].map(\.processIdentifier))
            await service.checkApps()
            #expect(Affinity.get(late.processIdentifier) == allowed)
            #expect(Affinity.get(narrowed.processIdentifier) == allowed)
            #expect(Affinity.get(chosen.processIdentifier) == [allowed.min()!])
            #expect(Affinity.get(build.processIdentifier) == efficient)

            _ = await service.setYield(false)
            #expect(Affinity.get(build.processIdentifier) == allowed)
        }

        /// A terminal is on the screen too, and a build the person held to some cores inside it
        /// stays where they put it, even when those are the very cores agents use.
        @Test func aBuildThePersonConfinedInTheirTerminalStaysThere() async throws {
            let allowed = try #require(Affinity.get())
            guard allowed.count >= 4 else { return }
            let efficient = Set(allowed.sorted().suffix(allowed.count / 2))
            let root = try hybridWithinReach()
            let terminal = Process()
            terminal.executableURL = URL(fileURLWithPath: "/bin/sh")
            terminal.arguments = ["-c", "sleep 30 & wait"]
            try terminal.run()
            let id = terminal.processIdentifier
            var build: Int32?
            for _ in 0..<1000 where build == nil {
                try await Task.sleep(for: .milliseconds(20))
                build = Lineage.read().family(of: [id]).first { $0 != id }
            }
            let child = try #require(build)
            defer {
                kill(child, SIGTERM)
                terminal.terminate()
            }
            #expect(Affinity.set(child, efficient))
            let service = CoreService(
                file: URL(fileURLWithPath: root).appendingPathComponent("cores.json"), sysfs: root,
                members: { [] }, findGame: { nil }, onScreen: { [id] })
            _ = await service.setYield(true)
            await service.checkApps()
            #expect(Affinity.get(child) == efficient)

            #expect(Affinity.set(id, efficient))
            await service.checkApps()
            #expect(Affinity.get(id) == allowed)
            #expect(Affinity.get(child) == allowed)
        }

        private final class OnScreen: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Set<Int32>
            init(_ pids: Set<Int32>) { current = pids }
            var pids: Set<Int32> {
                get { lock.withLock { current } }
                set { lock.withLock { current = newValue } }
            }
        }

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
