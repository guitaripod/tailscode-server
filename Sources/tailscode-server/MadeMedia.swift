import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// The pictures, videos and songs a tool call wrote, proved by the disk rather than by the words.
///
/// An agent asked to change a picture runs a command and says it saved the result, and the person
/// on a phone sees a sentence and no picture: the app shows a file only when the reply names its
/// path, and a reply does not always. The call itself names the file: the file tool's path, the
/// output a command was told to write, the path a script printed. A named media file counts as
/// made by the call when the disk last changed it while the call ran, so an input the command
/// only read is never shown, a file rewritten by a later call belongs to that later call, and a
/// moved one still counts because a rename changes the file's status time.
enum MadeMedia {
    /// How far a file's time may sit outside the call: a transcript stamps a line when it is
    /// written, not when the tool touched the disk.
    static let slack: TimeInterval = 2
    /// The most files one call shows. A command that cuts a hundred frames named them by pattern,
    /// and a list of them is a gallery nobody asked for.
    static let most = 8
    /// How much of a call's output is read for paths it printed.
    static let outputLimit = 16_384

    /// Tools that look and never write: their paths are things read, not things made.
    static let readers: Set<String> = [
        "Read", "Glob", "Grep", "LS", "WebFetch", "WebSearch", "TodoWrite", "Task", "Agent",
        "ToolSearch", "Skill", "AskUserQuestion", "ExitPlanMode", "BashOutput", "KillShell",
        "KillBash", "TaskOutput", "TaskStop",
    ]

    /// The media files a finished call made, newest-named last, or nil when it made none.
    static func files(
        tool name: String, input: String, output: String?, cwd: String?, toolID: String,
        from start: Date, to end: Date
    ) -> [FileRef]? {
        guard !readers.contains(name) else { return nil }
        let candidates = paths(input: input, output: output, cwd: cwd)
        guard !candidates.isEmpty else { return nil }
        let earliest = start.addingTimeInterval(-slack).timeIntervalSince1970
        let latest = end.addingTimeInterval(slack).timeIntervalSince1970
        var made: [FileRef] = []
        for path in candidates {
            guard let mime = mime(of: path), let changed = changedAt(path),
                changed >= earliest, changed <= latest
            else { continue }
            made.append(
                FileRef(
                    path: path, mime: mime, filename: (path as NSString).lastPathComponent,
                    url: url(path: path, toolID: toolID)))
            if made.count == most { break }
        }
        return made.isEmpty ? nil : made
    }

    /// Every absolute media path the call's input names, relative ones read against the folder it
    /// ran in, then the absolute ones its output printed, each once.
    static func paths(input: String, output: String?, cwd: String?) -> [String] {
        var found: [String] = []
        var seen = Set<String>()
        func keep(_ word: Substring, relative: Bool) {
            guard let path = resolved(word, cwd: relative ? cwd : nil), seen.insert(path).inserted
            else { return }
            found.append(path)
        }
        for text in strings(inJSON: input) {
            for word in words(in: text) { keep(word, relative: true) }
        }
        if let output {
            for word in words(in: output.prefix(outputLimit)) { keep(word, relative: false) }
        }
        return found
    }

    /// The string values anywhere in a call's input, which is where a tool is told what to write:
    /// a file tool's path, a command's words, an MCP tool's `output` or `filename`.
    private static func strings(inJSON input: String) -> [String] {
        guard let data = input.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return [input] }
        var found: [String] = []
        func walk(_ value: Any) {
            if let string = value as? String {
                found.append(string)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            } else if let dictionary = value as? [String: Any] {
                dictionary.values.forEach(walk)
            }
        }
        walk(object)
        return found
    }

    private static let separators: Set<Character> = [
        " ", "\t", "\n", "\r", "\"", "'", "`", "=", ",", ";", "(", ")", "[", "]", "{", "}", "|",
        "&", "<", ">",
    ]

    private static func words<S: StringProtocol>(in text: S) -> [Substring] {
        Substring(text).split(whereSeparator: { separators.contains($0) })
    }

    /// The path a word names, standardized, or nil when it is not a media file's name: a glob, a
    /// pattern for numbered frames, a URL, or a relative name with no folder to read it in.
    private static func resolved(_ word: Substring, cwd: String?) -> String? {
        var raw = String(word)
        while let last = raw.last, ".:!?".contains(last) { raw.removeLast() }
        guard raw.count > 2, raw.count <= 1024, mime(of: raw) != nil,
            !raw.contains("://"), !raw.contains(where: { "*?%$\\".contains($0) })
        else { return nil }
        let absolute: String
        if raw.hasPrefix("/") {
            absolute = raw
        } else if raw.hasPrefix("~/") {
            absolute = NSHomeDirectory() + raw.dropFirst()
        } else if let cwd, !raw.hasPrefix("-") {
            absolute = (cwd as NSString).appendingPathComponent(raw)
        } else {
            return nil
        }
        return (absolute as NSString).standardizingPath
    }

    /// When the disk last changed a regular, non-empty file: its contents or, for a file moved or
    /// copied into place with its old times, its status.
    private static func changedAt(_ path: String) -> TimeInterval? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else {
            return nil
        }
        #if canImport(Darwin)
            let modified = info.st_mtimespec
            let status = info.st_ctimespec
        #else
            let modified = info.st_mtim
            let status = info.st_ctim
        #endif
        let seconds = { (spec: timespec) in
            TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000
        }
        return max(seconds(modified), seconds(status))
    }

    /// The same address a client builds for a file a reply names, carrying the call's id so a
    /// file made again by a later call is a new address and never the picture already cached.
    static func url(path: String, toolID: String) -> String? {
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: unreserved),
            let rev = toolID.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { return nil }
        return "/files/raw?path=\(encoded)&rev=\(rev)"
    }

    static func mime(of path: String) -> String? {
        guard let dot = path.lastIndex(of: "."), path.index(after: dot) < path.endIndex else {
            return nil
        }
        let ext = path[path.index(after: dot)...].lowercased()
        guard !ext.contains("/") else { return nil }
        return types[ext]
    }

    private static let types: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "webp": "image/webp", "heic": "image/heic", "heif": "image/heif", "avif": "image/avif",
        "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff",
        "mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime", "webm": "video/webm",
        "mkv": "video/x-matroska",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav",
        "flac": "audio/flac", "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg",
        "aif": "audio/aiff", "aiff": "audio/aiff", "caf": "audio/x-caf",
    ]

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
