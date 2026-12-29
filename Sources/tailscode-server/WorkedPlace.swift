import Foundation

/// The project a conversation nobody pointed anywhere turned out to be about, as a list says it.
struct WorkedPlace: Codable, Sendable, Equatable {
    var path: String
    var name: String
    /// How many other projects it worked in nearly as much. Absent when there are none.
    var others: Int?
}

/// How much a conversation did in each project, counted from what its tools were pointed at.
///
/// A change to a file says more than a command that names one, and a command more than a read. What
/// was done long ago fades, so a conversation that moves on to another project is filed under it,
/// but only once the other is clearly ahead: a name in a list must not go back and forth.
struct PlaceTally: Codable, Sendable, Equatable {
    private struct Score: Codable, Sendable, Equatable {
        var project: Project
        var points: Double
    }

    private var scores: [String: Score] = [:]
    private(set) var leader: String?

    static let change = 5.0
    static let command = 2.0
    static let read = 1.0

    /// What is left of a point after one more call: half of it after about fifty.
    private static let fade = 0.986
    /// The least that names a conversation: one command, or two reads.
    private static let enough = 1.9
    /// How far ahead another project has to be before it takes the name.
    private static let ahead = 1.5
    /// How near the first another project has to be to be counted beside it.
    private static let beside = 0.6
    /// The share of a repository's points one project in it needs to speak for all of them.
    private static let speaks = 0.25

    mutating func add(_ found: [Project: Double], backgrounds: Set<String>) {
        guard !found.isEmpty else { return }
        for key in scores.keys { scores[key]?.points *= Self.fade }
        scores = scores.filter { $0.value.points > 0.05 }
        for (project, points) in found {
            scores[project.path, default: Score(project: project, points: 0)].points += points
        }
        leader = lead(backgrounds: backgrounds).first?.project.path
    }

    /// This conversation's own count with those of the agents it sent out.
    func joined(with others: [PlaceTally]) -> PlaceTally {
        var whole = self
        for other in others {
            for (key, score) in other.scores {
                whole.scores[key, default: Score(project: score.project, points: 0)].points += score.points
            }
        }
        return whole
    }

    func place(backgrounds: Set<String>) -> WorkedPlace? {
        let order = lead(backgrounds: backgrounds)
        guard let first = order.first else { return nil }
        let others = order.dropFirst().count { $0.points >= first.points * Self.beside }
        return WorkedPlace(path: first.project.path, name: first.project.name, others: others == 0 ? nil : others)
    }

    /// The projects that count, the one that names the conversation first.
    private func lead(backgrounds: Set<String>) -> [Score] {
        let foreground = scores.values.filter { !backgrounds.contains($0.project.repository) }
        let all = foreground.isEmpty ? Array(scores.values) : foreground
        var counted = all.filter { score in
            score.project.path != score.project.repository
                || !all.contains {
                    $0.project.repository == score.project.repository && $0.project.path != score.project.path
                        && $0.points >= score.points * Self.speaks
                }
        }
        counted.sort { ($0.points, $1.project.path) > ($1.points, $0.project.path) }
        guard let best = counted.first, best.points >= Self.enough else { return [] }
        if let held = counted.firstIndex(where: { $0.project.path == leader }), held > 0,
            counted[held].points * Self.ahead >= best.points
        {
            counted.insert(counted.remove(at: held), at: 0)
        }
        return counted
    }
}

/// Which paths one call of a tool was pointed at, and what each is worth.
enum PlaceReading {
    private static let pathKeys = ["file_path", "filePath", "notebook_path", "path"]
    private static let folderKeys = ["workdir", "cwd"]
    private static let commandKeys = ["command", "cmd", "patchText", "patch"]
    private static let longest = 20_000

    /// - Parameters:
    ///   - folder: where the call ran.
    ///   - standing: the folder every conversation without one is run in, which says nothing.
    static func paths(
        tool: String, input: [String: Any], folder: String?, standing: Set<String>, home: String
    ) -> [(path: String, points: Double)] {
        let name = tool.lowercased()
        let changes = ["edit", "write", "patch"].contains { name.contains($0) } && !name.contains("todo")
        let place = folderKeys.lazy.compactMap { input[$0] as? String }.first ?? folder
        var found: [(String, Double)] = []
        for key in pathKeys {
            guard let raw = input[key] as? String, !raw.isEmpty else { continue }
            guard let whole = whole(raw, in: place, home: home) else { continue }
            found.append((whole, changes ? PlaceTally.change : PlaceTally.read))
        }
        for key in commandKeys {
            guard let command = input[key] as? String else { continue }
            for word in words(in: String(command.prefix(longest)), folder: place, home: home) {
                found.append((word, changes ? PlaceTally.change : PlaceTally.command))
            }
            if let place, !standing.contains(place) { found.append((place, PlaceTally.command)) }
        }
        return found
    }

    /// The absolute paths a command names, and the folders it steps into.
    static func words(in command: String, folder: String?, home: String) -> [String] {
        var found: [String] = []
        var steps = false
        for piece in command.split(whereSeparator: { " \t\n\"'`;|&()<>=,{}[]:*".contains($0) }) {
            let word = String(piece)
            if word == "cd" || word == "-C" {
                steps = true
                continue
            }
            let isPath = word.hasPrefix("/") || word.hasPrefix("~/") || word.hasPrefix("$HOME/")
            if isPath || steps, let whole = whole(word, in: folder, home: home) { found.append(whole) }
            steps = false
        }
        return found
    }

    private static func whole(_ raw: String, in folder: String?, home: String) -> String? {
        if raw.hasPrefix("/") { return raw }
        if raw.hasPrefix("~/") { return home + raw.dropFirst(1) }
        if raw.hasPrefix("$HOME/") { return home + raw.dropFirst(5) }
        guard !raw.hasPrefix("$"), !raw.hasPrefix("~"), !raw.hasPrefix("-") else { return nil }
        return folder.map { $0 + "/" + raw }
    }
}
