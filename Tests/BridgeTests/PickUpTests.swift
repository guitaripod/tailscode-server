import Foundation
import Testing

@testable import tailscode_server

@Suite("When a chat that waits for memory goes on")
struct PickUpJudgeTests {
    static let gigabyte: UInt64 = 1 << 30

    static func chat(_ id: String, waited: TimeInterval, gigabytes: UInt64 = 8, endings: Int = 1) -> WaitingWork {
        WaitingWork(id: id, waited: waited, bytes: gigabytes * gigabyte, endings: endings)
    }

    @Test("Not before the machine has been quiet for a minute, and a stall starts the minute again")
    func waitsForQuiet() {
        var judge = PickUpJudge()
        let waiting = [Self.chat("a", waited: 100)]
        #expect(judge.next(waiting, stall: 0, room: 20 * Self.gigabyte, at: 0) == nil)
        #expect(judge.next(waiting, stall: 0, room: 20 * Self.gigabyte, at: 59) == nil)
        #expect(judge.next(waiting, stall: 30, room: 20 * Self.gigabyte, at: 60) == nil)
        #expect(judge.next(waiting, stall: 0, room: 20 * Self.gigabyte, at: 65) == nil)
        #expect(judge.next(waiting, stall: 0, room: 20 * Self.gigabyte, at: 124) == nil)
        #expect(judge.next(waiting, stall: 0, room: 20 * Self.gigabyte, at: 125) == "a")
    }

    @Test("One at a time, the one that has waited longest first, with a rest between")
    func oneAtATime() {
        var judge = PickUpJudge()
        let waiting = [Self.chat("late", waited: 90), Self.chat("early", waited: 400)]
        _ = judge.next(waiting, stall: 0, room: 40 * Self.gigabyte, at: 0)
        #expect(judge.next(waiting, stall: 0, room: 40 * Self.gigabyte, at: 60) == "early")
        #expect(judge.next([waiting[0]], stall: 0, room: 40 * Self.gigabyte, at: 65) == nil)
        #expect(judge.next([waiting[0]], stall: 0, room: 40 * Self.gigabyte, at: 179) == nil)
        #expect(judge.next([waiting[0]], stall: 0, room: 40 * Self.gigabyte, at: 180) == "late")
    }

    @Test("A chat that does not fit lets a smaller one past, and is asked for less room the longer it waits")
    func fits() {
        var judge = PickUpJudge()
        let big = Self.chat("big", waited: 300, gigabytes: 30)
        let small = Self.chat("small", waited: 100, gigabytes: 2)
        _ = judge.next([big, small], stall: 0, room: 4 * Self.gigabyte, at: 0)
        #expect(judge.next([big, small], stall: 0, room: 4 * Self.gigabyte, at: 60) == "small")
        #expect(PickUpJudge.room(for: Self.chat("big", waited: 599, gigabytes: 30)) == 30 * Self.gigabyte)
        #expect(PickUpJudge.room(for: Self.chat("big", waited: 600, gigabytes: 30)) == 15 * Self.gigabyte)
        #expect(PickUpJudge.room(for: Self.chat("big", waited: 1_800, gigabytes: 30)) == 0)
    }

    @Test("A chat that held more than there will ever be room for goes on as soon as half of it all is free")
    func neverAsksForMoreThanCanBeFree() {
        let big = Self.chat("big", waited: 100, gigabytes: 60)
        #expect(PickUpJudge.room(for: big, most: 48 * Self.gigabyte) == 24 * Self.gigabyte)
        var judge = PickUpJudge()
        _ = judge.next([big], stall: 0, room: 30 * Self.gigabyte, most: 48 * Self.gigabyte, at: 0)
        #expect(judge.next([big], stall: 0, room: 30 * Self.gigabyte, most: 48 * Self.gigabyte, at: 60) == "big")
        #expect(MemoryRoom.total("MemTotal: 64 kB\nMemAvailable: 1 kB\n") == 64 * 1024)
    }

