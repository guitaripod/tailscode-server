import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// The icon a project wears in a list: the app icon it ships, cut down to a few kilobytes.
///
/// A list names an icon by an id made of the picture it came from, so a client asks for each once
/// and keeps it, and an icon that was redrawn is another id. Looking for one walks the project's
/// folders, which happens beside the list: a project nobody has looked at yet has none, and gets it
/// at a later sweep. Copies can always be made again and are kept in a bounded folder.
final class ProjectIcons: @unchecked Sendable {
    /// Three times the points the largest list draws one at.
    static let side = 96
    private static let looksAgainAfter: TimeInterval = 3 * 3600
    private static let most = 512

    private struct Found {
        var id: String?
        var at: Date
    }

    private let home: String
    private let directory: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "tailscode.project-icons", qos: .utility)
    private var found: [String: Found] = [:]
    private var sources: [String: String] = [:]
    private var asked: Set<String> = []
    private var lastPrune: Date?

    init(home: String, directory: URL = ProjectIcons.folder) {
        self.home = home
        self.directory = directory
    }

    static var folder: URL {
        MediaConvert.directory.deletingLastPathComponent().appendingPathComponent("project-icons", isDirectory: true)
    }

    /// The id of the icon of the project `path` belongs to, when it is known to have one.
    func icon(for path: String) -> String? {
        let (id, isDue) = lock.withLock {
            let known = found[path]
            let isStale = known.map { Date().timeIntervalSince($0.at) > Self.looksAgainAfter } ?? true
            return (known?.id, isStale && asked.insert(path).inserted)
        }
        if isDue { queue.async { self.look(for: path) } }
        return id
    }

    /// The bytes of an icon a list named, made again when its copy has been let go.
    func data(_ id: String) async -> Data? {
        guard !id.isEmpty, id.count <= 64, id.allSatisfy(\.isHexDigit) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.read(id)) }
        }
    }

    private func read(_ id: String) -> Data? {
        let copy = directory.appendingPathComponent(id + ".png")
        if !FileManager.default.fileExists(atPath: copy.path) {
            guard let source = lock.withLock({ sources[id] }), Self.cut(source, to: copy) else { return nil }
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
        return try? Data(contentsOf: copy)
    }

    func look(for path: String) {
        let project = ProjectFinder(home: home).project(of: path)
        let source = project.flatMap { Self.source(in: $0) }
        let id = source.flatMap(Self.id)
        var isMade = false
        if let id, let source {
            let copy = directory.appendingPathComponent(id + ".png")
            isMade = FileManager.default.fileExists(atPath: copy.path) || Self.cut(source, to: copy)
        }
        lock.withLock {
            if found.count >= Self.most { found.removeAll() }
            found[path] = Found(id: isMade ? id : nil, at: Date())
            if isMade, let id, let source { sources[id] = source }
            asked.remove(path)
        }
        CacheFolder(directory: directory, keep: 30 * 86_400, cap: 16 << 20).pruneIfDue(last: &lastPrune)
    }

    private static func id(of source: String) -> String? {
        guard let facts = WorkScan.facts(source) else { return nil }
        let words = "\(source)|\(facts.size)|\(Int(facts.modified.timeIntervalSince1970))|\(side)"
        return SHA256.hash(data: Data(words.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func cut(_ source: String, to copy: URL) -> Bool {
        let files = FileManager.default
        try? files.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = copy.path + ".part.png"
        try? files.removeItem(atPath: partial)
        let sips = "/usr/bin/sips"
        if files.isExecutableFile(atPath: sips) {
            _ = Shell.runCapturingErrors(
                sips, ["-Z", "\(side)", "-s", "format", "png", source, "--out", partial], timeout: 30)
        } else if let ffmpeg = MediaConvert.ffmpeg() {
            _ = Shell.runCapturingErrors(
                ffmpeg,
                MediaPreview.ffmpegArguments(source: source, target: partial, fit: side, format: "png"), timeout: 30)
        } else if let size = WorkScan.facts(source)?.size, size <= 64 << 10 {
            try? files.copyItem(atPath: source, toPath: partial)
        }
        guard let size = WorkScan.facts(partial)?.size, size > 0 else { return false }
        return rename(partial, copy.path) == 0
    }

    /// The picture that stands for a project: its app icon, else the icon it installs on a Linux
    /// desktop, else a picture named as one. A repository of several projects has none of its own.
    static func source(in project: Project) -> String? {
        if project.path == project.repository, !ProjectFinder.hasManifest(project.path) { return nil }
        var best: (path: String, worth: Int)?
        var folders: [(path: String, depth: Int)] = [(project.path, 0)]
        var next = 0
        var seen = 0
        while next < folders.count, seen < 30_000 {
            let (folder, depth) = folders[next]
            next += 1
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() {
                seen += 1
                let path = folder + "/" + name
                if name.lowercased().hasSuffix(".png") {
                    let worth = worth(of: String(path.dropFirst(project.path.count)))
                    guard worth > best?.worth ?? 0, isSquare(path) else { continue }
                    best = (path, worth)
                } else if depth < 8, !name.hasPrefix("."), !ProjectFinder.fetched.contains(name),
                    WorkScan.facts(path)?.isDirectory == true, WorkScan.facts(path + "/.git") == nil
                {
                    folders.append((path, depth + 1))
                }
            }
        }
        return best?.path
    }

    /// Folders a project keeps its own icon in. One called `icon` anywhere else is as likely another
    /// app's: a site has a picture for each app it shows.
    private static let homes: Set<String> = [
        "", "/", "icon", "icons", "asset", "assets", "brand", "branding", "resources", "public", "static", "images",
        "img", "out", "ui", "app", "logo", "media", "res",
    ]

    /// How surely a picture is the project's own icon, from where it stands and what it is called.
    static func worth(of path: String) -> Int {
        let lower = path.lowercased()
        let name = ((lower as NSString).lastPathComponent as NSString).deletingPathExtension
        guard !["dark", "tinted", "mono", "clear"].contains(where: name.contains) else { return 0 }
        let isElsewhere = ["watch", "/tv", "/mac", "test", "example", "demo", "template"].contains(where: lower.contains)
        if lower.contains("/appicon.appiconset/") { return isElsewhere ? 80 : 100 }
        if lower.contains("/hicolor/"), lower.contains("/apps/") { return lower.contains("/256x256/") ? 71 : 70 }
        let plain = name.replacingOccurrences(of: "[-_ ]?[0-9]+(x[0-9]+)?$", with: "", options: .regularExpression)
        guard ["appicon", "app-icon", "app_icon", "icon"].contains(plain) else { return 0 }
        let folder = (((lower as NSString).deletingLastPathComponent) as NSString).lastPathComponent
        guard homes.contains(folder), !lower.contains("screenshot") else { return 0 }
        return (plain == "icon" ? 40 : 50) - (isElsewhere ? 20 : 0)
    }

    /// Whether a PNG is square and large enough to be drawn as an icon, from its first bytes.
    private static func isSquare(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 24), head.count == 24, head[1...3].elementsEqual("PNG".utf8)
        else { return false }
        func number(_ at: Int) -> Int { head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        return number(16) == number(20) && number(16) >= 64
    }
}

/// What a list says about where a conversation works: the project it turned out to be about when it
/// was given no folder, and the icon of whichever project it is.
struct PlaceStamp: Sendable {
    let ledger: PlaceLedger
    let icons: ProjectIcons

    func stamping(_ summaries: [SessionSummary], places: [String: WorkedPlace]) -> [SessionSummary] {
        summaries.map { summary in
            var stamped = summary
            let isUnplaced = ledger.says(nothing: summary.directory)
            stamped.workedIn = isUnplaced ? summary.workedIn ?? places[summary.id] : nil
            stamped.projectIcon = (stamped.workedIn?.path ?? (isUnplaced ? nil : summary.directory))
                .flatMap(icons.icon)
            return stamped
        }
    }
}

/// `GET /projects/icon/:id`: an icon a list named. Its id is made of the picture, so an answer never
/// goes stale and a client may keep it for good.
func registerProjectRoutes<Context: RequestContext>(_ router: Router<Context>, icons: ProjectIcons) {
    router.get("projects/icon/:id") { _, context in
        guard let id = context.parameters.get("id"), let data = await icons.data(String(id)) else {
            return jsonResponse(["error": "no such icon"], status: .notFound)
        }
        var headers = HTTPFields()
        headers[.contentType] = "image/png"
        headers[.cacheControl] = "private, max-age=31536000, immutable"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}
