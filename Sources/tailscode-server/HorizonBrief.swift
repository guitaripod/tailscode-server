import Foundation

/// What a round is handed: the goal and how far it has come, the rules it works under, what the
/// person said since the last round, what the rounds before it did, the notebook they keep, and
/// how the round ends. It is the whole of what carries over, since every round is a conversation
/// of its own.
enum HorizonBrief {
    static let notebookLimit = 16_000
    static let roundsShown = 8
    static let readingsShown = 14

    struct Inputs: Sendable {
        var horizon: Horizon
        var number: Int
        var cause: String
        var readings: [HorizonReading]
        /// Newest first.
        var rounds: [HorizonRound]
        var notes: [HorizonNote]
        var answers: [HorizonAsk]
        var notebookPath: String
        var notebook: String
        var now: Date
    }

    static func text(_ inputs: Inputs) -> String {
        let horizon = inputs.horizon
        let zone = TimeZone(identifier: horizon.timeZone) ?? .current
        var parts = [opening(inputs, zone: zone), "## Goal\n\(horizon.goal)"]
        if let measured = measured(inputs, zone: zone) { parts.append(measured) }
        if !horizon.charter.isEmpty { parts.append("## Your rules\n\(horizon.charter)") }
        if let said = said(inputs, zone: zone) { parts.append(said) }
        if let open = open(inputs, zone: zone) { parts.append(open) }
        if let past = past(inputs, zone: zone) { parts.append(past) }
        parts.append(notebook(inputs))
        parts.append(ending(inputs))
        return parts.joined(separator: "\n\n")
    }

    private static func opening(_ inputs: Inputs, zone: TimeZone) -> String {
        let horizon = inputs.horizon
        var text = """
            This is round \(inputs.number) of "\(horizon.name)", a horizon Tailscode keeps on this machine: a goal \
            that takes weeks, worked on by rounds that wake by themselves. Each round is a fresh conversation. \
            Nobody is watching this one, so do not ask anything in the middle of it: decide, do the work, and \
            put what only the person can decide into the report at the end. It is \(day(inputs.now, zone, time: true)).
            """
        switch inputs.cause {
        case "person": text += " The person started this round."
        case "answer": text += " The person answered what you had asked, so this round goes on from there."
        case "target":
            text += " The measure has met the target. Find out whether that is real and will hold, and say so in the report."
        case "date":
            text += " The date has come. This is the last round: say what was reached, what was not and why, and what should go on."
        default: break
        }
        return text
    }

    private static func measured(_ inputs: Inputs, zone: TimeZone) -> String? {
        let horizon = inputs.horizon
        guard let measure = horizon.measure else {
            return horizon.by.map { "## How far it is\n\(span(inputs, by: $0, zone: zone))" }
        }
        var lines = ["## How far it is", "Measured by the machine, not by you: \(measure.label ?? "the number this command prints")."]
        let unit = measure.unit.map { " \($0)" } ?? ""
        var facts: [String] = []
        if let now = inputs.readings.last { facts.append("now \(number(now.value))\(unit)") }
        if let start = horizon.start { facts.append("\(number(start)) at the start on \(day(horizon.createdAt, zone))") }
        if let target = horizon.target { facts.append("target \(number(target))") }
        if !facts.isEmpty { lines.append(facts.joined(separator: ", ") + ".") }
        if let by = horizon.by { lines.append(span(inputs, by: by, zone: zone)) }
        let recent = inputs.readings.suffix(readingsShown)
        if recent.count > 1 {
            lines.append("Lately: " + recent.map { "\(day($0.at, zone)) \(number($0.value))" }.joined(separator: ", ") + ".")
        }
        lines.append("The command is `\(measure.command)`. Do not change what it counts to make the number better.")
        if let failure = horizon.measureFailure { lines.append("It could not be read this time: \(failure)") }
        return lines.joined(separator: "\n")
    }

    private static func span(_ inputs: Inputs, by: Date, zone: TimeZone) -> String {
        let calendar = Scheduler.calendar(zone)
        let days = { (from: Date, to: Date) in
            calendar.dateComponents([.day], from: calendar.startOfDay(for: from), to: calendar.startOfDay(for: to)).day ?? 0
        }
        let whole = max(days(inputs.horizon.createdAt, by), 1)
        return "Day \(days(inputs.horizon.createdAt, inputs.now) + 1) of \(whole), until \(day(by, zone))."
    }

