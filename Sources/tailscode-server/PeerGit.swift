import Foundation

/// One git command run to its end: how it ended and what it wrote on each stream. A peer run moves
/// a tree between machines with git and nothing else, and every step of it has to know whether
/// the step happened, so unlike ``Shell`` this never folds a failure into an empty answer.
struct GitOutcome: Sendable {
    var status: Int32
    var output: Data
    var errors: String

    var succeeded: Bool { status == 0 }
    var text: String { String(decoding: output, as: UTF8.self) }
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum PeerGit {
    private final class Collected: @unchecked Sendable {
        var output = Data()
        var errors = Data()
    }

    /// Runs `git` in `folder` with `environment` laid over the bridge's own, `input` written to
    /// its stdin, and a deadline after which it is ended and answers 124.
    static func run(
        _ arguments: [String], in folder: String, environment extra: [String: String] = [:],
        input: Data? = nil, timeout: TimeInterval = 60
    ) -> GitOutcome {
        guard let git = Shell.which("git") else {
            return GitOutcome(status: 127, output: Data(), errors: "git is not on the PATH")
        }
        let process = Process()
        process.executableURL = git
        process.arguments = ["-c", "core.quotepath=off", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in extra { environment[key] = value }
        process.environment = environment
        let pipes: (out: Pipe, err: Pipe, inp: Pipe?)
        do {
            pipes = try Spawning.serialized {
                let out = Pipe()
                let err = Pipe()
                let inp = input == nil ? nil : Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = inp ?? FileHandle.nullDevice
                try process.runAllowingBusyExecutable()
                return (out, err, inp)
            }
        } catch {
            return GitOutcome(status: 126, output: Data(), errors: error.localizedDescription)
        }
        let collected = Collected()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            collected.output = pipes.out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            collected.errors = pipes.err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if let input, let writer = pipes.inp?.fileHandleForWriting {
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if group.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return GitOutcome(status: 124, output: collected.output, errors: "git \(arguments.first ?? "") ran past \(Int(timeout)) s")
        }
        process.waitUntilExit()
        return GitOutcome(
            status: process.terminationStatus, output: collected.output,
            errors: String(decoding: collected.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// A project's state as one machine sees it: the commit it stands on and everything changed on
/// top of it, which is what a peer on another machine is given so that it starts from exactly
/// what the lead sees.
struct TreeSnapshot: Codable, Sendable, Equatable {
    var remote: String?
    var branch: String?
    var head: String
    /// `git diff --binary` from `head` to the working tree, untracked files included.
    var diff: String
    /// Untracked files left behind, with why: too large, or shaped like a secret.
    var left: [String]
    /// How many files the diff carries.
    var files: Int
}

/// What a finished run changed, as numbers a card can show before anyone reads the patch.
struct PatchFiles: Codable, Sendable, Equatable {
    struct File: Codable, Sendable, Equatable {
        var path: String
        var added: Int
        var removed: Int
    }

    var files: [File]

    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }

    static func numstat(_ text: String) -> PatchFiles {
        PatchFiles(
            files: text.split(separator: "\n").compactMap { line in
                let fields = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard fields.count == 3 else { return nil }
                return File(path: fields[2], added: Int(fields[0]) ?? 0, removed: Int(fields[1]) ?? 0)
            })
    }
}

enum PeerTree {
    /// Largest untracked file a carried tree takes.
    static let untrackedFileLimit = 1 << 20
    /// Largest carried diff, untracked files included.
    static let diffLimit = 20 << 20

    /// Whether `name` looks like something that holds a secret, and so never leaves its machine.
    static func looksSecret(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == ".env" || name.hasPrefix(".env.") || name.hasSuffix(".env") { return true }
        if name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519") || name.hasPrefix("id_ecdsa") { return true }
        for suffix in [".pem", ".p12", ".pfx", ".key", ".keystore", ".jks", ".mobileprovision", ".p8"]
        where name.hasSuffix(suffix) {
            return true
        }
        return name == "credentials.json" || name == ".netrc" || name == ".npmrc" || name == ".pypirc"
    }

    /// What a peer's change never carries home, as pathspecs: the caches its own test runs leave
    /// in a repository that does not ignore them (`__pycache__`, `.pytest_cache`, `node_modules`,
    /// `.build`, `.DS_Store`), and anything named like a secret, which never travelled out either.
    static let keptHome: [String] = [
        "__pycache__/**", "*.pyc", ".pytest_cache/**", ".mypy_cache/**", ".ruff_cache/**", "node_modules/**",
        ".build/**", ".DS_Store", ".env", ".env.*", "*.env", "id_rsa*", "id_ed25519*", "id_ecdsa*", "*.pem",
        "*.p12", "*.pfx", "*.key", "*.keystore", "*.jks", "*.mobileprovision", "*.p8", "credentials.json",
        ".netrc", ".npmrc", ".pypirc",
    ].map { ":(exclude,glob)**/\($0)" }

    /// The top of the repository `folder` is in, or nil outside one.
    static func root(of folder: String) -> String? {
        let outcome = PeerGit.run(["rev-parse", "--show-toplevel"], in: folder, timeout: 10)
        guard outcome.succeeded, !outcome.trimmed.isEmpty else { return nil }
        return outcome.trimmed
    }

    /// The `origin` URL reduced to what names a repository whatever the protocol: host and path,
    /// lower case, no `.git`, no user, no port.
    static func normalizedRemote(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        if let at = text.firstIndex(of: "@"), text[..<at].contains("/") == false { text = String(text[text.index(after: at)...]) }
        if let colon = text.firstIndex(of: ":") {
            let afterColon = text[text.index(after: colon)...]
            let port = afterColon.prefix { $0.isNumber }
            if !port.isEmpty, afterColon.dropFirst(port.count).first == "/" {
                text = String(text[..<colon]) + String(afterColon.dropFirst(port.count))
            } else {
                text = String(text[..<colon]) + "/" + afterColon
            }
        }
        if text.hasPrefix("ssh.github.com/") { text = "github.com/" + text.dropFirst("ssh.github.com/".count) }
        return text
    }

    /// The lead's tree as it stands, read through a private index so the person's own staging is
    /// never touched.
    static func snapshot(of folder: String, scratch: URL) -> Result<TreeSnapshot, PeerFailure> {
        guard let root = root(of: folder) else { return .failure(.words("\(folder) is not a git repository.")) }
        let head = PeerGit.run(["rev-parse", "HEAD"], in: root, timeout: 10)
        guard head.succeeded else { return .failure(.words("The project has no commit yet, so there is nothing to start a copy from.")) }
        let remote = PeerGit.run(["remote", "get-url", "origin"], in: root, timeout: 10)
        let branch = PeerGit.run(["rev-parse", "--abbrev-ref", "HEAD"], in: root, timeout: 10)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let index = scratch.appendingPathComponent("index-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: index) }
        let env = ["GIT_INDEX_FILE": index]
        guard PeerGit.run(["read-tree", "HEAD"], in: root, environment: env).succeeded else {
            return .failure(.words("git could not read the project's last commit."))
        }
        let untracked = PeerGit.run(["ls-files", "--others", "--exclude-standard", "-z"], in: root, timeout: 30)
        var left: [String] = []
        var carried: [String] = []
        for raw in untracked.output.split(separator: 0) {
            let path = String(decoding: raw, as: UTF8.self)
            if looksSecret(path) {
                left.append(path)
                continue
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: root + "/" + path)[.size] as? Int) ?? 0
            if size > untrackedFileLimit {
                left.append(path)
                continue
            }
            carried.append(path)
        }
        let tracked = PeerGit.run(["add", "-u"], in: root, environment: env, timeout: 60)
        guard tracked.succeeded else { return .failure(.words("git could not read the changed files: \(tracked.errors)")) }
        if !carried.isEmpty {
            let input = Data(carried.joined(separator: "\0").utf8)
            let added = PeerGit.run(
                ["add", "--pathspec-from-file=-", "--pathspec-file-nul"], in: root, environment: env, input: input,
                timeout: 60)
            guard added.succeeded else { return .failure(.words("git could not read the new files: \(added.errors)")) }
        }
        let diff = PeerGit.run(["diff", "--cached", "--binary", "HEAD"], in: root, environment: env, timeout: 60)
        guard diff.succeeded else { return .failure(.words("git could not write the changes: \(diff.errors)")) }
        guard diff.output.count <= diffLimit else {
            return .failure(.words("The uncommitted changes come to more than 20 MB, too much to carry. Commit or stash some first."))
        }
        let count = PeerGit.run(["diff", "--cached", "--name-only", "-z", "HEAD"], in: root, environment: env, timeout: 30)
        return .success(
            TreeSnapshot(
                remote: remote.succeeded ? remote.trimmed : nil,
                branch: branch.succeeded && branch.trimmed != "HEAD" ? branch.trimmed : nil,
                head: head.trimmed, diff: diff.text, left: left,
                files: count.output.split(separator: 0).count))
    }

    /// The commits `head` holds that `origin` does not, as a bundle another machine can fetch, or
    /// nil when there are none to send.
    static func bundle(of root: String, head: String, scratch: URL) -> Result<Data?, PeerFailure> {
        let upstream = PeerGit.run(["for-each-ref", "--format=%(refname)", "refs/remotes/origin"], in: root, timeout: 10)
        let known = upstream.text.split(separator: "\n").map(String.init)
        let contained = PeerGit.run(["branch", "-r", "--contains", head], in: root, timeout: 20)
        if contained.succeeded, !contained.trimmed.isEmpty { return .success(nil) }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent("carry-\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: file) }
        let current = PeerGit.run(["rev-parse", "HEAD"], in: root, timeout: 10).trimmed
        guard current == head else {
            return .failure(.words("The project moved while its commits were being carried. Try again."))
        }
        var arguments = ["bundle", "create", file.path, "HEAD"]
        arguments += known.map { "^" + $0 }
        let made = PeerGit.run(arguments, in: root, timeout: 120)
        guard made.succeeded, let data = try? Data(contentsOf: file) else {
            return .failure(.words("git could not bundle the commits the other machine lacks: \(made.errors)"))
        }
        guard data.count <= 64 << 20 else {
            return .failure(.words("The commits the other machine lacks come to more than 64 MB. Push them first."))
        }
        return .success(data)
    }

    /// Makes `path` a worktree of the repository at `root` standing on `head`, with `diffs` laid on
    /// in order. The tree after `baseDiffs` is written as the run's base; diffs after that are left
    /// unstaged on top of it, which is how a checker sees the change it checks with `git diff`.
    static func prepare(
        root: String, path: String, head: String, bundle: Data?, baseDiffs: [String], extraDiffs: [String],
        scratch: URL
    ) -> Result<String, PeerFailure> {
        var known = PeerGit.run(["cat-file", "-e", head + "^{commit}"], in: root, timeout: 10).succeeded
        if !known {
            _ = PeerGit.run(["fetch", "--quiet", "origin"], in: root, timeout: 90)
            known = PeerGit.run(["cat-file", "-e", head + "^{commit}"], in: root, timeout: 10).succeeded
        }
        if !known, let bundle {
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let file = scratch.appendingPathComponent("take-\(UUID().uuidString).bundle")
            defer { try? FileManager.default.removeItem(at: file) }
            try? bundle.write(to: file)
            _ = PeerGit.run(["fetch", "--quiet", file.path, "HEAD"], in: root, timeout: 120)
            known = PeerGit.run(["cat-file", "-e", head + "^{commit}"], in: root, timeout: 10).succeeded
        }
        guard known else {
            return .failure(.words("This machine's copy of the project does not have the lead's commit \(head.prefix(8)), and it could not be fetched."))
        }
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let added = PeerGit.run(["worktree", "add", "--detach", "--quiet", path, head], in: root, timeout: 120)
        guard added.succeeded else { return .failure(.words("git could not make the peer's copy: \(added.errors)")) }
        for diff in baseDiffs where !diff.isEmpty {
            let applied = PeerGit.run(
                ["apply", "--binary", "--whitespace=nowarn"], in: path, input: Data(diff.utf8), timeout: 60)
            guard applied.succeeded else {
                remove(worktree: path, root: root)
                return .failure(.words("The lead's uncommitted changes did not apply here: \(applied.errors)"))
            }
        }
        _ = PeerGit.run(["add", "-A"], in: path, timeout: 60)
        let base = PeerGit.run(["write-tree"], in: path, timeout: 30)
        guard base.succeeded else {
            remove(worktree: path, root: root)
            return .failure(.words("git could not record where the peer starts from."))
        }
        for diff in extraDiffs where !diff.isEmpty {
            let applied = PeerGit.run(
                ["apply", "--binary", "--whitespace=nowarn"], in: path, input: Data(diff.utf8), timeout: 60)
            guard applied.succeeded else {
                remove(worktree: path, root: root)
                return .failure(.words("The change to check did not apply on the lead's tree: \(applied.errors)"))
            }
        }
        return .success(base.trimmed)
    }

    /// What the worktree at `path` changed since `base`, as a patch and its numbers.
    static func capture(path: String, base: String) -> (patch: String, files: PatchFiles)? {
        guard PeerGit.run(["add", "-A", "--", "."] + keptHome, in: path, timeout: 60).succeeded else { return nil }
        let after = PeerGit.run(["write-tree"], in: path, timeout: 30)
        guard after.succeeded else { return nil }
        let patch = PeerGit.run(["diff", "--binary", base, after.trimmed], in: path, timeout: 60)
        let numbers = PeerGit.run(["diff", "--numstat", base, after.trimmed], in: path, timeout: 60)
        guard patch.succeeded, numbers.succeeded else { return nil }
        return (patch.text, PatchFiles.numstat(numbers.text))
    }

    static func remove(worktree path: String, root: String) {
        _ = PeerGit.run(["worktree", "remove", "--force", path], in: root, timeout: 60)
        if FileManager.default.fileExists(atPath: path) { try? FileManager.default.removeItem(atPath: path) }
        _ = PeerGit.run(["worktree", "prune"], in: root, timeout: 30)
    }

    /// The result of laying a peer's patch on the lead's working tree.
    struct Applied: Codable, Sendable, Equatable {
        var applied: [String]
        var conflicts: [String]
        var refused: String?
    }

    /// Lays `patch` on the working tree of `folder`, unstaged. A plain apply first; when that does
    /// not fit, a three-way merge through a private index, which leaves conflict markers in the
    /// files that need them and never touches the person's own index.
    static func apply(patch: String, to folder: String, only paths: [String]?, scratch: URL) -> Applied {
        guard let root = root(of: folder) else {
            return Applied(applied: [], conflicts: [], refused: "\(folder) is not a git repository.")
        }
        let wanted = PatchFiles.numstat(
            PeerGit.run(["apply", "--numstat"], in: root, input: Data(patch.utf8), timeout: 30).text
        ).files.map(\.path)
        let include = (paths ?? []).flatMap { ["--include", $0] }
        let chosen = paths.map { selection in wanted.filter { selection.contains($0) } } ?? wanted
        let plain = PeerGit.run(
            ["apply", "--binary", "--whitespace=nowarn"] + include, in: root, input: Data(patch.utf8), timeout: 60)
        if plain.succeeded { return Applied(applied: chosen, conflicts: [], refused: nil) }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let index = scratch.appendingPathComponent("apply-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: index) }
        let env = ["GIT_INDEX_FILE": index]
        _ = PeerGit.run(["read-tree", "HEAD"], in: root, environment: env, timeout: 30)
        _ = PeerGit.run(["add", "-A"], in: root, environment: env, timeout: 60)
        let merged = PeerGit.run(
            ["apply", "--3way", "--binary", "--whitespace=nowarn"] + include, in: root, environment: env,
            input: Data(patch.utf8), timeout: 60)
        let conflicted = PeerGit.run(["diff", "--name-only", "--diff-filter=U"], in: root, environment: env, timeout: 30)
        let conflicts = conflicted.text.split(separator: "\n").map(String.init)
        if merged.succeeded || !conflicts.isEmpty {
            return Applied(applied: chosen.filter { !conflicts.contains($0) }, conflicts: conflicts, refused: nil)
        }
        return Applied(applied: [], conflicts: [], refused: merged.errors.isEmpty ? plain.errors : merged.errors)
    }
}

/// Why a peer step could not be taken, in words for the lead and the person alike.
enum PeerFailure: Error, Sendable, Equatable {
    case words(String)

    var words: String {
        switch self {
        case .words(let text): return text
        }
    }
}
