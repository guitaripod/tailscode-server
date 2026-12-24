import Foundation
import HTTPTypes
import Hummingbird

/// One thing a person chose in the app, in the app's own words, and when.
///
/// `value` is nothing this server reads: which icon a model wears means something to the apps alone, so
/// a choice made in a newer app reaches the next one whole through a server that has never heard of it.
/// Without a value the choice was taken back, which is kept as well: a device that was away would
/// otherwise bring it in again.
struct SharedChoice: Codable, Sendable, Equatable {
    var value: String?
    /// Milliseconds since 1970 by the clock of the device that chose, and always later than the choice
    /// it was made over, so a device whose clock is slow can still change its mind.
    var at: Int

    /// Whether this one stands over `other`. Two devices that chose in the same millisecond have to be
    /// settled alike by every server and every app, so the words decide.
    func stands(over other: SharedChoice) -> Bool {
        at != other.at ? at > other.at : (value ?? "") > (other.value ?? "")
    }
}

/// The choices a person's devices share, on shelves an app names (`icons`), each key on its own.
struct SharedChoiceLedger: Sendable, Equatable {
    static let shelfLimit = 16
    static let keyLimit = 500
    static let keyLength = 200
    static let valueLength = 4096
    /// The largest whole number every reader of JSON keeps exactly.
    static let latest = 1 << 53

    private(set) var shelves: [String: [String: SharedChoice]] = [:]

    init(shelves: [String: [String: SharedChoice]] = [:]) {
        self.shelves = shelves
    }

    static func isShelf(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40
            && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    private static func holds(_ key: String, _ choice: SharedChoice) -> Bool {
        !key.isEmpty && key.count <= keyLength && (choice.value?.utf8.count ?? 0) <= valueLength
            && (0...latest).contains(choice.at)
    }

    /// Folds a device's choices into a shelf, the later one standing key by key, so the order they
    /// arrive in never matters. Returns whether the shelf changed.
    @discardableResult
    mutating func merge(_ choices: [String: SharedChoice], into shelf: String) -> Bool {
        guard Self.isShelf(shelf), shelves[shelf] != nil || shelves.count < Self.shelfLimit else { return false }
        let before = shelves[shelf] ?? [:]
        var after = before
        for (key, choice) in choices where Self.holds(key, choice) {
            if let held = after[key], !choice.stands(over: held) { continue }
            after[key] = choice
        }
        after = Self.trimmed(after)
        guard after != before else { return false }
        shelves[shelf] = after
        return true
    }

    /// A shelf within its limit: what was taken back goes first, and the oldest before the newest.
    private static func trimmed(_ choices: [String: SharedChoice]) -> [String: SharedChoice] {
        guard choices.count > keyLimit else { return choices }
        let kept = choices.sorted {
            let (lhs, rhs) = ($0.value.value != nil, $1.value.value != nil)
            if lhs != rhs { return lhs }
            return $0.value.at != $1.value.at ? $0.value.at > $1.value.at : $0.key < $1.key
        }
        return Dictionary(uniqueKeysWithValues: kept.prefix(keyLimit).map { ($0.key, $0.value) })
    }
}

/// Keeps the ledger, on disk in one small file, and says when a shelf changed.
actor SharedChoiceStore {
    private let url: URL
    private var ledger: SharedChoiceLedger
    private var changed: (@Sendable () -> Void)?

    init(url: URL) {
        self.url = url
        let stored = (try? Data(contentsOf: url))
            .flatMap { try? JSONCoding.decoder.decode([String: [String: SharedChoice]].self, from: $0) }
        ledger = SharedChoiceLedger(shelves: stored ?? [:])
    }

    func observe(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }

    func shelf(_ name: String) -> [String: SharedChoice] { ledger.shelves[name] ?? [:] }

    /// Folds these in and answers the shelf as it stands now.
    func merge(_ choices: [String: SharedChoice], into shelf: String) -> [String: SharedChoice] {
        if ledger.merge(choices, into: shelf) {
            write()
            changed?()
        }
        return self.shelf(shelf)
    }

    private func write() {
        guard let data = try? JSONCoding.stableEncoder.encode(ledger.shelves) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// `GET /choices/:shelf` answers a shelf and `PATCH /choices/:shelf` folds a device's own copy in and
/// answers the same, so one request both tells and asks. Every other device hears `choices` on
/// `/stream` when something changed.
func registerChoiceRoutes(_ router: Router<BridgeRequestContext>, choices: SharedChoiceStore) {
    router.get("choices/:shelf") { _, context in
        jsonResponse(await choices.shelf(context.parameters.get("shelf") ?? ""))
    }

    router.patch("choices/:shelf") { request, context in
        guard let shelf = context.parameters.get("shelf"), SharedChoiceLedger.isShelf(shelf),
            let body = try? await decodeBody([String: SharedChoice].self, request, limit: 4 << 20)
        else { return jsonResponse(["error": "bad request"], status: .badRequest) }
        return jsonResponse(await choices.merge(body, into: shelf))
    }
}
