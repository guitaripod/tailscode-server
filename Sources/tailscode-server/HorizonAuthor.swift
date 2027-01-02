import Foundation

/// Turns a goal said in a sentence into a horizon somebody can look over and start: a name, the
/// number that shows how far it is with the command that reads it, a target, a date, how often to
/// wake, and the rules for what it may do alone. It reads the folder to find out how the number can
/// be had, and changes nothing.
struct HorizonAuthor: Sendable {
    let ask: @Sendable (ExpertAsk.Request) async -> (answer: [String: Any]?, failure: String?)

    init(ask: @escaping @Sendable (ExpertAsk.Request) async -> (answer: [String: Any]?, failure: String?)) {
        self.ask = ask
    }

    func draft(_ request: HorizonDraftRequest, now: Date = Date()) async throws -> HorizonDraft {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HorizonError.invalid("Say what it should come to.") }
        let directory = (request.directory?.nilIfEmpty).map { ($0 as NSString).expandingTildeInPath }
        let answer = await ask(
            ExpertAsk.Request(
                directory: directory ?? FileManager.default.homeDirectoryForCurrentUser.path, resume: nil, model: "opus",
                prompt: Self.prompt(text, now: now), schema: Self.schema))
        guard let object = answer.answer else {
            throw HorizonError.invalid(answer.failure ?? "The draft could not be read.")
        }
        return Self.read(object, goal: text, directory: directory, timeZone: request.timeZone, now: now)
    }

    static let schema = #"""
        {"type":"object","properties":{"name":{"type":"string"},"goal":{"type":"string"},"measureCommand":{"type":"string"},"measureLabel":{"type":"string"},"lowerIsBetter":{"type":"boolean"},"target":{"type":["number","null"]},"days":{"type":"integer"},"every":{"type":"string","enum":["daily","weekdays","weekly"]},"rules":{"type":"string"}},"required":["name","goal","measureCommand","measureLabel","lowerIsBetter","target","days","every","rules"]}
        """#

    static func prompt(_ text: String, now: Date) -> String {
        """
        Somebody wants an agent on this machine to work towards a goal for weeks: it wakes by itself, does what \
        moves the goal most, and reports. Draft how that is set up. Today is \
        \(HorizonBrief.day(now, .current, time: true)). Their words:

        <goal>
        \(text)
        </goal>

        Look around in this folder only as far as you need to answer. Then give:
        - name: two to five words, in the language of their words.
        - goal: their goal in one to three sentences, in their language, with what counts as done. Add nothing they did not ask for.
        - measureCommand: a shell command, run in this folder by a login shell, that prints the one number which shows \
        how far the goal is. Use only tools and scripts you have seen here. Empty when no honest number can be had by a command.
        - measureLabel: what that number counts, in their language, such as "first downloads a day".
        - lowerIsBetter: whether the number should fall.
        - target: the number to reach when their words give one, otherwise null.
        - days: how many days it should take, from their words or what is realistic.
        - every: how often a round makes sense: daily, weekdays or weekly.
        - rules: four to eight short lines, in their language: what it may do by itself, and what it must ask first. \
        Anything that spends money, speaks in public in their name, deletes what cannot be made again or changes a \
        price is asked first.
        """
    }

    static func read(
        _ object: [String: Any], goal: String, directory: String?, timeZone: String?, now: Date
    ) -> HorizonDraft {
        let word = { (key: String) in (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        let zone = timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        let days = min(max((object["days"] as? NSNumber)?.intValue ?? 90, 1), 730)
        var measure: HorizonMeasure?
        if let command = word("measureCommand") {
            measure = HorizonMeasure(
                command: command, label: word("measureLabel"),
                lowerIsBetter: object["lowerIsBetter"] as? Bool == true ? true : nil)
        }
        let every = ["daily", "weekdays", "weekly"].contains(word("every") ?? "") ? word("every")! : "daily"
        return HorizonDraft(
            name: word("name").map { String($0.prefix(60)) }, goal: word("goal") ?? goal, charter: word("rules"),
            directory: directory, measure: measure,
            target: measure == nil ? nil : (object["target"] as? NSNumber)?.doubleValue,
            by: Scheduler.calendar(zone).date(byAdding: .day, value: days, to: now),
            rule: ScheduleRule(kind: every, hour: 9, minute: 0, weekday: every == "weekly" ? 2 : nil),
            timeZone: zone.identifier)
    }
}

struct HorizonDraftRequest: Codable, Sendable {
    var text: String
    var directory: String? = nil
    var timeZone: String? = nil
}
