import Foundation

/// How far a horizon has come, as one number the machine reads by itself: a command, and which
/// number of what it prints counts. Read every day whether or not a round runs, so the line a
/// person looks at is measured and never reported.
struct HorizonMeasure: Codable, Sendable, Equatable {
    var command: String
    /// What the number counts, in the person's words: "first downloads a day".
    var label: String?
    var unit: String?
    /// Which number of the output is meant; its first group where it has one. The last number
    /// printed without it.
    var pattern: String?
    var directory: String?
    /// A number that should fall, such as a loading time.
    var lowerIsBetter: Bool?
    /// Seconds the command is given.
    var timeout: Int?

    static let defaultTimeout = 15 * 60
    static let anyNumber = #"-?[0-9]+(?:\.[0-9]+)?"#

    /// Whether `value` is at the target or past it.
    func meets(_ target: Double, with value: Double) -> Bool {
        lowerIsBetter == true ? value <= target : value >= target
    }
}

struct HorizonReading: Codable, Sendable, Equatable {
    var at: Date
    var value: Double
}

/// Something a horizon needs from the person before it can go on with one of its roads. It waits
/// without stopping the rest of the work.
struct HorizonAsk: Codable, Sendable, Equatable {
    var id: String
    /// The round that asked.
    var round: Int
    var text: String
    var choices: [String]
    var askedAt: Date
    var answer: String?
    var answeredAt: Date?
    /// The round whose brief carried the answer. An answer may be changed until then.
    var readIn: Int?

    var isOpen: Bool { answer == nil }
}

/// A word from the person to the next round.
struct HorizonNote: Codable, Sendable, Equatable {
    var id: String
    var text: String
    var at: Date
    var readIn: Int?
}

/// One wake of a horizon: a fresh conversation that read where things stood, did what moved them
/// most and left a report.
struct HorizonRound: Codable, Sendable, Equatable {
    var number: Int
    /// `clock`, `person`, `answer` (the person answered what it had asked), `target` (the measure
    /// met the target) or `date` (the date has come).
    var cause: String
    var startedAt: Date
    var endedAt: Date?
    var sessionID: String?
    /// `running`, `reported`, `quiet` (nothing worth telling) or `failed`.
    var outcome: String
    var headline: String?
    var did: [String]?
    var learned: [String]?
    var next: String?
    /// The measure as the round began.
    var value: Double?
    var failure: String?
    /// False while the devices have not been told of it, which waits for the morning.
    var told: Bool?
}

/// A goal that takes weeks, kept by this machine: what it should come to, how that is measured, by
/// when, how often an agent wakes to work on it, and what that agent may do without asking.
struct Horizon: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var hue: String
    var goal: String
    /// What it may do by itself and what it asks first.
    var charter: String
    var directory: String?
    var model: String?
    var effort: String?
    var measure: HorizonMeasure?
    /// The measure when the horizon began.
    var start: Double?
    var target: Double?
    var by: Date?
    var rule: ScheduleRule
    var timeZone: String
    /// `active`, `paused`, `reached` or `ended`.
    var state: String
    var stateAt: Date
    var next: Date?
    /// A round asked for outside the clock, and why.
    var wakeAt: Date?
    var wakeCause: String?
    var createdAt: Date
    var updatedAt: Date
    var asks: [HorizonAsk]
    var notes: [HorizonNote]
    /// Why the measure could not be read the last time, until it can be.
    var measureFailure: String?

    static let states: Set<String> = ["active", "paused", "reached", "ended"]
    var openAsks: [HorizonAsk] { asks.filter(\.isOpen) }
}

/// A horizon as it is served: what it is, where it stands and what its latest rounds said.
struct HorizonView: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var hue: String
    var goal: String
    var charter: String
    var directory: String?
    var model: String?
    var effort: String?
    var measure: HorizonMeasure?
    var start: Double?
    var target: Double?
    var by: Date?
    var rule: ScheduleRule
    var timeZone: String
    var state: String
    var stateAt: Date
    var next: Date?
    var createdAt: Date
    var updatedAt: Date
    /// Open ones first, then those answered lately.
    var asks: [HorizonAsk]
    /// What the person said that no round has read yet.
    var notes: [HorizonNote]
    var measureFailure: String?
    var measuring: Bool?
    var readings: [HorizonReading]
    /// The latest rounds, newest first.
    var rounds: [HorizonRound]
    var roundCount: Int
    var running: HorizonRound?
    var notebookPath: String
    var notebookAt: Date?
}

struct HorizonNotebook: Codable, Sendable, Equatable {
    var path: String
    var text: String
    var updatedAt: Date?
}

struct HorizonDraft: Codable, Sendable {
    var name: String?
    var hue: String? = nil
    var goal: String
    var charter: String? = nil
    var directory: String? = nil
    var model: String? = nil
    var effort: String? = nil
    var measure: HorizonMeasure? = nil
    var start: Double? = nil
    var target: Double? = nil
    var by: Date? = nil
    var rule: ScheduleRule? = nil
    var timeZone: String? = nil
    /// What the measure said on earlier days, where the person knows.
    var readings: [HorizonReading]? = nil
    /// What the first round should already know.
    var notebook: String? = nil
    /// Wakes the first round at once rather than when the clock says. Yes unless it says no.
    var wake: Bool? = nil
}

/// A change to a horizon. An empty text takes the thing away.
struct HorizonPatch: Codable, Sendable {
    var name: String? = nil
    var hue: String? = nil
    var goal: String? = nil
    var charter: String? = nil
    var directory: String? = nil
    var model: String? = nil
    var effort: String? = nil
    var measure: HorizonMeasure? = nil
    var target: Double? = nil
    var by: Date? = nil
    var rule: ScheduleRule? = nil
    var timeZone: String? = nil
    var state: String? = nil
    /// Names of the things taken away: `measure`, `target`, `by`.
    var clear: [String]? = nil
}

struct HorizonWord: Codable, Sendable {
    var text: String
    /// Wakes a round for it now rather than leaving it for the next one.
    var wake: Bool? = nil
}

struct HorizonAnswer: Codable, Sendable {
    var answer: String
    var wake: Bool? = nil
}

struct HorizonTrial: Codable, Sendable {
    var measure: HorizonMeasure
    var directory: String? = nil
}

/// What a measure said when it was tried.
struct HorizonTrialResult: Codable, Sendable, Equatable {
    var value: Double?
    var failure: String?
    var output: String?
    var seconds: Double
}

enum HorizonError: Error, CustomStringConvertible {
    case unknown
    case busy
    case invalid(String)

    var description: String {
        switch self {
        case .unknown: return "There is no such horizon on this machine."
        case .busy: return "A round is already at work."
        case .invalid(let why): return why
        }
    }
}
