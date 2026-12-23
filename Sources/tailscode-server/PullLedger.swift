import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// A pull request a conversation opened, as a list row reads it.
///
/// `state` is `open`, `merged` or `closed`; `checks` is `passing`, `failing` or `pending` and
/// absent where the pull request runs none; `review` is `approved`, `changes` or `required` and
/// absent where nobody's review is asked for. Every key is read by installed apps: added to,
/// never renamed.
struct PullRequestSummary: Codable, Sendable, Equatable {
    var url: String
    var repository: String
    var number: Int
    var title: String?
    var state: String
    var draft: Bool?
    var checks: String?
    var review: String?
}

/// Which conversation opened which pull request, and where each one stands now.
///
/// The transcript says who opened it: a `gh pr create` the conversation ran, answered with the
/// pull request's address. GitHub says where it stands, asked through the machine's own `gh` and
/// its own sign-in, so nothing leaves the machine that `gh` was not already allowed to send. An
/// open pull request is asked about every few minutes, a closed one now and then in case it is
/// opened again, and a merged one never again.
actor PullLedger {
    struct Opened: Codable, Sendable, Equatable {
        var session: String
        var url: String
        var at: Date
    }

    struct FileState: Codable, Sendable, Equatable {
        var offset: Int
        /// `gh pr create` calls still waiting for their answer, by tool call id.
        var open: Set<String>
    }

    struct Saved: Codable, Sendable {
        var version: Int
        var files: [String: FileState]
        var opened: [Opened]
        var standing: [String: PullRequestSummary]
        var asked: [String: Date]
    }

    static let version = 1
    /// A transcript first seen with nothing written to it for this long is passed over: a chat a
    /// month quiet is not one whose pull request anybody is waiting on.
    static let reach: TimeInterval = 30 * 86_400
    static let keeps: TimeInterval = 90 * 86_400
    static let scanEvery: Duration = .seconds(60)
    static let openEvery: TimeInterval = 180
    static let closedEvery: TimeInterval = 3_600
    static let asksPerSweep = 12

    private let root: URL
    private let stateURL: URL?
    private let asker: @Sendable () -> Asker?
    private var files: [String: FileState] = [:]
    private var opened: [Opened] = []
    private var standing: [String: PullRequestSummary] = [:]
    private var asked: [String: Date] = [:]
    private var loaded = false

    /// Asks GitHub where one pull request stands: nil when it could not say.
    typealias Asker = @Sendable (String) -> PullRequestSummary?

    /// - Parameter asker: how to ask, found again on every sweep so a `gh` installed after the
    ///   bridge started is used; nil while the machine has none.
    init(root: URL, stateURL: URL?, asker: @escaping @Sendable () -> Asker?) {
        self.root = root
        self.stateURL = stateURL
        self.asker = asker
    }

    /// Reads and asks for as long as the bridge runs, handing every change to `publish` as the
    /// pull requests of each transcript.
    func run(publish: @Sendable ([String: [PullRequestSummary]]) async -> Void) async {
        if !loaded { load() }
        await publish(byTranscript())
        while !Task.isCancelled {
            let changed = await sweep()
            if changed {
                save()
                await publish(byTranscript())
            }
            try? await Task.sleep(for: Self.scanEvery)
        }
    }

    /// One look: what the transcripts gained, then the pull requests due an answer.
    func sweep(now: Date = Date()) async -> Bool {
        if !loaded { load() }
        let root = root
        let known = files
        let pass = await Task.detached(priority: .utility) {
            PullScan.pass(root: root, files: known, now: now)
        }.value
        files = pass.files
        var changed = pass.changed
        for found in pass.opened where !opened.contains(where: { $0.url == found.url && $0.session == found.session }) {
            opened.append(found)
            changed = true
        }
        guard let ask = asker() else { return changed }
        for url in due(now: now).prefix(Self.asksPerSweep) {
            let read = await Task.detached(priority: .utility) { ask(url) }.value
            asked[url] = now
            guard let read, standing[url] != read else { continue }
            standing[url] = read
            changed = true
        }
        return changed
    }

    /// Each transcript's pull requests that GitHub has answered for, oldest first.
    func byTranscript() -> [String: [PullRequestSummary]] {
        var found: [String: [PullRequestSummary]] = [:]
        for entry in opened.sorted(by: { $0.at < $1.at }) {
            guard let read = standing[entry.url] else { continue }
            if found[entry.session]?.contains(where: { $0.url == read.url }) == true { continue }
            found[entry.session, default: []].append(read)
        }
        return found
    }

    /// The pull requests owed a question, the longest unasked first.
    private func due(now: Date) -> [String] {
        Set(opened.map(\.url)).filter { url in
            guard let last = asked[url] else { return true }
            switch standing[url]?.state {
            case "merged": return false
            case "closed": return now.timeIntervalSince(last) >= Self.closedEvery
            default: return now.timeIntervalSince(last) >= Self.openEvery
            }
        }.sorted { (asked[$0] ?? .distantPast) < (asked[$1] ?? .distantPast) }
    }

    private func load() {
        loaded = true
        guard let stateURL, let data = try? Data(contentsOf: stateURL),
            let saved = try? JSONCoding.decoder.decode(Saved.self, from: data),
            saved.version == Self.version
        else { return }
        let cutoff = Date().addingTimeInterval(-Self.keeps)
        files = saved.files.filter { FileManager.default.fileExists(atPath: $0.key) }
        opened = saved.opened.filter { $0.at >= cutoff }
        let urls = Set(opened.map(\.url))
        standing = saved.standing.filter { urls.contains($0.key) }
        asked = saved.asked.filter { urls.contains($0.key) }
    }

    private func save() {
        guard let stateURL else { return }
        let saved = Saved(
            version: Self.version, files: files, opened: opened, standing: standing, asked: asked)
        guard let data = try? JSONCoding.encoder.encode(saved) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}

/// Reading `gh pr create` out of transcripts, and a pull request's standing out of `gh`.
enum PullScan {
    struct Pass: Sendable {
        var files: [String: PullLedger.FileState]
        var opened: [PullLedger.Opened] = []
        var changed = false
    }

    /// Reads what every transcript gained since `files` was written. A line is decoded only when
    /// its bytes name the command beside a tool call, or answer a call still waiting.
    static func pass(root: URL, files: [String: PullLedger.FileState], now: Date) -> Pass {
        var pass = Pass(files: files)
        for transcript in WorkScan.transcripts(under: root) {
            let path = transcript.url.path
            guard var state = files[path] else {
                let fresh = now.timeIntervalSince(transcript.modifiedAt) < PullLedger.reach
                pass.files[path] = PullLedger.FileState(offset: fresh ? 0 : transcript.size, open: [])
                pass.changed = true
                if fresh { read(transcript, from: 0, into: &pass) }
                continue
            }
            if transcript.size < state.offset { state = PullLedger.FileState(offset: 0, open: []) }
            guard transcript.size > state.offset else { continue }
            pass.files[path] = state
            read(transcript, from: state.offset, into: &pass)
        }
        return pass
    }

    private static func read(_ transcript: WorkScan.Transcript, from offset: Int, into pass: inout Pass) {
        let path = transcript.url.path
        guard var state = pass.files[path],
            let data = try? Data(contentsOf: transcript.url, options: .mappedIfSafe)
        else { return }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let start = raw.baseAddress else { return }
            var cursor = offset
            while cursor < raw.count {
                guard let newline = memchr(start + cursor, 0x0a, raw.count - cursor) else { break }
                let length = start.distance(to: UnsafeRawPointer(newline)) - cursor
                let line = UnsafeRawBufferPointer(start: start + cursor, count: length)
                cursor += length + 1
                state.offset = cursor
                if !state.open.isEmpty, ByteSearch.contains(line, "tool_result") {
                    answer(line, session: transcript.session, state: &state, into: &pass)
                }
                guard ByteSearch.contains(line, "gh pr create"), ByteSearch.contains(line, "tool_use") else {
                    continue
                }
                state.open.formUnion(calls(in: Data(line)))
            }
        }
        if state != pass.files[path] { pass.changed = true }
        pass.files[path] = state
    }

    /// The ids of the shell calls on a line that run `gh pr create`.
    static func calls(in line: Data) -> Set<String> {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let message = object["message"] as? [String: Any],
            let blocks = message["content"] as? [[String: Any]]
        else { return [] }
        var ids = Set<String>()
        for block in blocks where block["type"] as? String == "tool_use" {
            guard let id = block["id"] as? String,
                let command = (block["input"] as? [String: Any])?["command"] as? String,
                creates(command)
            else { continue }
            ids.insert(id)
        }
        return ids
    }

    /// `gh pr create` as a command of its own, not a word inside a search or a message.
    static func creates(_ command: String) -> Bool {
        let words = ShellWords.split(command)
        guard words.count >= 3 else { return false }
        for index in 0...(words.count - 3) where words[index].text == "gh" && !words[index].isBreak {
            guard index == 0 || words[index - 1].isBreak else { continue }
            if words[index + 1].text == "pr", words[index + 2].text == "create" { return true }
        }
        return false
    }

    private static func answer(
        _ line: UnsafeRawBufferPointer, session: String, state: inout PullLedger.FileState,
        into pass: inout Pass
    ) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return }
        let at = (object["timestamp"] as? String).flatMap(TranscriptParser.parseTimestamp) ?? Date()
        for block in blocks where block["type"] as? String == "tool_result" {
            guard let id = block["tool_use_id"] as? String, state.open.contains(id) else { continue }
            state.open.remove(id)
            guard block["is_error"] as? Bool != true, let url = address(in: text(of: block["content"])) else {
                continue
            }
            pass.opened.append(PullLedger.Opened(session: session, url: url, at: at))
            pass.changed = true
        }
    }

    private static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        guard let parts = content as? [[String: Any]] else { return "" }
        return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// The last pull request address `gh` printed: it prints the new one last, and the one that
    /// already stands for the branch when it refuses to open a second.
    static func address(in output: String) -> String? {
        let pattern = #"https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let last = expression.matches(in: output, range: range).last,
            let found = Range(last.range, in: output)
        else { return nil }
        return String(output[found])
    }

    /// `owner/repo` and the number, from a pull request's address.
    static func parts(of url: String) -> (repository: String, number: Int)? {
        let path = url.components(separatedBy: "github.com/").last?.split(separator: "/") ?? []
        guard path.count == 4, path[2] == "pull", let number = Int(path[3]) else { return nil }
        return ("\(path[0])/\(path[1])", number)
    }

    /// Asks through the machine's `gh`, nil while it has none.
    static func asker(home: String) -> PullLedger.Asker? {
        guard let gh = CommandLocator.find("gh", home: home) else { return nil }
        return { url in standing(url: url, gh: gh) }
    }

    static func standing(url: String, gh: String) -> PullRequestSummary? {
        let data = Shell.data(
            gh, ["pr", "view", url, "--json", "number,title,state,isDraft,reviewDecision,statusCheckRollup"],
            timeout: 20)
        return standing(url: url, json: data)
    }

    static func standing(url: String, json: Data) -> PullRequestSummary? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
            let parts = parts(of: url),
            let state = (object["state"] as? String)?.lowercased(),
            ["open", "merged", "closed"].contains(state)
        else { return nil }
        let review: String? =
            switch object["reviewDecision"] as? String {
            case "APPROVED": "approved"
            case "CHANGES_REQUESTED": "changes"
            case "REVIEW_REQUIRED": "required"
            default: nil
            }
        return PullRequestSummary(
            url: url, repository: parts.repository, number: (object["number"] as? Int) ?? parts.number,
            title: (object["title"] as? String)?.trimmedOrNil(), state: state,
            draft: object["isDraft"] as? Bool == true ? true : nil,
            checks: checks(object["statusCheckRollup"] as? [[String: Any]] ?? []), review: review)
    }

    /// One word for every check a pull request runs: a failure outweighs anything still running,
    /// and anything still running outweighs the passes.
    static func checks(_ rollup: [[String: Any]]) -> String? {
        guard !rollup.isEmpty else { return nil }
        var pending = false
        for check in rollup {
            if let state = check["state"] as? String {
                switch state {
                case "FAILURE", "ERROR": return "failing"
                case "PENDING", "EXPECTED": pending = true
                default: break
                }
                continue
            }
            guard check["status"] as? String == "COMPLETED" else {
                pending = true
                continue
            }
            switch check["conclusion"] as? String {
            case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": return "failing"
            default: break
            }
        }
        return pending ? "pending" : "passing"
    }
}
