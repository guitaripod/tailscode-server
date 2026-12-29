import Crypto
import Foundation

/// A 3D model made ready for a chat, once, by the Blender on this machine, and kept.
///
/// A `.blend` is a program's own notes: nothing but Blender draws one. So Blender is run on it with
/// no window (`Scripts/model-view.py`) and leaves a picture of the model as it stands in its scene,
/// a USDZ and a GLB a device can turn, and what is in them: each object's own name, where the picture
/// was taken from, how big the model is in the world. Materials Blender works out as it renders,
/// which neither format carries, are painted onto pictures first. The model is only ever read, and
/// no script inside it runs.
///
/// A copy is named by what it was made from: a model kept on the `PictureShelf` by its bytes, so one
/// spoken of in three replies is made ready once, and any other by its path, size and time, since it
/// may lean on files beside it. Copies nobody has looked at in two weeks go, then the least recently
/// looked at until the folder holds at most `cap`.
actor ModelViews {
    static let shared = ModelViews()

    enum Failure: String, Error, Equatable {
        case noBlender = "no-blender"
        case empty
        case tooSlow = "too-slow"
        case unreadable
    }

    enum Format: String, Sendable {
        case usdz
        case glb

        /// Whether a file of this ending is what the viewer reads, and needs no Blender.
        func reads(_ path: String) -> Bool { ModelViews.ending(path) == rawValue }
    }

    /// What Blender left behind for one model.
    struct Made: Sendable {
        let model: String
        let still: String?
        let info: Info
    }

    struct Info: Codable, Sendable {
        struct Camera: Codable, Sendable {
            let from: [Double]
            let at: [Double]
            let up: [Double]
            let angle: Double
        }

        /// What lights the scene and what turns the light into colour, passed on as the converter said it.
        struct Light: Codable, Sendable {
            struct Lamp: Codable, Sendable {
                let at: [Double]
                let light: [Double]
                let width: Double
                let facing: [Double]?
                let cone: [Double]?
                let shadow: Bool?
            }

            let lamps: [Lamp]
            let room: [Double]
            let film: String
            let exposure: Double
        }

        var camera: Camera?
        var light: Light?
        var clear: Bool?
        var size: [Double]?
        var middle: [Double]?
        var still: String?
        var parts: Int?
        var triangles: Int?
        var thinned: Bool?
        var whole: Bool?
        var seconds: Double?
        var moment: Double?
        var backdrop: [Double]?
        var usdz: Int?
        var glb: Int?
        var names: [String: String]?
    }

    nonisolated static let kinds: Set<String> = [
        "blend", "usdz", "usd", "usda", "usdc", "glb", "gltf", "fbx", "obj", "stl", "ply",
    ]
    static let keep: TimeInterval = 14 * 86400
    static let cap = 1 << 30
    /// How long one model may keep the machine busy, and how many may at once.
    static let patience: TimeInterval = 150
    static let atOnce = 2
    /// Files past this are not made ready: no phone would turn what came of them.
    static let largest = 2 << 30

    private let directory: URL
    private let blender: @Sendable () -> [String]?
    private var running: [String: Task<Info, any Error>] = [:]
    private var failed: [String: Failure] = [:]
    private var seats = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var lastPrune: Date?

    init(
        directory: URL = MediaConvert.directory.deletingLastPathComponent()
            .appendingPathComponent("models", isDirectory: true),
        blender: @escaping @Sendable () -> [String]? = { Blender.command() }
    ) {
        self.directory = directory
        self.blender = blender
    }

    /// The copies to show of the model at `path`, making them the first time. `home` is the folder it
    /// was made in when `path` is a kept copy. A model that failed is not tried over each time a chat
    /// is opened, only when it is asked for `again`.
    func made(of path: String, home: String?, format: Format, again: Bool = false) async throws -> Made {
        guard let size = FileBrowsing.readableSize(path, cap: Self.largest) else { throw Failure.unreadable }
        guard let command = blender() else {
            guard format.reads(path) else { throw Failure.noBlender }
            return Made(model: path, still: nil, info: Info())
        }
        let stem = Self.stem(path: path, size: size, isKept: home != nil)
        if let info = held(stem), let made = made(stem, info, format) { return made }
        if again { failed[stem] = nil }
        do {
            if let failure = failed[stem] { throw failure }
            let info = try await make(stem, path: path, home: home, command: command)
            guard let made = made(stem, info, format) else { throw Failure.unreadable }
            return made
        } catch let failure as Failure where format.reads(path) && failure != .empty {
            return Made(model: path, still: nil, info: Info())
        }
    }

    /// Concurrent asks for one model share one run.
    private func make(_ stem: String, path: String, home: String?, command: [String]) async throws -> Info {
        if let underway = running[stem] { return try await underway.value }
        let task = Task<Info, any Error> { try await run(stem, path: path, home: home, command: command) }
        running[stem] = task
        defer { running[stem] = nil }
        do {
            return try await task.value
        } catch let failure as Failure {
            if failed.count > 512 { failed.removeAll() }
            failed[stem] = failure
            throw failure
        }
    }

    private func run(_ stem: String, path: String, home: String?, command: [String]) async throws -> Info {
        await sit()
        defer { rise() }
        CacheFolder(directory: directory, keep: Self.keep, cap: Self.cap).pruneIfDue(last: &lastPrune)
        let room = directory.appendingPathComponent("\(stem).\(UUID().uuidString.prefix(8)).part", isDirectory: true)
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: room) }
        let script = room.appendingPathComponent("model-view.py")
        try Data(PackageResources.model_view_py).write(to: script)
        let arguments =
            Array(command.dropFirst()) + [
                "-b", "--factory-startup", "--disable-autoexec", "-noaudio", "--python-exit-code", "3", "-P", script.path,
                "--", path, room.path,
            ] + (home.map { [$0] } ?? [])
        let ended = await CommandRunner.run(
            command[0], arguments, directory: nil, timeout: Self.patience, environment: ["TMPDIR": room.path],
            seat: "models")
        guard let info = Self.info(in: room), !ended.timedOut else {
            print("[models] \(path) could not be made ready (\(ended.exitCode)): \(CommandRunner.tail(ended.output, lines: 6))")
            throw Self.failure(ended)
        }
        try settle(stem, info, from: room)
        return info
    }

    /// Moves what was made into the folder, what it holds last, so a set that is listed is whole.
    private func settle(_ stem: String, _ info: Info, from room: URL) throws {
        let names = [info.still, info.usdz.map { _ in "model.usdz" }, info.glb.map { _ in "model.glb" }].compactMap { $0 }
        for name in names + ["info.json"] {
            let target = directory.appendingPathComponent("\(stem).\((name as NSString).pathExtension)")
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: room.appendingPathComponent(name), to: target)
        }
    }

    /// What is held of a model, all of it marked as looked at now so its parts grow old together, or
    /// nil when any of it has gone.
    private func held(_ stem: String) -> Info? {
        guard let info = Self.info(at: directory.appendingPathComponent("\(stem).json")) else { return nil }
        let endings =
            ["json"] + [info.still.map { ($0 as NSString).pathExtension }, info.usdz.map { _ in "usdz" }, info.glb.map { _ in "glb" }]
            .compactMap { $0 }
        for ending in endings {
            let path = directory.appendingPathComponent("\(stem).\(ending)").path
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
        }
        return info
    }

    private func made(_ stem: String, _ info: Info, _ format: Format) -> Made? {
        let model = directory.appendingPathComponent("\(stem).\(format.rawValue)").path
        guard FileManager.default.fileExists(atPath: model) else { return nil }
        let still = info.still.map { directory.appendingPathComponent("\(stem).\(($0 as NSString).pathExtension)").path }
        return Made(model: model, still: still, info: info)
    }

    private static func failure(_ ended: CommandResult) -> Failure {
        guard ended.launched else { return .noBlender }
        guard !ended.timedOut else { return .tooSlow }
        return ended.exitCode == emptyScene ? .empty : .unreadable
    }

    /// What the script ends with when nothing in the scene has a surface.
    private static let emptyScene: Int32 = 4

    private static func info(in room: URL) -> Info? { info(at: room.appendingPathComponent("info.json")) }

    private static func info(at url: URL) -> Info? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Info.self, from: data)
    }

    /// Bumped when what the script leaves behind changes, so what an older one made is made again.
    private static let version = 1

    nonisolated static func stem(path: String, size: Int, isKept: Bool) -> String {
        if isKept, let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) {
            let digest = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
            return "\(digest)-\(ending(path))-\(version)"
        }
        let changed = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return MediaConvert.stem("\(path)|\(size)|\(changed)") + "-\(version)"
    }

    nonisolated static func ending(_ path: String) -> String { (path as NSString).pathExtension.lowercased() }

    private func sit() async {
        if seats < Self.atOnce {
            seats += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func rise() {
        guard !waiting.isEmpty else {
            seats -= 1
            return
        }
        waiting.removeFirst().resume()
    }
}

/// Where this machine keeps Blender.
enum Blender {
    /// The command that starts it, its program first, or nil on a machine without it. Looked for each
    /// time, so installing it is all a person has to do.
    static func command() -> [String]? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let named = ProcessInfo.processInfo.environment["BRIDGE_BLENDER"], !named.isEmpty {
            return FileManager.default.isExecutableFile(atPath: named) ? [named] : nil
        }
        #if os(macOS)
            let places = [
                "/Applications/Blender.app/Contents/MacOS/Blender",
                "\(home)/Applications/Blender.app/Contents/MacOS/Blender", "/opt/homebrew/bin/blender",
                "/usr/local/bin/blender",
            ]
        #else
            let places = [
                "/snap/bin/blender",
                "\(home)/.local/share/Steam/steamapps/common/Blender/blender",
                "\(home)/.steam/steam/steamapps/common/Blender/blender",
            ]
        #endif
        if let found = Shell.which("blender") { return [found.path] }
        if let found = places.first(where: FileManager.default.isExecutableFile(atPath:)) { return [found] }
        return flatpak(home: home)
    }

    /// Blender from Flathub, let out to the files it is asked to read.
    private static func flatpak(home: String) -> [String]? {
        let id = "org.blender.Blender"
        guard let flatpak = Shell.which("flatpak"),
            ["/var/lib/flatpak/app/\(id)", "\(home)/.local/share/flatpak/app/\(id)"]
                .contains(where: FileManager.default.fileExists(atPath:))
        else { return nil }
        return [flatpak.path, "run", "--filesystem=host", id]
    }
}

struct ModelViewRequest: Decodable {
    let path: String
    /// The call that made the model or the message that names it, when it is to be shown as it stood
    /// then.
    let rev: String?
    let format: String?
    let again: Bool?
}

struct ModelViewAnswer: Encodable {
    let model: FileTicketAnswer
    let still: FileTicketAnswer?
    let clear: Bool?
    let camera: ModelViews.Info.Camera?
    let light: ModelViews.Info.Light?
    let size: [Double]?
    let middle: [Double]?
    let parts: Int?
    let triangles: Int?
    let thinned: Bool?
    let whole: Bool?
    let seconds: Double?
    let moment: Double?
    let backdrop: [Double]?
    let names: [String: String]?
}
