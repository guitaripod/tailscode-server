import Foundation

/// What a board is waiting to be told before its next push: how urgently, the ending it should
/// open the island on, and where it goes.
struct BoardNews: Sendable {
    var priority: String
    var environment: String
    var now: Date
    var alert: Alert?
    var scheduled = false

    struct Alert: Sendable {
        let sessionID: String
        let sound: String
    }
}

/// The board: one Live Activity per device that follows every chat of this machine as rows, for
/// the person who chose it over a card per chat. iOS stands only a handful of Live Activities at
/// once, across every app, so a card per chat runs out of room; the board takes one place.
///
/// A row is a card in every way but where it is pushed: its conversation registered it through the
/// board's route, and every push for it carries the whole board, composed when the push leaves
/// from every row registered under the same token. A row that ends, is read or leaves the Dynamic
/// Island is simply not on the next push, and the board ends with its last row. The state is
/// `rows` of `id` and `card`, `hidden` for the ids of rows it has no room for, which are not
/// gone, and `news` for the row an alert is about: wire keys, added and never renamed.
extension LiveActivityPusher {
    static let boardGather: TimeInterval = 0.3
    /// The type the app's boards decode as, which a start push names.
    static let boardAttributesType = "BoardActivityAttributes"
    /// As many rows as the board draws: the Agents wall's own cap.
    static let boardRowLimit = 6
    /// How long a board being started holds back another start on the same device.
    static let boardStartHold: TimeInterval = 60
    /// What a row keeps of its brief beside other rows: the pulse, the moment it last moved, the
    /// rainbow and how full its context is. A board of one keeps the whole brief.
    static let rowBriefKeys: Set<String> = ["beat", "moved", "ultra", "fill"]

    /// Every conversation with a row on the board this token reaches.
    func rows(onBoard token: String) -> [LiveActivityCard] {
        cards.values.filter { card in
            card.registrations.contains { $0.board == true && $0.token == token }
        }
    }

    /// Ranked as the app weighs them: waiting on the person, then moving, then gone wrong, then
    /// finished, and within each the turn that began first first, so news never shuffles a row
    /// out of its slot.
    static func ranked(_ rows: [LiveActivityCard]) -> [LiveActivityCard] {
        rows.sorted { a, b in
            if a.reading.relevance != b.reading.relevance {
                return a.reading.relevance > b.reading.relevance
            }
            if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
            return a.sessionID < b.sessionID
        }
    }

    /// Queues a push to every board the card is a row on, with the ending's alert where the
    /// device asked for one.
    func tellBoards(_ card: LiveActivityCard, priority: String, now: Date, alerts: Bool) {
        for registration in card.registrations where registration.board == true {
            let sound =
                alerts && !quietAtDesk(registration.deviceID, now: now) ? registration.endAlert : nil
            queueBoard(
                registration.token, environment: registration.environment, priority: priority,
                alert: sound.map { BoardNews.Alert(sessionID: card.sessionID, sound: $0) }, now: now)
        }
    }

    /// Gathers a burst of news for one board into one push, composed when it leaves.
    func queueBoard(
        _ token: String, environment: String, priority: String, alert: BoardNews.Alert?, now: Date
    ) {
        guard transport != nil else { return }
        var news =
            boardQueue[token] ?? BoardNews(priority: priority, environment: environment, now: now)
        if priority == "10" { news.priority = "10" }
        if let alert { news.alert = alert }
        news.environment = environment
        news.now = max(news.now, now)
        let scheduled = news.scheduled
        news.scheduled = true
        boardQueue[token] = news
        guard !scheduled else { return }
        let key = "board:" + token
        let previous = deliveries[key]?.task
        let id = UUID()
        let gather = boardGather
        let task = Task {
            await previous?.value
            if gather > 0 { try? await Task.sleep(for: .seconds(gather)) }
            await self.flushBoard(token)
            if self.deliveries[key]?.id == id { self.deliveries[key] = nil }
        }
        deliveries[key] = (id, task)
    }

    private func flushBoard(_ token: String) async {
        guard let transport, let news = boardQueue.removeValue(forKey: token) else { return }
        let rows = rows(onBoard: token)
        guard let body = Self.boardBody(rows, news: news, ultracode: ultracode) else { return }
        let (status, reason) = await transport.pushLiveActivity(
            body: body.data, token: token, environment: news.environment, priority: news.priority)
        boardDelivered(token: token, event: body.event, rows: rows.count, status: status, reason: reason)
    }

