import Foundation
import Testing

@testable import tailscode_server

private let currentChangelog = ReleaseWorld.changelog([("1.0.0", ["The first release."])])
private let newerChangelog = ReleaseWorld.changelog([
    ("1.1.0", ["Updates itself from a release."]), ("1.0.0", ["The first release."]),
])

private func scenarioName(_ label: String) -> String { "\(label)-\(UUID().uuidString.prefix(8))" }

private func installedCurrent(_ label: String) -> ReleaseMachine {
    let world = ReleaseWorld.shared
    let scenario = scenarioName(label)
    #expect(world.publish(scenario, version: "1.0.0", changelog: currentChangelog))
    let (machine, ran) = ReleaseMachine.install(from: world.base(scenario))
    #expect(ran.status == 0, "\(ran.output)")
    return machine
}

private func installedAndBehind(_ label: String) -> ReleaseMachine {
    let world = ReleaseWorld.shared
    let scenario = scenarioName(label)
    #expect(world.publish(scenario, version: "1.0.0", changelog: currentChangelog))
    let (machine, ran) = ReleaseMachine.install(from: world.base(scenario))
    #expect(ran.status == 0, "\(ran.output)")
    #expect(world.publish(scenario, version: "1.1.0", changelog: newerChangelog))
    return machine
}

private func quiet(_ service: UpdateService) async {
    await service.attach(quiet: { MachineQuiet(quiet: true, turns: 0, reason: nil) }, settle: {})
}

/// A restart is the one press that loads the build already on disk, so it is refused when nothing is
/// owed unless it is asked for anyway, and an anyway restart waits for quiet like any other restart
/// but never counts as an update taken.
@Suite struct PlainRestartTests {
    @Test func aRestartWithNothingWaitingIsRefusedUnlessAskedAnyway() async throws {
        let installed = installedCurrent("plain-refused")
        let terminations = Counter()
        let service = installed.service(terminations: terminations)
        await quiet(service)

        let (accepted, status) = await service.restart()
        #expect(accepted == false)
        #expect(status.reason?.contains("already running the build") == true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(terminations.count == 0)
    }

    @Test func aRestartAskedAnywayWaitsForQuietAndHandsTheMachineToItsSupervisor() async throws {
        let installed = installedCurrent("plain-anyway")
        let terminations = Counter()
        let service = installed.service(terminations: terminations)
        await quiet(service)

        let (accepted, started) = await service.restart(anyway: true)
        #expect(accepted == true)
        #expect(started.job?.kind == .restart)
        #expect(started.job?.reloadOnly == true)
        #expect([UpdateJob.Step.waitForIdle, .restart, .done].contains(started.job?.step))

        let exited = await eventually { terminations.count > 0 }
        #expect(exited, "the bridge never handed itself to its supervisor")

        let after = await service.status(refreshing: false)
        #expect([UpdateJob.Step.restart, .done].contains(after.job?.step))
        #expect(after.automation?.lastTakenAt == nil)
    }

    @Test func aRestartNowGoesWhileTurnsRunAndOwesThemAPickUp() async throws {
        let installed = installedCurrent("plain-now")
        let terminations = Counter()
        let service = installed.service(terminations: terminations)
        await service.attach(
            quiet: { MachineQuiet(quiet: false, turns: 3, reason: "3 turns are running on that machine.") },
            settle: {})

        let (accepted, started) = await service.restartNow()
        #expect(accepted == true)
        #expect(started.job?.kind == .restart)
        #expect(started.job?.reloadOnly == true)
        #expect(terminations.count == 0, "the answer leaves before the process does")

        let exited = await eventually { terminations.count > 0 }
        #expect(exited, "a restart now waited for a machine that is never idle")
        let chosen = ChosenRestarts.read(stateDirectory: installed.state.path)
        #expect(chosen.count == 1)
        #expect(OwnEndings.owesResume(chosen))
    }

    @Test func aRestartNowEndsARestartThatWasWaitingForQuiet() async throws {
        let installed = installedCurrent("plain-now-waiting")
        let terminations = Counter()
        let service = installed.service(terminations: terminations)
        await service.attach(
            quiet: { MachineQuiet(quiet: false, turns: 1, reason: "A turn is running on that machine.") },
            settle: {})

        let (waiting, held) = await service.restart(anyway: true)
        #expect(waiting == true)
        #expect(held.job?.step == .waitForIdle)
        try await Task.sleep(for: .milliseconds(300))
        #expect(terminations.count == 0)

        let (accepted, _) = await service.restartNow()
        #expect(accepted == true)
        let exited = await eventually { terminations.count > 0 }
        #expect(exited, "the waiting restart was not taken over")
        try await Task.sleep(for: .seconds(6))
        #expect(terminations.count == 1, "the abandoned wait must not restart a second time")
    }

    @Test func aRestartNowIsRefusedWithNothingToBringTheBridgeBack() async throws {
        let installed = installedCurrent("plain-now-manual")
        let terminations = Counter()
        let service = installed.service(manager: "manual", terminations: terminations)
        await quiet(service)

        let (accepted, refused) = await service.restartNow()
        #expect(accepted == false)
        #expect(refused.reason?.contains("would not come back") == true)
        try await Task.sleep(for: .milliseconds(900))
        #expect(terminations.count == 0)
        #expect(ChosenRestarts.read(stateDirectory: installed.state.path).isEmpty)
    }

    @Test func aRestartAskedAnywayIsRefusedWhileAnUpdateIsUnderWay() async throws {
        let installed = installedAndBehind("plain-busy")
        let service = installed.service()
        await quiet(service)

        let (started, _) = await service.start()
        #expect(started)
        let (accepted, refused) = await service.restart(anyway: true)
        #expect(accepted == false)
        #expect(refused.reason?.contains("under way") == true)
    }
}
