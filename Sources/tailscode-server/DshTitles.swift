import Foundation

enum DshTitles {
    struct Snapshot: Equatable, Sendable {
        var title: String
        var eventSeq: Int
    }

    static let profilePatch = """
        - id: session-title-llm
          disabled: true

        - insert:
            - id: tailscode-session-title
              name: '@deepseek-ai/dsh-session-title-all-prompts-llm'
              config:
                targetWords: 5
                targetCjkCharacters: 10
                maxInputBytes: 4096
                maxOutputTokens: 64
                timeoutMs: 60000

        - id: system-prompt
          config:
            personaPrefix: 'You are a coding agent powered by the {{model}} model.'
            personaSuffix: |-
              When the person's prompt includes the word "ultracode" (in any case), they are explicitly invoking Ultracode: large multi-agent orchestration. Do not answer it single-threaded. Use the workflow tool to write and run a JavaScript orchestration script that fans the task out across focused subagents in parallel phases and returns structured results; for a task small enough for one or two delegations, use subagent calls instead. Synthesize and verify the agents' results before giving the final answer.

        """

    static func providerTitle(sessionID: String, home: URL) -> Snapshot? {
        let file = home
            .appendingPathComponent("storages", isDirectory: true)
            .appendingPathComponent("session_projcache", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("\(sessionID).json")
        guard let data = try? Data(contentsOf: file),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let record = root["record"] as? [String: Any],
            let rows = record["rows"] as? [String: Any],
            let snapshot = rows["titleSnapshot"] as? [String: Any],
            let value = snapshot["val"] as? [String: Any],
            let source = value["source"] as? [String: Any],
            source["kind"] as? String == "provider",
            let title = (value["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty,
            let eventSeq = value["eventSeq"] as? Int
        else { return nil }
        return Snapshot(title: title, eventSeq: eventSeq)
    }

    static func home(serviceHome: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["DSH_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !override.isEmpty
        {
            return URL(
                fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: serviceHome, isDirectory: true)
            .appendingPathComponent(".dsh", isDirectory: true)
    }

    static func patchFile(in directory: URL) -> URL? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("deepseek-harness.yml")
        if (try? String(contentsOf: file, encoding: .utf8)) != profilePatch {
            do {
                try Data(profilePatch.utf8).write(to: file, options: .atomic)
            } catch { return nil }
        }
        return file
    }
}
