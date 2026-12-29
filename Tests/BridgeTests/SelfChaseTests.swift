import Foundation
import Testing

@testable import tailscode_server

@Suite("A wait that only finds itself")
struct SelfChaseTests {
    @Test("The pattern of the wait that held a chat open is read back exactly")
    func readsTheObservedWait() {
        let command = """
            cd /mnt/nvme8tb/Games/deck-build; scp -q AlbaRecomp/AlbaRecomp deck@steamdeck:Games/ && \
            echo alba ok; while pgrep -f 'WhiteRecompLauncher_linux --build' >/dev/null; do sleep 10; \
            done; ls -la WhiteRecomp/WhiteRecomp
            """
        #expect(SelfChase.patterns(in: command) == ["WhiteRecompLauncher_linux --build"])
    }

    @Test(
        "Every way of asking pgrep for a full match gives its pattern",
        arguments: [
            ("while pgrep -f \"Alba Launcher\" >/dev/null; do sleep 1; done", ["Alba Launcher"]),
            ("until ! pgrep -af build-thing; do sleep 5; done", ["build-thing"]),
            ("while pgrep --full -l 'my server'; do sleep 1; done", ["my server"]),
            ("while pgrep -u marcus -f worker; do sleep 1; done", ["worker"]),
            ("while pgrep -fu marcus worker; do sleep 1; done", ["worker"]),
            ("while pgrep -f -- -dash-start; do sleep 1; done", ["-dash-start"]),
            ("while /usr/bin/pgrep -f job\\ one; do sleep 1; done", ["job one"]),
            ("while pgrep -f a && pgrep -f b; do sleep 1; done", ["a", "b"]),
            ("x=$(pgrep -f llama-server)", ["llama-server"]),
        ])
    func readsFullMatchPatterns(command: String, expected: [String]) {
        #expect(SelfChase.patterns(in: command) == expected)
    }

    @Test(
        "A pgrep that does not match whole command lines gives no pattern",
        arguments: [
            "while pgrep -x llama-server; do sleep 1; done",
            "pgrep llama",
            "ps aux | grep pgrep",
            "echo done",
            "while pgrep -u marcus worker; do sleep 1; done",
        ])
    func ignoresNameMatches(command: String) {
        #expect(SelfChase.patterns(in: command) == [])
    }

    @Test(
        "A pattern the shell fills in while running is never judged",
        arguments: [
            "while pgrep -f \"$name\"; do sleep 1; done",
            "while pgrep -f $(cat pidname); do sleep 1; done",
            "while pgrep -f \"build-`date`\"; do sleep 1; done",
        ])
    func refusesDynamicPatterns(command: String) {
        #expect(SelfChase.patterns(in: command) == nil)
    }

    @Test("A single-quoted dollar is text, not a variable")
    func singleQuotedDollarIsStatic() {
        #expect(SelfChase.patterns(in: "while pgrep -f 'cost $5'; do sleep 1; done") == ["cost $5"])
    }

    @Test("The example shown to the model brackets the first letter, and leaves a bracket alone")
    func bracketsTheFirstLetter() {
        #expect(SelfChase.bracketed("WhiteRecompLauncher_linux --build") == "[W]hiteRecompLauncher_linux --build")
        #expect(SelfChase.bracketed("--build x") == "--[b]uild x")
        #expect(SelfChase.bracketed("[l]lama-server") == "[l]lama-server")
        #expect(SelfChase.bracketed("\\.hidden") == "\\.[h]idden")
    }

    @Test("Words keep their quotes' contents together and end at a command's edge")
    func splitsLikeAShell() {
        let words = ShellWords.split("a 'b c' \"d $e\" f\\ g;h|i")
        #expect(words.map(\.text) == ["a", "b c", "d $e", "f g", ";", "h", "|", "i"])
        #expect(words.map(\.dynamic) == [false, false, true, false, false, false, false, false])
        #expect(words.filter(\.isBreak).map(\.text) == [";", "|"])
    }

    @Test("A wait on a real process elsewhere is no chase, and one on only itself is", .enabled(if: TestMachine.pgrepFindsItsOwnShell))
    func judgesAgainstTheMachine() async throws {
        let tag = "selfchase-\(UUID().uuidString.prefix(8))"
        let loop = try launch("while pgrep -f \(tag) >/dev/null; do sleep 0.2; done")
        defer { end(loop) }
        try await Task.sleep(for: .milliseconds(300))
        let tree = { Set([loop.processIdentifier]).union(ProcessProbe.descendants(of: loop.processIdentifier)) }
        let command = "while pgrep -f \(tag) >/dev/null; do sleep 0.2; done"
        #expect(SelfChase.chasedPattern(in: command, tree: tree) == tag)

        let real = try launch("sleep 30; echo \(tag)")
        defer { end(real) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(SelfChase.chasedPattern(in: command, tree: tree) == nil)
    }

    @Test("A tree that is doing more than waiting is never judged")
    func busyTreeIsNoChase() async throws {
        let tag = "selfchase-\(UUID().uuidString.prefix(8))"
        let command = "tail -f /dev/null; while pgrep -f \(tag); do sleep 1; done"
        let shell = try launch(command)
        defer { end(shell) }
        try await Task.sleep(for: .milliseconds(300))
        let tree = { Set([shell.processIdentifier]).union(ProcessProbe.descendants(of: shell.processIdentifier)) }
        #expect(SelfChase.chasedPattern(in: command, tree: tree) == nil)
    }

    private func launch(_ command: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.runAllowingBusyExecutable()
        return process
    }

    /// Kills the shell and its children and waits for it by looking, since `waitUntilExit` on a
    /// Mac can miss the exit from a task's thread and hang the whole run.
    private func end(_ process: Process) {
        let pids = [process.processIdentifier] + ProcessProbe.descendants(of: process.processIdentifier)
        for pid in pids.reversed() { kill(pid, SIGKILL) }
        while process.isRunning { usleep(5_000) }
    }
}
