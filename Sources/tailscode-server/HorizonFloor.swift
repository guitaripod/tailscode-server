import Foundation

/// A horizon's rounds as conversations of this bridge.
struct SessionFloor: HorizonFloor {
    let store: SessionStore

    func begin(_ horizon: Horizon, number: Int, display: String, prompt: String) async -> String? {
        await store.beginHorizonRound(horizon, number: number, display: display, prompt: prompt)
    }

    func isWorking(_ sessionID: String) async -> Bool { await store.isWorking(sessionID) }
    func answer(_ sessionID: String) async -> String? { await store.lastWordsOfAgent(sessionID) }
    func hush(_ sessionID: String) async { await store.hushRound(sessionID) }
}

/// What a notification about a round says.
enum HorizonPush {
    static func words(_ horizon: Horizon, round: HorizonRound) -> (body: String, asks: Bool) {
        let asked = horizon.openAsks.filter { $0.round == round.number }
        var lines: [String] = []
        switch horizon.state {
        case "reached": lines.append("Goal reached.")
        case "ended": lines.append("The date has come.")
        case "paused" where round.outcome == "failed":
            lines.append("Paused after \(HorizonStore.failuresBeforePause) rounds that failed.")
        default: break
        }
        if let headline = round.headline {
            lines.append(headline)
        } else if let failure = round.failure {
            lines.append("Round \(round.number) failed: \(failure)")
        } else if lines.isEmpty {
            lines.append("Round \(round.number) is done.")
        }
        lines += asked.prefix(1).map(\.text)
        if asked.count > 1 { lines.append("And \(asked.count - 1) more to answer.") }
        return (lines.joined(separator: "\n"), !asked.isEmpty)
    }
}