    @Test("One that was ended again right away waits longer each time")
    func waitsLongerAfterEachEnding() {
        var judge = PickUpJudge()
        _ = judge.next([], stall: 0, room: 0, at: 0)
        let again = Self.chat("a", waited: 299, gigabytes: 1, endings: 2)
        #expect(judge.next([again], stall: 0, room: 9 * Self.gigabyte, at: 100) == nil)
        #expect(
            judge.next([Self.chat("a", waited: 300, gigabytes: 1, endings: 2)], stall: 0, room: 9 * Self.gigabyte, at: 101)
                == "a")
        #expect(PickUpJudge.delay(afterEndings: 3) == 900)
    }

    @Test("How long the machine has to be quiet is set in one place, and nought leaves it to the person")
    func environment() {
        #expect(PickUpJudge.quiet(environment: [:]) == 60)
        #expect(PickUpJudge.quiet(environment: ["BRIDGE_PICK_UP": "5"]) == 5)
        #expect(PickUpJudge.quiet(environment: ["BRIDGE_PICK_UP": "0"]) == 0)
        #expect(PickUpJudge.quiet(environment: ["BRIDGE_PICK_UP": "soon"]) == 60)
    }

    @Test func readsWhatIsFree() {
        #expect(MemoryRoom.available("MemTotal: 64 kB\nMemAvailable:    2048 kB\n") == 2048 * 1024)
        #expect(MemoryRoom.available("MemTotal: 64 kB\n") == nil)
    }
}

@Suite("Knowing why a turn's process went")
struct ReliefMarksTests {
    private func ending(_ label: String, at: Date = Date()) -> ReliefEvent {
        ReliefEvent(
            at: at, kind: "ended", label: label, bytes: 8 << 30, processes: 12, machineStall: 61, workStall: 40)
    }

    @Test("A closing turn is told once, and only of an ending that came during it")
    func claimsOnce() {
        let marks = ReliefMarks()
        let start = Date().addingTimeInterval(-30)
        marks.mark(ending("a"))
        #expect(marks.claim("b", since: start, groups: nil) == nil)
        #expect(marks.claim("a", since: start, groups: nil)?.bytes == 8 << 30)
        #expect(marks.claim("a", since: start, groups: nil) == nil)
        marks.mark(ending("a", at: start.addingTimeInterval(-5)))
        #expect(marks.claim("a", since: start, groups: nil) == nil)
        marks.mark(ending("a"))
        marks.unmark("a")
        #expect(marks.claim("a", since: start, groups: nil) == nil)
    }

    @Test("The kernel's own endings are counted, so none is told twice")
    func countsKernelKills() {
        let marks = ReliefMarks()
        #expect(marks.note(kernelKills: 1, of: "a"))
        #expect(!marks.note(kernelKills: 1, of: "a"))
        #expect(marks.note(kernelKills: 2, of: "a"))
        marks.keepCounts(of: [])
        #expect(marks.note(kernelKills: 1, of: "a"))
    }
}