    private static func said(_ inputs: Inputs, zone: TimeZone) -> String? {
        guard !inputs.notes.isEmpty || !inputs.answers.isEmpty else { return nil }
        var lines = ["## What the person said since the last round"]
        for ask in inputs.answers { lines.append("- You asked: \(ask.text) They answered: \(ask.answer ?? "")") }
        for note in inputs.notes { lines.append("- \(day(note.at, zone)): \(note.text)") }
        return lines.joined(separator: "\n")
    }

    private static func open(_ inputs: Inputs, zone: TimeZone) -> String? {
        let open = inputs.horizon.openAsks
        guard !open.isEmpty else { return nil }
        let lines = open.map { "- \($0.id), since \(day($0.askedAt, zone)): \($0.text)" }
        return """
            ## Still waiting for an answer
            \(lines.joined(separator: "\n"))
            Do not ask these again; go on with what does not need them. Write `Withdraw: \(open[0].id)` in the \
            report when one no longer matters.
            """
    }

    private static func past(_ inputs: Inputs, zone: TimeZone) -> String? {
        let past = inputs.rounds.filter { $0.outcome != "running" }.prefix(roundsShown)
        guard !past.isEmpty else { return nil }
        var lines = ["## The rounds before (newest first)"]
        for round in past {
            var line = "- Round \(round.number), \(day(round.startedAt, zone))"
            if let value = round.value { line += " at \(number(value))" }
            line += ": \(round.headline ?? round.failure.map { "failed, \($0)" } ?? round.outcome)"
            if let did = round.did, !did.isEmpty { line += " Did: \(did.joined(separator: " · "))" }
            if let next = round.next { line += " Next: \(next)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func notebook(_ inputs: Inputs) -> String {
        let text = inputs.notebook.trimmingCharacters(in: .whitespacesAndNewlines)
        let opening = """
            ## Your notebook
            \(inputs.notebookPath) is yours: one Markdown file every round reads and rewrites. Keep there the plan, \
            what is being tried now and the day it is judged, and what has been learned with its numbers. Before the \
            round ends, bring it up to date; take out what no longer holds and keep it under 200 lines.
            """
        guard !text.isEmpty else { return opening + "\nIt is empty: this round writes the first plan." }
        guard text.count > notebookLimit else { return opening + "\n\n<notebook>\n\(text)\n</notebook>" }
        return opening + "\n\n<notebook>\n\(text.prefix(notebookLimit))\n</notebook>\nIt goes on in the file; read the rest there."
    }

    private static func ending(_ inputs: Inputs) -> String {
        """
        ## How a round goes
        Look at where things stand, judge what has come due, then do the one thing that moves the goal most. One \
        change at a time where changes are measured, so its effect can be told. Waiting is allowed: when something \
        is running and it is too early to judge, say so and stop.

        End with this report, as the last lines of your final answer, in the language of the goal and with the \
        labels in English exactly as here. It is read on a phone by somebody who saw none of the work: plain \
        words, the result first, no file names unless they have to open the file.

        Headline: one sentence with the news. Write NOTHING NEW instead when there is nothing worth telling.
        Did: one thing you did and what came of it. One line for each, at most four.
        Learned: something that holds for the rounds after this one. Leave it out when there is nothing.
        Next: what the next round looks at, and when something is judged.
        Ask: a question only the person can answer | short choice | short choice. Only when a road is closed \
        without it: a decision, money, a login. Leave it out otherwise.
        Reached: yes. Only when the goal is reached and will hold.
        """
    }

    static func number(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() && abs(rounded) < 1e15 ? String(Int64(rounded)) : String(rounded)
    }

    static func day(_ date: Date, _ zone: TimeZone, time: Bool = false) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB")
        format.timeZone = zone
        format.dateFormat = time ? "EEEE d MMMM yyyy, HH:mm" : "d MMM"
        return format.string(from: date)
    }
}
