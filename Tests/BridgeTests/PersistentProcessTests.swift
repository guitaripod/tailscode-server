import Foundation
import Testing

@testable import tailscode_server

/// A stand-in for the long-lived `claude -p --input-format stream-json`: it reads one prompt per
/// line off stdin and answers each with a turn, answers a control request the way the CLI does,
/// starts a turn of its own after a prompt that mentions background work, and holds a "slow"
/// turn open until it is interrupted. One process, many turns — which is the whole point.
private struct StdinClaude {
    let root: URL
    let binary: String
    let invocationLog: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bridge-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        invocationLog = root.appendingPathComponent("invocations.log")
        _ = FileManager.default.createFile(atPath: invocationLog.path, contents: Data())
        let stop = root.appendingPathComponent("stop").path
        let script = root.appendingPathComponent("stdin-claude")
        let body = """
            #!/bin/sh
            P=/usr/bin/printf
            case "$*" in *--input-format*) ;; *) exit 0;; esac
            echo "start $$" >> "\(invocationLog.path)"
            while IFS= read -r line; do
              case "$line" in
                *stop_task*)
                  rid=$(echo "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                  if [ -f "\(root.appendingPathComponent("nostop").path)" ]; then
                    $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"error\\",\\"request_id\\":\\"$rid\\",\\"error\\":\\"stop_task is not supported in this context\\"}}"
                  else
                    pkill -KILL -f "sleep 900; echo \(root.lastPathComponent)" >/dev/null 2>&1
                    pkill -KILL -f "chase-\(root.lastPathComponent)" >/dev/null 2>&1
                    $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\",\\"response\\":{}}}"
                    $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
                  fi
                  ;;
                *apply_flag_settings*)
                  rid=$(echo "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                  echo "$line" | sed -n 's/.*"effortLevel":"\\([^"]*\\)".*/\\1/p' > "\(root.appendingPathComponent("level").path)"
                  $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\"}}"
                  ;;
                *cancel_async_message*)
                  rid=$(echo "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                  rm -f "\(root.appendingPathComponent("carry").path)"
                  touch "\(root.appendingPathComponent("withdrawn").path)"
                  $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\"}}"
                  ;;
                *\\"priority\\":\\"now\\"*)
                  touch "\(root.appendingPathComponent("carry").path)"
                  ;;
                *steps*)
                  rm -f "\(stop)"
                  $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                  $P '%s\\n' '{"type":"assistant","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"tool_use","id":"tu-s1","name":"Bash","input":{"command":"sleep 1"}}]}}'
                  ( sleep 3
                    [ -f "\(stop)" ] && exit 0
                    $P '%s\\n' '{"type":"user","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-s1","content":"slept"}]}}'
                    if [ -f "\(root.appendingPathComponent("carry").path)" ]; then
                      rm -f "\(root.appendingPathComponent("carry").path)"
                      $P '%s\\n' '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":""}'
                      $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' "{\\"type\\":\\"stream_event\\",\\"event\\":{\\"type\\":\\"content_block_delta\\",\\"index\\":0,\\"delta\\":{\\"type\\":\\"text_delta\\",\\"text\\":\\"at $(cat "\(root.appendingPathComponent("level").path)")\\"}}}"
                    else
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"answer"}}}'
                    fi
                    $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                  ;;
                *control_request*)
                  rid=$(echo "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                  touch "\(stop)"
                  $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\"}}"
                  [ -f "\(root.appendingPathComponent("hang").path)" ] || $P '%s\\n' '{"type":"result","subtype":"error_during_execution","is_error":true}'
                  ;;
                *\\"/effort*)
                  $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                  $P '%s\\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"Set effort level"}]}}'
                  $P '%s\\n' '{"type":"result","subtype":"success","is_error":false,"num_turns":0}'
                  ;;
                *mute*)
                  :
                  ;;
                *)
                  $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                  case "$line" in
                    *compacts*)
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"before"}}}'
                      $P '%s\\n' '{"type":"system","subtype":"status","status":"compacting","compact_output_chars":0}'
                      $P '%s\\n' '{"type":"system","subtype":"status","compact_result":"success"}'
                      $P '%s\\n' '{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":900000,"post_tokens":14000}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"after"}}}'
                      touch "\(root.appendingPathComponent("compacted").path)"
                      ( sleep 3; $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                      ;;
                    *busy*)
                      rm -f "\(stop)"
                      touch "\(root.appendingPathComponent("busy").path)"
                      ( while [ ! -f "\(stop)" ]; do sleep 0.02; done
                        sleep 0.3
                        rm -f "\(stop)"
                        $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                        sleep 3
                        [ -f "\(stop)" ] && touch "\(root.appendingPathComponent("obeyed").path)" && exit 0
                        touch "\(root.appendingPathComponent("nagged").path)"
                        $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                        $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"back at it"}}}'
                        $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                      ;;
                    *slow*)
                      rm -f "\(stop)"
                      touch "\(root.appendingPathComponent("slow").path)"
                      ( sleep 3; [ -f "\(stop)" ] || $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                      ;;
                    *hang*)
                      touch "\(root.appendingPathComponent("hang").path)"
                      ;;
                    *)
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"answer"}}}'
                      case "$line" in
                        *carry*)
                          $P '%s\\n' '{"type":"system","subtype":"task_started","task_id":"c1","task_type":"local_bash","description":"sleep 60","is_backgrounded":true}'
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"c1","task_type":"local_bash","description":"sleep 60"}]}'
                          ;;
                        *ambient*)
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"m1","task_type":"local_bash","description":"tail -f log","ambient":true}]}'
                          ;;
                        *hold*)
                          $P '%s\\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu-h1","name":"Bash","input":{"command":"sleep 900; echo \(root.lastPathComponent)","timeout":1000}}]}}'
                          case "$line" in *real*) /bin/sh -c "sleep 900; echo \(root.lastPathComponent)" < /dev/null > /dev/null 2>&1 & ;; esac
                          $P '%s\\n' '{"type":"system","subtype":"task_started","task_id":"h1","tool_use_id":"tu-h1","task_type":"local_bash","description":"sleep 900","is_backgrounded":true}'
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"h1","task_type":"local_bash","description":"sleep 900"}]}'
                          $P '%s\\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-h1","content":"Command running in background with ID: h1. Output is being written to: \(root.appendingPathComponent("h1.output").path). You will be notified when it completes."}]}}'
                          ;;
                        *creep*)
                          $P '%s\\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu-h2","name":"Bash","input":{"command":"sleep 900; echo \(root.lastPathComponent)","description":"Look for the widget","timeout":5000}}]}}'
                          /bin/sh -c "sleep 900; echo \(root.lastPathComponent)" < /dev/null > /dev/null 2>&1 &
                          $P '%s\\n' '{"type":"system","subtype":"task_started","task_id":"h2","tool_use_id":"tu-h2","task_type":"local_bash","description":"Look for the widget","is_backgrounded":false}'
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"h2","task_type":"local_bash","description":"Look for the widget"}]}'
                          $P '%s\\n' '{"type":"system","subtype":"task_updated","task_id":"h2","patch":{"is_backgrounded":true}}'
                          $P '%s\\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-h2","content":"Command did not complete within its 5s timeout and was moved to the background (ID: h2). Output is being written to: \(root.appendingPathComponent("h2.output").path)."}]}}'
                          ;;
                        *chase*)
                          $P '%s\\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu-c2","name":"Bash","input":{"command":"while pgrep -f chase-\(root.lastPathComponent) >/dev/null; do sleep 1; done","timeout":1000}}]}}'
                          case "$line" in *real*) /bin/sh -c "sleep 900; echo chase-\(root.lastPathComponent)" < /dev/null > /dev/null 2>&1 & ;; esac
                          /bin/sh -c "while pgrep -f chase-\(root.lastPathComponent) >/dev/null; do sleep 1; done" < /dev/null > /dev/null 2>&1 &
                          $P '%s\\n' '{"type":"system","subtype":"task_started","task_id":"c2","tool_use_id":"tu-c2","task_type":"local_bash","description":"Wait for the build","is_backgrounded":true}'
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"c2","task_type":"local_bash","description":"Wait for the build"}]}'
                          $P '%s\\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu-c2","content":"Command running in background with ID: c2. Output is being written to: \(root.appendingPathComponent("c2.output").path). You will be notified when it completes."}]}}'
                          ;;
                        *delegate*)
                          $P '%s\\n' '{"type":"system","subtype":"task_started","task_id":"a1","task_type":"local_agent","description":"Explore the repository","is_backgrounded":true}'
                          $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent","description":"Explore the repository"}]}'
                          ;;
                        *settle*)
                          $P '%s\\n' '{"type":"system","subtype":"task_updated","task_id":"h1","patch":{"status":"completed","end_time":1788972349027}}'
                          ;;
                      esac
                      $P '%s\\n' '{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01}'
                      case "$line" in
                        *carry*)
                          ( sleep 0.5
                            $P '%s\\n' '{"type":"system","subtype":"task_notification","task_id":"c1","status":"completed","summary":"slept"}'
                            $P '%s\\n' '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
                            $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                            $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                            $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"it finished"}}}'
                            $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                          ;;
                        *wakes*)
                          ( sleep 0.4
                            rm -f "\(stop)"
                            $P '%s\\n' '{"type":"system","subtype":"task_notification","task_id":"w1","status":"completed","summary":"slept"}'
                            $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                            $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                            touch "\(root.appendingPathComponent("woke").path)"
                            sleep 4
                            [ -f "\(stop)" ] || $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                          ;;
                        *stray*)
                          ( sleep 0.3; $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                          ;;
                        *background*)
                          ( sleep 0.4
                            $P '%s\\n' '{"type":"system","subtype":"task_notification","task_id":"t1","status":"completed","summary":"done"}'
                            $P '%s\\n' '{"type":"system","subtype":"init","session_id":"persist-session"}'
                            $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                            $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"it finished"}}}'
                            $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}' ) &
                          ;;
                      esac
                      ;;
                  esac
                  ;;
              esac
            done
            echo "end $$" >> "\(invocationLog.path)"
            """
        try writeExecutable(body, to: script)
        binary = script.path
    }

    var starts: Int {
        let text = (try? String(contentsOf: invocationLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count { $0.hasPrefix("start") }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func makeStore(
    _ fake: StdinClaude, processTTL: TimeInterval = 1800, processPool: Int = 4,
    abortGrace: TimeInterval = 10, launchTimeout: TimeInterval = 300,
    turnSilenceTTL: TimeInterval = 7200
) -> SessionStore {
    SessionStore(
        runner: ClaudeRunner(
            claudePath: fake.binary, workdir: fake.root.path, permissionMode: "default"),
        defaults: MachineDefaults(
            modelOverride: "sonnet", effortOverride: "medium", home: NSTemporaryDirectory()),
        storeURL: fake.root.appendingPathComponent("sessions.json"),
        projectsDir: fake.root.path, processTTL: processTTL, processPool: processPool,
        abortGrace: abortGrace, launchTimeout: launchTimeout, turnSilenceTTL: turnSilenceTTL)
}

/// Whether a process whose command line carries `needle` is alive on this machine, read the
/// way the bridge reads it — off the process table, not off anything the fake CLI said.
private func shellAlive(_ needle: String) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-f", needle]
    process.standardError = FileHandle.nullDevice
    let launched = try? Spawning.serialized {
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.runAllowingBusyExecutable()
        return pipe
    }
    guard let pipe = launched else { return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let own = String(ProcessInfo.processInfo.processIdentifier)
    return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        .contains { $0.trimmingCharacters(in: .whitespaces) != own }
}

/// Ends every process a chase test started, whatever became of the test.
private func endChase(_ fake: StdinClaude) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    process.arguments = ["-KILL", "-f", "chase-\(fake.root.lastPathComponent)"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.runAllowingBusyExecutable()) != nil else { return }
    process.waitUntilExit()
}

private func waitUntil(
    _ timeout: Duration = .seconds(30), _ condition: @Sendable () async -> Bool
) async {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

private func assistantTexts(_ store: SessionStore, _ id: String) async -> [String] {
    (await store.get(id)?.messages ?? []).filter { $0.role == .assistant }.map { message in
        message.parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }.joined()
    }
}

private func watchStatuses(_ store: SessionStore, _ id: String) async -> (Statuses, Task<Void, Never>) {
    let caster = await store.broadcaster(for: id)
    let (_, events) = caster.subscribe()
    let statuses = Statuses()
    let watcher = Task {
        for await event in events {
            if case .status(let value) = event { await statuses.append(value) }
        }
    }
    return (statuses, watcher)
}

@Suite("One process per conversation")
struct PersistentProcessTests {
    @Test("Two turns run on one process, and the process is still there after them")
    func oneProcessServesTwoTurns() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        _ = await store.send(session.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }

        #expect(fake.starts == 1)
        #expect(await assistantTexts(store, session.id) == ["answer", "answer"])
        #expect(await store.get(session.id)?.claudeSessionID == "persist-session")
    }

    @Test("A read mid-turn holds the whole turn so far: the chunk before a compaction, its seam and the chunk after")
    func midTurnReadHoldsTheSeam() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "compacts"))
        await waitUntil {
            await store.moment(of: session.id)?.messages.last?.parts.contains { part in
                if case .text("after") = part { return true }
                return false
            } == true
        }

        let read = try #require(await store.moment(of: session.id)).messages
        #expect(read.map(\.role) == [.user, .assistant, .system, .assistant])
        #expect(read.filter { message in
            message.parts.contains { part in
                if case .compaction = part { return true }
                return false
            }
        }.count == 1)
        #expect(await store.liveTurnMessage(session.id)?.id == read.last?.id)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.liveTurnMessage(session.id) == nil)
    }

    /// What `GET /sessions/:id` answers takes many steps to put together, and on a busy machine a
    /// prompt is accepted and answered within them.
    @Test("A prompt accepted while its conversation is being read stands above its answer")
    func promptAcceptedMidRead() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let begun = try #require(await store.open(session.id))

        _ = await store.send(session.id, request: SendRequest(text: "compacts"))
        await waitUntil { await store.liveTurnMessage(session.id) != nil }
        let midTurn = try #require(await store.moment(of: session.id)).reading(of: begun, file: nil, whole: true)
        #expect(midTurn.messages.prefix(2).map(\.role) == [.user, .assistant])
        #expect(midTurn.updatedAt > begun.updatedAt)

        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        let ended = try #require(await store.moment(of: session.id)).reading(of: begun, file: nil, whole: true)
        #expect(ended.messages.map(\.role) == [.user, .assistant, .system, .assistant])
        #expect(ended.messages.prefix(2).map(\.id) == midTurn.messages.prefix(2).map(\.id))
    }

    @Test("A prompt accepted while the terminal's own file is being read keeps the name it was published by")
    func promptAcceptedWhileTheFileIsRead() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let begun = try #require(await store.open(session.id))
        let typed = [
            Message(id: "file-u", role: .user, parts: [.text("typed in a terminal")], createdAt: Date()),
            Message(id: "file-a", role: .assistant, parts: [.text("answered there")], createdAt: Date()),
        ]

        let later = Date().addingTimeInterval(60)
        let elsewhere = try #require(await store.moment(of: session.id))
            .reading(of: begun, file: (typed, later), whole: true)
        #expect(elsewhere.messages.map(\.id) == ["file-u", "file-a"])
        #expect(elsewhere.updatedAt == later)

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        let now = try #require(await store.moment(of: session.id))
        let kept = now.messages.map(\.id)
        #expect(kept.count == 2)
        let written = [
            Message(id: "file-u", role: .user, parts: [.text("one")], createdAt: Date()),
            Message(id: "file-a", role: .assistant, parts: [.text("answer")], createdAt: Date()),
        ]
        #expect(now.reading(of: begun, file: (written, Date()), whole: true).messages.map(\.id) == kept)
        #expect(now.reading(of: begun, file: (written, later), whole: true).messages.map(\.id) == kept)
        #expect(now.reading(of: begun, file: (written, later), whole: false).messages.map(\.id) == kept)
    }

    @Test("Background work ending between turns is a turn of its own, not silence")
    func backgroundWorkContinuesBetweenTurns() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let caster = await store.broadcaster(for: session.id)
        let (_, events) = caster.subscribe()
        let statuses = Statuses()
        let watcher = Task {
            for await event in events {
                if case .status(let value) = event { await statuses.append(value) }
            }
        }
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "start background work"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }

        #expect(await assistantTexts(store, session.id) == ["answer", "it finished"])
        #expect(await statuses.values == ["running", "idle", "running", "idle"])
        let messages = try #require(await store.get(session.id)?.messages)
        try #require(messages.map(\.role) == [.user, .assistant, .user, .assistant])
        #expect(messages.count(where: \.isPrompt) == 1)
        #expect(messages[2].notice != nil)
        #expect(fake.starts == 1)
    }

    @Test("Work carried between turns is reported while it runs and cleared when it ends")
    func carriedWorkIsReported() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let caster = await store.broadcaster(for: session.id)
        let (_, events) = caster.subscribe()
        let reports = Reports()
        let watcher = Task {
            for await event in events {
                if case .background(let work) = event { await reports.append(work) }
            }
        }
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "carry this on"))
        await waitUntil { await assistantTexts(store, session.id).count == 1 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        let carried = await store.backgroundWork(for: session.id)
        #expect(carried?.tasks == 1)
        #expect(carried?.task == "sleep 60")
        let row = await store.list().first { $0.id == session.id }
        #expect(row?.backgroundTasks == 1)
        #expect(row?.backgroundTask == "sleep 60")
        #expect(row?.active == false)

        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.list().first { $0.id == session.id }?.backgroundTasks == nil)
        #expect(await reports.values.map { $0?.tasks } == [1, nil])
    }

    @Test("A launch that never speaks does not hold the turn open forever")
    func wedgedLaunchIsEnded() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake, launchTimeout: 0.2)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "mute"))
        await waitUntil { await store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil {
            await store.reapIdleProcesses()
            return await !store.hasQueuedOrRunningTurn(session.id)
        }
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        #expect(
            await assistantTexts(store, session.id)
                .contains { $0.contains("stopped responding") })
    }

    @Test("A shell the CLI stops speaking about is retired once nothing is running")
    func vanishedShellTaskIsRetired() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hold"))
        await waitUntil { await store.backgroundWork(for: session.id) != nil }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.backgroundWork(for: session.id)?.tasks == 1)

        // The fake never ends h1 and never mentions it again — the shape of a shell killed from
        // somewhere the CLI cannot see. Past the grace, the empty process table settles it.
        await store.reapIdleProcesses(now: Date().addingTimeInterval(120))
        #expect(await store.backgroundWork(for: session.id) == nil)
    }

    @Test("An ambient monitor is not work anybody is waiting on")
    func ambientMonitorIsNotBackgroundWork() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "start the ambient monitor"))
        await waitUntil { await assistantTexts(store, session.id).count == 1 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.list().first { $0.id == session.id }?.backgroundTasks == nil)
    }

    @Test("A task the CLI only ever stamps an end on is off the set")
    func endedPatchRetiresBackgroundWork() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hold something for me"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        let carried = await store.backgroundWork(for: session.id)
        #expect(carried?.tasks == 1)
        #expect(carried?.task == "sleep 900")
        #expect(carried?.since != nil)
        #expect(carried?.stalled == nil)

        _ = await store.send(session.id, request: SendRequest(text: "let it settle"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.list().first { $0.id == session.id }?.backgroundTasks == nil)
        #expect(fake.starts == 1)
    }

    @Test("Work goes with the process that was carrying it")
    func replacedProcessTakesItsBackgroundWorkWithIt() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hold something for me"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.backgroundWork(for: session.id)?.tasks == 1)

        _ = await store.send(session.id, request: SendRequest(text: "ultracode this one"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(fake.starts == 2)
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.list().first { $0.id == session.id }?.backgroundTasks == nil)
    }

    /// The harness never ends a background shell, and a shell blocked on a stdin nobody will
    /// write shows nothing for hours: no CPU time, no output. Past its budget and a whole window
    /// of nothing, the bridge ends it, says so in the chat, and the row settles.
    @Test("A shell past its budget with nothing moving for a window is ended and reported")
    func stalledShellIsEndedAndReported() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hold something real for me"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive("echo \(fake.root.lastPathComponent)") }
        #expect(shellAlive("echo \(fake.root.lastPathComponent)"))

        let later = Date().addingTimeInterval(3600)
        await store.reapIdleProcesses(now: later)
        #expect(shellAlive("echo \(fake.root.lastPathComponent)"))
        #expect(await store.backgroundWork(for: session.id)?.stalled == nil)

        await store.reapIdleProcesses(now: later.addingTimeInterval(ClaudeProcess.stallWindow + 1))
        await waitUntil { !shellAlive("echo \(fake.root.lastPathComponent)") }
        #expect(!shellAlive("echo \(fake.root.lastPathComponent)"))
        let notice = await assistantTexts(store, session.id).last ?? ""
        #expect(notice.contains("Ended a stuck shell"))
        #expect(notice.contains("sleep 900"))
        let written = (try? String(contentsOf: fake.root.appendingPathComponent("h1.output"), encoding: .utf8)) ?? ""
        #expect(written.contains("[tailscode-server] Ended this command"))

        await store.reapIdleProcesses(now: later.addingTimeInterval(ClaudeProcess.stallWindow + 60))
        #expect(await store.backgroundWork(for: session.id) == nil)
    }

    /// A wait written as `while pgrep -f X` always finds its own shell, whose command line carries
    /// X, and it spends CPU on every pass, so the silence the stall check waits for never comes.
    /// Once the pattern has matched nothing but the loop's own tree on two readings a reaper pass
    /// apart, the bridge ends it and tells the model how to write the wait instead.
    @Test("A wait whose pgrep only ever finds its own shell is ended and explained", .enabled(if: TestMachine.pgrepFindsItsOwnShell))
    func selfChasingWaitIsEnded() async throws {
        let fake = try StdinClaude()
        defer {
            endChase(fake)
            fake.cleanUp()
        }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let loop = "while pgrep -f chase-\(fake.root.lastPathComponent)"

        _ = await store.send(session.id, request: SendRequest(text: "chase yourself"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive(loop) }
        #expect(shellAlive(loop))

        let later = Date().addingTimeInterval(3600)
        await store.reapIdleProcesses(now: later)
        #expect(shellAlive(loop))
        #expect(await store.backgroundWork(for: session.id)?.stalled == nil)

        await store.reapIdleProcesses(now: later.addingTimeInterval(60))
        await waitUntil { !shellAlive(loop) }
        #expect(!shellAlive(loop))
        let notice = await assistantTexts(store, session.id).last ?? ""
        #expect(notice.contains("Ended a wait that could never finish"))
        let written = (try? String(contentsOf: fake.root.appendingPathComponent("c2.output"), encoding: .utf8)) ?? ""
        #expect(written.contains("[tailscode-server] Ended this command"))
        #expect(written.contains("pgrep -f '[c]hase-\(fake.root.lastPathComponent)'"))
    }

    @Test("A wait whose pgrep still finds the work it waits on is left alone")
    func soundWaitIsLeftAlone() async throws {
        let fake = try StdinClaude()
        defer {
            endChase(fake)
            fake.cleanUp()
        }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let loop = "while pgrep -f chase-\(fake.root.lastPathComponent)"
        let work = "sleep 900; echo chase-\(fake.root.lastPathComponent)"

        _ = await store.send(session.id, request: SendRequest(text: "chase a real one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive(loop) && shellAlive(work) }
        #expect(shellAlive(work))

        let later = Date().addingTimeInterval(3600)
        for pass in 0..<3 {
            await store.reapIdleProcesses(now: later.addingTimeInterval(Double(pass) * 60))
        }
        #expect(shellAlive(loop))
        #expect(await store.backgroundWork(for: session.id)?.stalled == nil)
        _ = await store.stopBackgroundWork(session.id)
    }

    @Test("A shell that keeps producing is never mistaken for a stuck one")
    func busyShellIsLeftAlone() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hold something real for me"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive("echo \(fake.root.lastPathComponent)") }

        let later = Date().addingTimeInterval(3600)
        await store.reapIdleProcesses(now: later)
        try "a line of output".write(
            to: fake.root.appendingPathComponent("h1.output"), atomically: true, encoding: .utf8)
        await store.reapIdleProcesses(now: later.addingTimeInterval(ClaudeProcess.stallWindow + 1))
        #expect(shellAlive("echo \(fake.root.lastPathComponent)"))
        #expect(await store.backgroundWork(for: session.id)?.stalled == nil)
        _ = await store.stopBackgroundWork(session.id)
    }

    @Test("Stopping background work from the app ends the shell and says so")
    func stopEndsBackgroundShells() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        #expect(await store.stopBackgroundWork(session.id).refusal != nil)

        _ = await store.send(session.id, request: SendRequest(text: "hold something real for me"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive("echo \(fake.root.lastPathComponent)") }

        let result = await store.stopBackgroundWork(session.id)
        #expect(result.ended == 1)
        #expect(result.refusal == nil)
        await waitUntil { !shellAlive("echo \(fake.root.lastPathComponent)") }
        #expect(!shellAlive("echo \(fake.root.lastPathComponent)"))
        #expect((await assistantTexts(store, session.id).last ?? "").contains("Stopped background work"))
    }

    @Test("Background work that is an agent is stopped the same way a shell is")
    func stopEndsAgentWork() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "delegate this one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { await store.backgroundWork(for: session.id) != nil }

        let result = await store.stopBackgroundWork(session.id)
        #expect(result.ended == 1)
        #expect(result.refusal == nil)
        #expect(await store.backgroundWork(for: session.id) == nil)
        let notice = await assistantTexts(store, session.id).last ?? ""
        #expect(notice.contains("Stopped background work"))
        #expect(notice.contains("Explore the repository"))
    }

    @Test("Work the process carries is known by its transcript while it runs and a while after")
    func carriedWorkIsKnownByItsTranscript() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        let claudeID = try #require(await store.get(session.id)?.claudeSessionID)
        #expect(await !store.carriesWork(claudeSessionID: claudeID, within: 30))

        _ = await store.send(session.id, request: SendRequest(text: "delegate this one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { await store.backgroundWork(for: session.id) != nil }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await store.carriesWork(claudeSessionID: claudeID, within: 0.05))
        #expect(await !store.recentRunnerActivity(claudeSessionID: claudeID, within: 0.05))

        _ = await store.stopBackgroundWork(session.id)
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.carriesWork(claudeSessionID: claudeID, within: 30))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !store.carriesWork(claudeSessionID: claudeID, within: 0.05))
        #expect(await !store.carriesWork(claudeSessionID: "another-transcript", within: 30))
    }

    @Test("A command the harness backgrounded is ended by hand when the CLI will not")
    func stopEndsHarnessBackgroundedShellWithoutTheCLI() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        try Data().write(to: fake.root.appendingPathComponent("nostop"))
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "creep along quietly"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { shellAlive("sleep 900; echo \(fake.root.lastPathComponent)") }
        #expect(await store.backgroundWork(for: session.id)?.task == "Look for the widget")

        let result = await store.stopBackgroundWork(session.id)
        #expect(result.ended == 1)
        #expect(result.refusal == nil)
        await waitUntil {
            !shellAlive("sleep 900; echo \(fake.root.lastPathComponent)")
        }
        #expect(!shellAlive("sleep 900; echo \(fake.root.lastPathComponent)"))
        let written =
            (try? String(contentsOf: fake.root.appendingPathComponent("h2.output"), encoding: .utf8))
            ?? ""
        #expect(written.contains("[tailscode-server] Ended this command"))
    }

    @Test("Work the CLI will not stop and the machine cannot find is refused in its own words")
    func stopSaysSoWhenNothingCouldBeEnded() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        try Data().write(to: fake.root.appendingPathComponent("nostop"))
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "delegate this one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { await store.backgroundWork(for: session.id) != nil }

        let result = await store.stopBackgroundWork(session.id)
        #expect(result.ended == 0)
        #expect(result.refusal?.contains("did not answer the stop") == true)
        #expect(await store.backgroundWork(for: session.id) != nil)
    }

    @Test("Stop interrupts the turn and keeps the process")
    func stopInterruptsWithoutKillingTheProcess() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "a slow one"))
        await waitUntil { FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("slow").path) }
        let result = await store.abortTurn(session.id)
        #expect(result.stopped)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        #expect(FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("stop").path))

        _ = await store.send(session.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        #expect(await assistantTexts(store, session.id).last == "answer")
        #expect(fake.starts == 1)
    }

    @Test("A turn the CLI starts by itself right after a stop is stopped too, and nobody hears of it")
    func aStopCoversWhatWaitedBehindTheTurn() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let (statuses, watcher) = await watchStatuses(store, session.id)
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "a busy one"))
        await waitUntil { FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("busy").path) }
        #expect(await store.abortTurn(session.id).stopped)
        await waitUntil {
            ["obeyed", "nagged"].contains {
                FileManager.default.fileExists(atPath: fake.root.appendingPathComponent($0).path)
            }
        }
        #expect(FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("obeyed").path))
        #expect(!FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("nagged").path))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await statuses.values.filter { $0 == "running" }.count == 1)
        #expect(await !store.hasQueuedOrRunningTurn(session.id))

        _ = await store.send(session.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, session.id).last == "answer" }
        #expect(await assistantTexts(store, session.id).last == "answer")
        #expect(fake.starts == 1)
    }

    @Test("A wait that gives up is not the process exiting, and two waits do not strand each other")
    func anExitLatchSaysOnlyWhatHappened() async throws {
        let latch = ExitLatch()
        let gaveUp = Task { await latch.wait() }
        let patient = Task { await latch.wait() }
        try await Task.sleep(for: .milliseconds(50))
        gaveUp.cancel()
        await gaveUp.value
        let late = Task { () -> Bool in
            await latch.wait()
            return !Task.isCancelled
        }
        try await Task.sleep(for: .milliseconds(50))
        let released = LockedFlag()
        let watching = Task { await patient.value; released.set() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!released.isSet)
        latch.signal()
        await watching.value
        #expect(await late.value)
    }

    @Test("Stop interrupts a turn the CLI started by itself when background work finished")
    func stopReachesAnUnsolicitedTurn() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "it wakes later"))
        await waitUntil { FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("woke").path) }
        await waitUntil { await store.hasQueuedOrRunningTurn(session.id) }
        let result = await store.abortTurn(session.id)
        #expect(result.stopped)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        #expect(FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("stop").path))
        #expect(fake.starts == 1)
    }

    @Test("A process idle past its keep is let go, and the next prompt starts another")
    func idleProcessIsReaped() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake, processTTL: 0.2)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        try await Task.sleep(for: .milliseconds(400))
        await store.reapIdleProcesses()
        _ = await store.send(session.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }

        #expect(fake.starts == 2)
    }

    @Test("A different effort is set on the live process rather than costing a new one")
    func effortChangesInPlace() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        _ = await store.send(session.id, request: SendRequest(text: "two", effort: "high"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }

        #expect(await assistantTexts(store, session.id) == ["answer", "answer"])
        #expect(fake.starts == 1)
    }
}

