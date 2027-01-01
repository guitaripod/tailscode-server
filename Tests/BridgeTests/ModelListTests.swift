import Foundation
import Testing

@testable import tailscode_server

/// An Oh My Pi whose own model list names one model its sessions never offer, as the real one does.
@Suite struct ModelListTests {
    @Test func aListThatNeverMatchesIsTheReasonForOneProofAndHoldsNobodyUp() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let agentsDirectory = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake-acp-agent.py").path
        let asked = root.appendingPathComponent("asked")
        let proved = root.appendingPathComponent("proved")
        let program = root.appendingPathComponent("omp")
        try """
            #!/bin/sh
            if [ "$1" = models ]; then
              echo asked >> '\(asked.path)'
              sleep 1
              echo '{"models":[{"selector":"fast","contextWindow":1000},{"selector":"never-offered"}]}'
              exit 0
            fi
            echo proved >> '\(proved.path)'
            exec python3 '\(fixture)'
            """.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        var ledger = AgentLedger()
        ledger.added = [AgentRecipes.ohMyPi]
        ledger.custom[AgentRecipes.ohMyPi] = AgentLedger.CustomAgent(
            name: "Oh My Pi", command: program.path, args: ["acp"])
        ledger.write(to: agentsDirectory.appendingPathComponent("state.json"))
        let agents = AgentService(
            home: root.path, stateDirectory: root, fetchRegistry: { nil }, fetchRelease: { _ in nil })
        _ = try await agents.check(AgentRecipes.ohMyPi)
        #expect(lines(asked) == 1 && lines(proved) == 1)

        let began = ContinuousClock.now
        for _ in 0..<5 { #expect(await agents.modelRows().isEmpty == false) }
        #expect(ContinuousClock.now - began < .milliseconds(900))

        try await wait { lines(proved) == 2 && lines(asked) == 3 }
        for _ in 0..<5 { _ = await agents.modelRows() }
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(lines(asked) == 3 && lines(proved) == 2)
    }

    private func lines(_ file: URL) -> Int {
        (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }
}