/// A CLI that holds the turn of a prompt with "hold" in it open until it is killed, writing its pid
/// where the test finds it, and answers every other prompt. `hold` left in place makes it hold the
/// turn it is picked up with too.
private struct HeldClaude {
    let root: URL
    let binary: String

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bridge-pickup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("held-claude")
        let body = """
            #!/bin/sh
            P=/usr/bin/printf
            case "$*" in *--input-format*) ;; *) exit 0;; esac
            while IFS= read -r line; do
              echo "$line" >> "\(root.path)/prompts"
              $P '%s\\n' '{"type":"system","subtype":"init","session_id":"5f0c2a51-7c1e-4b57-9a0d-6d3f9b1e2c44"}'
              case "$line" in
                *"hold this"*)
                  case "$line" in *"part-way through"*) [ -f "\(root.path)/again" ] || {
                    $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"finished it"}}}'
                    $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}'
                    continue
                  } ;; esac
                  $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"Bash"}}}'
                  $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"command\\":\\"swift build\\"}"}}}'
                  $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_stop","index":0}}'
                  echo $$ > "\(root.path)/pid"
                  ;;
                *)
                  $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"answered"}}}'
                  $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}'
                  ;;
              esac
            done
            """
        try writeExecutable(body, to: script)
        binary = script.path
    }

    func store(picksUp: Bool = true) -> SessionStore {
        SessionStore(
            runner: ClaudeRunner(claudePath: binary, workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"),
            projectsDir: root.appendingPathComponent("projects").path, picksUpPending: picksUp)
    }

    /// Asks every later turn to hold too, for a chat that runs out of memory again and again.
    func holdAgain() {
        _ = FileManager.default.createFile(atPath: root.appendingPathComponent("again").path, contents: Data())
    }

    var prompts: String {
        (try? String(contentsOf: root.appendingPathComponent("prompts"), encoding: .utf8)) ?? ""
    }

    /// Waits for the turn to stand open, then ends its process the way the warden does: marked
    /// first, killed after.
    func endForMemory(_ store: SessionStore, _ id: String) async throws {
        let pidFile = root.appendingPathComponent("pid")
        func written() -> Int32? {
            (try? String(contentsOf: pidFile, encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        try await expectSoon("the turn stands open") { written() != nil }
        let pid = try #require(written())
        try FileManager.default.removeItem(at: pidFile)
        let event = Self.ending(id)
        ReliefMarks.shared.mark(event)
        kill(pid, SIGKILL)
        await store.workEnded(event)
        try await expectSoon("the chat is set aside") { await store.interruption(id)?.isResumed == false }
    }

    static func ending(_ id: String) -> ReliefEvent {
        ReliefEvent(
            at: Date(), kind: "ended", label: WorkGroups.leafName(id), bytes: 8 << 30, processes: 12,
            machineStall: 61, workStall: 40)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func expectSoon(
    _ what: Comment, within seconds: Double = 45, _ condition: () async -> Bool
) async throws {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await condition(), what)
}

private func words(_ message: Message?) -> String {
    (message?.parts ?? []).compactMap { if case .text(let text) = $0 { return text } else { return nil } }.joined()
}

@Suite("A chat ended to free memory")
struct PendingChatTests {

    private func paused(_ rig: HeldClaude, picksUp: Bool = true) async throws -> (SessionStore, String) {
        let store = rig.store(picksUp: picksUp)
        let chat = await store.create(CreateRequest(title: "Chat", model: nil, effort: nil))
        _ = await store.send(chat.id, request: SendRequest(text: "hold this build"))
        try await rig.endForMemory(store, chat.id)
        return (store, chat.id)
    }

    @Test("It is pending in the list, not pinned, not failed, and says what happened")
    func isPending() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        let listed = await store.stampingMarks(await store.list())
        let row = try #require(listed.first { $0.id == id })
        #expect(row.pending?.picksUp == true)
        #expect(row.pending?.bytes == 8 << 30)
        #expect(row.pinned == false)
        #expect(row.interrupted == true)
        #expect(row.active != true)
        let record = try #require(await store.interruption(id))
        #expect(record.prompt == "hold this build")
        #expect(record.progress.commands == ["swift build"], "\(record.progress)")
        #expect(words(await store.get(id)?.messages.last).contains("goes on by itself"))
        #expect(await store.lastEnding(id)?.ending == .interrupted)
        #expect(await store.waitingForMemory().map(\.id) == [id])
    }

    @Test("The transcript it was cut off in still reads as a turn, and it is pending all the same until that moves")
    func pendingUnderAFreshTranscript() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        let record = try #require(await store.interruption(id))
        let claudeID = try #require(record.claudeSessionID)
        let cut = await store.list(activeClaudeIDs: [claudeID], transcriptDates: [claudeID: record.detectedAt])
        #expect(cut.first { $0.id == id }?.pending?.picksUp == true)
        #expect(cut.first { $0.id == id }?.active == false)
        let moved = record.detectedAt.addingTimeInterval(60)
        let carriedOn = await store.list(activeClaudeIDs: [claudeID], transcriptDates: [claudeID: moved])
        #expect(carriedOn.first { $0.id == id }?.pending == nil)
        #expect(carriedOn.first { $0.id == id }?.active == true)
    }

    @Test("Picked up, it goes on in the same conversation, is told why it stopped, and is pending no more")
    func goesOn() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        await store.pickUp(id)
        try await expectSoon("the picked up turn ends") { await store.interruption(id) == nil }
        #expect(words(await store.get(id)?.messages.last).contains("finished it"))
        #expect(rig.prompts.contains("did not end by itself"))
        #expect(await store.waitingForMemory().isEmpty)
        #expect(await store.list().first { $0.id == id }?.pending == nil)
    }

    @Test("It survives a restart of the server")
    func survivesARestart() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        await store.flush()
        let again = rig.store()
        #expect(await again.waitingForMemory().map(\.id) == [id])
        #expect(await again.list().first { $0.id == id }?.pending?.picksUp == true)
    }

    @Test("Ended every time it goes on, it is left to the person after the third pick-up, and pinned")
    func givesUp() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        rig.holdAgain()
        let (store, id) = try await paused(rig)
        for round in 1...PickUpJudge.attempts {
            #expect(await store.waitingForMemory().first?.endings == round)
            #expect(await store.resumeInterrupted(id) == .started)
            try await rig.endForMemory(store, id)
        }
        #expect(await store.waitingForMemory().isEmpty)
        let row = try #require(await store.stampingMarks(await store.list()).first { $0.id == id })
        #expect(row.pending?.picksUp == false)
        #expect(row.pinned == true)
        #expect(await store.interruption(id)?.prompt == "hold this build")
        #expect(words(await store.get(id)?.messages.last).contains("does not go on by itself"))
    }

    @Test("A message from the person takes it back, and the model hears of the ending ahead of it")
    func aMessageTakesItBack() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        _ = await store.send(id, request: SendRequest(text: "leave the build, just answer"))
        #expect(await store.interruption(id) == nil)
        #expect(await store.waitingForMemory().isEmpty)
        try await expectSoon("the message is answered") {
            words(await store.get(id)?.messages.last).contains("answered")
        }
        #expect(rig.prompts.contains("did not end by itself"))
    }

    @Test("Carried on in a terminal while it waited, it is let go instead of picked up")
    func carriedOnElsewhere() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        let claudeID = try #require(await store.interruption(id)?.claudeSessionID)
        let project = rig.root.appendingPathComponent("projects/-work", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let line: [String: Any] = [
            "type": "user", "uuid": "u1", "timestamp": BridgeTimestamps.string(Date().addingTimeInterval(5)),
            "message": ["role": "user", "content": "I went on by hand"],
        ]
        let written = try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)
        try written.write(to: project.appendingPathComponent("\(claudeID).jsonl"))
        let index = TranscriptIndex(root: rig.root.appendingPathComponent("projects"))
        await store.attach(index: index)
        await store.pickUp(id)
        #expect(await index.path(for: claudeID) != nil)
        #expect(await store.interruption(id) == nil)
        #expect(await store.waitingForMemory().isEmpty)
        #expect(!rig.prompts.contains("did not end by itself"))
    }

    @Test("Let go, it is an ordinary chat again")
    func letGo() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig)
        _ = await store.dismissInterruption(id)
        #expect(await store.waitingForMemory().isEmpty)
        #expect(await store.list().first { $0.id == id }?.pending == nil)
        #expect(await store.get(id)?.memoryEndings == nil)
    }

    @Test("Where picking up is switched off, it waits for the person from the start")
    func switchedOff() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let (store, id) = try await paused(rig, picksUp: false)
        #expect(await store.waitingForMemory().isEmpty)
        #expect(await store.list().first { $0.id == id }?.pending?.picksUp == false)
    }

    @Test("A turn the person stopped is not set aside, whatever ended its process")
    func aStopIsAStop() async throws {
        let rig = try HeldClaude()
        defer { rig.cleanup() }
        let store = rig.store()
        let chat = await store.create(CreateRequest(title: "Chat", model: nil, effort: nil))
        await store.workEnded(HeldClaude.ending(chat.id))
        #expect(await store.interruption(chat.id) == nil)
        #expect(words(await store.get(chat.id)?.messages.last).contains("had left running"))
    }
}