    /// The board as it stands: its rows ranked and cut to what the board draws and what APNs takes,
    /// or its end once no row is left.
    static func boardBody(
        _ rows: [LiveActivityCard], news: BoardNews, ultracode: [String: Bool]
    ) -> (data: Data, event: String)? {
        let now = news.now
        guard !rows.isEmpty else {
            let aps: [String: Any] = [
                "timestamp": Int(now.timeIntervalSince1970), "event": "end",
                "content-state": ["rows": [Any]()], "dismissal-date": Int(now.timeIntervalSince1970),
            ]
            return (try? JSONSerialization.data(withJSONObject: ["aps": aps])).map { ($0, "end") }
        }
        let ranked = ranked(rows)
        var shown = Array(ranked.prefix(boardRowLimit))
        var last: Data?
        while !shown.isEmpty {
            for parts in BriefParts.allCases {
                let object = boardObject(
                    shown, hidden: ranked.dropFirst(shown.count).map(\.sessionID), news: news,
                    ultracode: ultracode, event: "update", parts: parts)
                guard let data = try? JSONSerialization.data(withJSONObject: object) else { continue }
                last = data
                if data.count <= payloadLimit { return (data, "update") }
            }
            guard shown.count > 1 else { break }
            shown.removeLast()
        }
        return last.map { ($0, "update") }
    }