private actor Statuses {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor Reports {
    private(set) var values: [BackgroundWork?] = []
    func append(_ value: BackgroundWork?) { values.append(value) }
}

@Suite("One process per conversation — the edges")
struct PersistentProcessEdgeTests {
    @Test("A turn that needs a new process gets it without the old one's exit closing the turn")
    func replacingTheProcessKeepsTheNewTurnOpen() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        _ = await store.send(session.id, request: SendRequest(text: "two", effort: "ultracode"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }

        #expect(await assistantTexts(store, session.id) == ["answer", "answer"])
        #expect(fake.starts == 2)
        #expect(await store.liveProcessCount() == 1)
    }

    @Test("A result with no turn open is not a turn")
    func aStrayResultOpensNothing() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let caster = await store.broadcaster(for: session.id)
        let (_, events) = caster.subscribe()
        let statuses = Statuses()
        let watcher = Task {
            for await event in events {
                if case .status(let value) = event { await statuses.append(value) }
            }
        }
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "a stray one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        try await Task.sleep(for: .milliseconds(700))

        #expect(await assistantTexts(store, session.id) == ["answer"])
        #expect(await statuses.values == ["running", "idle"])
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
    }

    @Test("Idle processes past the pool are let go, least recently used first")
    func idleProcessesBeyondThePoolAreReaped() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake, processPool: 1)
        let first = await store.create(CreateRequest(directory: fake.root.path))
        let second = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(first.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(first.id) }
        try await Task.sleep(for: .milliseconds(50))
        _ = await store.send(second.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(second.id) }
        #expect(await store.liveProcessCount() == 2)

        await store.reapIdleProcesses()
        #expect(await store.liveProcessCount() == 1)

        _ = await store.send(second.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, second.id).count == 2 }
        #expect(fake.starts == 2)
    }

    @Test("A stop the CLI accepted but never closed ends the process after the grace")
    func aHungInterruptIsFinishedTheHardWay() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake, abortGrace: 0.5)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hang here"))
        await waitUntil { FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("hang").path) }
        #expect(await store.hasQueuedOrRunningTurn(session.id))
        let result = await store.abortTurn(session.id)
        #expect(result.stopped)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        await waitUntil { await store.liveProcessCount() == 0 }
        #expect(await store.liveProcessCount() == 0)

        _ = await store.send(session.id, request: SendRequest(text: "two"))
        await waitUntil { await assistantTexts(store, session.id).count == 2 }
        #expect(fake.starts == 2)
    }

    @Test("A stop's grace never ends the turn sent after the stopped one closed")
    func aStopsGraceSparesTheNextTurn() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake, abortGrace: 0.5)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "a slow one"))
        await waitUntil {
            FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("slow").path)
        }
        let stoppedAt = ContinuousClock.now
        #expect(await store.abortTurn(session.id).stopped)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }

        _ = await store.send(session.id, request: SendRequest(text: "hang now"))
        await waitUntil {
            FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("hang").path)
        }
        try await Task.sleep(until: stoppedAt + .seconds(0.5) + ClaudeProcess.closeGrace + .seconds(1))
        #expect(await store.hasQueuedOrRunningTurn(session.id))
        #expect(await store.liveProcessCount() == 1)
        #expect(fake.starts == 1)
    }

    @Test("Deleting a chat in the middle of a turn settles the turn")
    func deletingMidTurnSettlesIt() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "hang here"))
        await waitUntil {
            FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("hang").path)
        }
        #expect(await store.hasQueuedOrRunningTurn(session.id))
        await store.delete(session.id)
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        #expect(await store.turnsInFlight(activeClaudeIDs: []) == 0)
    }
}

/// Waits until the server has heard the CLI begin, which this one does right as it calls its tool.
private func waitForItsStart(_ store: SessionStore, _ id: String) async {
    await waitUntil { await store.get(id)?.claudeSessionID == "persist-session" }
}

@Suite("A level sent while a conversation runs")
struct RelevelTests {
    @Test("A turn waiting on a tool takes the level in at its next step and stays one turn")
    func aRunningTurnTakesTheLevelAtItsNextStep() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let (statuses, watcher) = await watchStatuses(store, session.id)
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "take steps"))
        await waitForItsStart(store, session.id)
        #expect(await store.relevel(session.id, effort: "high") == .applied(.nextStep))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        try await Task.sleep(for: .milliseconds(300))

        #expect(await assistantTexts(store, session.id) == ["at high"])
        #expect(await statuses.values == ["running", "idle"])
        #expect(fake.starts == 1)
    }

    @Test("A level sent between turns is the next turn's and starts nothing")
    func aLevelBetweenTurnsWaitsForTheNext() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await store.relevel(session.id, effort: "low") == .applied(.nextTurn))
        try await Task.sleep(for: .milliseconds(300))

        #expect(await !store.hasQueuedOrRunningTurn(session.id))
        #expect(!FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("carry").path))
        #expect(await assistantTexts(store, session.id) == ["answer"])
    }

    @Test("The level a turn already runs at ends no step")
    func theSameLevelEndsNoStep() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        var request = CreateRequest(directory: fake.root.path)
        request.effort = "low"
        let session = await store.create(request)

        _ = await store.send(session.id, request: SendRequest(text: "take steps"))
        await waitForItsStart(store, session.id)
        #expect(await store.relevel(session.id, effort: "low") == .applied(.nextStep))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        try await Task.sleep(for: .milliseconds(300))

        #expect(!FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("carry").path))
        #expect(await assistantTexts(store, session.id) == ["answer"])
    }

    @Test("A list says a chat's latest turn ran at ultracode, by the word at the level beneath it, until a plain turn")
    func theListSaysUltracode() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        var request = CreateRequest(directory: fake.root.path)
        request.effort = "max"
        let session = await store.create(request)
        func listed() async -> SessionSummary? { await store.list().first { $0.id == session.id } }

        _ = await store.send(session.id, request: SendRequest(text: "audit the repo\n\nultracode"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await listed()?.ultracode == true)
        #expect(await listed()?.effort == "max")

        _ = await store.send(session.id, request: SendRequest(text: "one"))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        #expect(await listed()?.ultracode == nil)
    }

    @Test("Stopping a turn withdraws the carry-on it had not reached, so nothing runs after the stop")
    func stoppingWithdrawsTheCarryOn() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))
        let (statuses, watcher) = await watchStatuses(store, session.id)
        defer { watcher.cancel() }

        _ = await store.send(session.id, request: SendRequest(text: "take steps"))
        await waitForItsStart(store, session.id)
        #expect(await store.relevel(session.id, effort: "max") == .applied(.nextStep))
        #expect(await store.abortTurn(session.id).stopped)
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }
        await waitUntil { FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("withdrawn").path) }
        try await Task.sleep(for: .milliseconds(3500))

        #expect(FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("withdrawn").path))
        #expect(await statuses.values == ["running", "idle"])
        #expect(await !store.hasQueuedOrRunningTurn(session.id))
    }

    @Test("Ultracode waits for the message that asks for it, and an unknown conversation is said to be one")
    func ultracodeAndUnknownConversations() async throws {
        let fake = try StdinClaude()
        defer { fake.cleanUp() }
        let store = makeStore(fake)
        let session = await store.create(CreateRequest(directory: fake.root.path))

        _ = await store.send(session.id, request: SendRequest(text: "take steps"))
        await waitForItsStart(store, session.id)
        #expect(await store.relevel(session.id, effort: "ultracode") == .applied(.nextTurn))
        #expect(await store.relevel("nobody", effort: "high") == .unknownSession)
        #expect(await store.relevel(session.id, effort: " ") == .invalid("An effort level is needed."))
        await waitUntil { await !store.hasQueuedOrRunningTurn(session.id) }

        #expect(await assistantTexts(store, session.id) == ["answer"])
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