    static func boardObject(
        _ rows: [LiveActivityCard], hidden: [String], news: BoardNews, ultracode: [String: Bool],
        event: String, parts: BriefParts
    ) -> [String: Any] {
        let now = news.now
        var state: [String: Any] = [
            "rows": rows.map { row($0, now: now, ultra: ultracode[$0.sessionID] == true, whole: rows.count == 1, parts: parts) }
        ]
        if !hidden.isEmpty { state["hidden"] = hidden }
        var aps: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970),
            "event": event,
            "content-state": state,
            "relevance-score": rows.map(\.reading.relevance).max() ?? 10,
        ]
        let live = rows.filter { !$0.isSettled }
        if let stale = live.map({ staleDate($0, now: now) }).min() {
            aps["stale-date"] = Int(stale.timeIntervalSince1970)
        }
        if let alert = news.alert, let card = rows.first(where: { $0.sessionID == alert.sessionID }),
            card.isSettled, card.reading != .cancelled
        {
            state["news"] = card.sessionID
            aps["content-state"] = state
            aps["alert"] = [
                "title": card.title.isEmpty ? "Tailscode" : card.title,
                "body": ["loc-key": card.reading.alertKey],
                "sound": alert.sound == "sound" ? "default" : silentSound,
            ] as [String: Any]
        }
        return ["aps": aps]
    }

    /// One row: the card's own state, as a card of its own would be pushed, with its brief cut to
    /// what a tile beside others draws unless it is the board's only row.
    static func row(
        _ card: LiveActivityCard, now: Date, ultra: Bool, whole: Bool, parts: BriefParts
    ) -> [String: Any] {
        let aps = payload(card, event: "update", now: now, ultra: ultra, briefParts: parts)["aps"]
        var state = (aps as? [String: Any])?["content-state"] as? [String: Any] ?? [:]
        if !whole, let brief = state["brief"] as? [String: Any] {
            let kept = brief.filter { rowBriefKeys.contains($0.key) }
            state["brief"] = kept.isEmpty ? nil : kept
        }
        return ["id": card.sessionID, "card": state]
    }

    /// A turn started elsewhere joins the device's board: the board it already has takes a row, or
    /// one is started with the row on it. A board being started holds the turns that begin while
    /// the phone wakes to take it up, which join it once its token arrives.
    func startRow(_ sessionID: String, on starter: LiveActivityStarter, now: Date) {
        guard let transport, var card = cards[sessionID] else { return }
        if let board = boardRegistration(deviceID: starter.deviceID) {
            card.upsert(
                LiveActivityRegistration(
                    token: board.token, environment: board.environment, startedAt: card.startedAt,
                    title: card.title, endAlert: board.endAlert, deviceID: starter.deviceID,
                    board: true))
            cards[sessionID] = card
            persist()
            queueBoard(board.token, environment: board.environment, priority: "10", alert: nil, now: now)
            log("row added for \(sessionID) to the board on …\(starter.deviceID.suffix(6))")
            return
        }
        if let began = boardStarts[starter.deviceID], now.timeIntervalSince(began) < Self.boardStartHold {
            log("row for \(sessionID) waits for the board starting on …\(starter.deviceID.suffix(6))")
            return
        }
        guard
            let body = Self.boardStartBody(
                card, starter: starter, now: now, ultra: ultracode[sessionID] == true)
        else { return }
        boardStarts[starter.deviceID] = now
        let key = "board-start:" + starter.deviceID
        let previous = deliveries[key]?.task
        let id = UUID()
        let task = Task {
            await previous?.value
            let (status, reason) = await transport.pushLiveActivity(
                body: body, token: starter.token, environment: starter.environment, priority: "10")
            self.startDelivered(
                sessionID: sessionID, deviceID: starter.deviceID, token: starter.token,
                status: status, reason: reason)
            if status != 200 { self.boardStarts[starter.deviceID] = nil }
            if self.deliveries[key]?.id == id { self.deliveries[key] = nil }
        }
        deliveries[key] = (id, task)
    }

    /// The push that starts a board with one row: the app's board attributes for this machine as
    /// the device names it, and the same silent alert and token request a card's start carries.
    static func boardStartBody(
        _ card: LiveActivityCard, starter: LiveActivityStarter, now: Date, ultra: Bool
    ) -> Data? {
        var last: Data?
        let news = BoardNews(priority: "10", environment: starter.environment, now: now)
        for parts in BriefParts.allCases {
            var object = boardObject(
                [card], hidden: [], news: news, ultracode: [card.sessionID: ultra], event: "start",
                parts: parts)
            guard var aps = object["aps"] as? [String: Any] else { return nil }
            aps["attributes-type"] = boardAttributesType
            aps["attributes"] = ["profileID": starter.profileID, "serverName": starter.profileName]
            aps["alert"] = [
                "title": card.title.isEmpty ? "Tailscode" : card.title,
                "body": ["loc-key": card.reading.startKey], "sound": silentSound,
            ] as [String: Any]
            aps["input-push-token"] = 1
            object["aps"] = aps
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { continue }
            last = data
            if data.count <= payloadLimit { return data }
        }
        return last
    }

    /// The board a device already holds from this machine, as any of its rows names it.
    func boardRegistration(deviceID: String) -> LiveActivityRegistration? {
        for card in cards.values {
            if let found = card.registrations.first(where: { $0.board == true && $0.deviceID == deviceID }) {
                return found
            }
        }
        return nil
    }

    /// A row registered: every row of the device's board moves to its token, which changes when
    /// iOS hands the board a new one, and the turns that began while the board was being started
    /// join it and are pushed.
    func joinBoard(_ registration: LiveActivityRegistration, sessionID: String) {
        guard let deviceID = registration.deviceID else { return }
        let waited = boardStarts.removeValue(forKey: deviceID) != nil
        var joined = false
        for (id, held) in cards where id != sessionID {
            var card = held
            var changed = false
            for index in card.registrations.indices
            where card.registrations[index].board == true
                && card.registrations[index].deviceID == deviceID
                && card.registrations[index].token != registration.token
            {
                card.registrations[index].token = registration.token
                card.registrations[index].environment = registration.environment
                changed = true
            }
            if waited, !card.isSettled, card.turnOpen, !card.follows(device: deviceID),
                started[id]?.devices.contains(deviceID) == true
            {
                card.upsert(
                    LiveActivityRegistration(
                        token: registration.token, environment: registration.environment,
                        startedAt: card.startedAt, title: card.title,
                        endAlert: registration.endAlert, deviceID: deviceID, board: true))
                changed = true
                joined = true
                log("row for \(id) joined the board started on …\(deviceID.suffix(6))")
            }
            if changed { cards[id] = card }
        }
        persist()
        guard joined else { return }
        queueBoard(
            registration.token, environment: registration.environment, priority: "10", alert: nil,
            now: Date())
    }

    /// A board the phone no longer has answers with a dead token, and every row on it goes with it.
    private func boardDelivered(token: String, event: String, rows: Int, status: Int, reason: String?) {
        if status == 200 {
            log("board \(event) push ok (\(rows) rows)")
            return
        }
        log("board \(event) push failed \(status): \(reason ?? "no reason")")
        guard status == 410 || Self.deadTokenReasons.contains(reason ?? "") else { return }
        for (id, held) in cards where held.registrations.contains(where: { $0.token == token }) {
            var card = held
            card.registrations.removeAll { $0.token == token }
            cards[id] = card.registrations.isEmpty && (card.isSettled || !card.turnOpen) ? nil : card
        }
        persist()
        log("dropped a board: its token is dead")
    }
}
