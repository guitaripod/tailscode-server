import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// How a wait on renders ended. Clients added since read these words, so they are never renamed.
enum RenderWaitState: String, Codable, Sendable {
    /// None of them is waiting or being made any more, whatever became of each.
    case ended
    /// The hold ran out with at least one still out; ask again.
    case running
    /// The renderer on this machine did not answer, so nobody can say.
    case unknown
}

struct RenderWaitBody: Codable, Sendable, Equatable {
    var state: RenderWaitState
}

/// Which renders a phone waits on, read strictly: the ids go nowhere but into a comparison, and the
/// only machine asked is this one.
struct RenderWaitAsk: Equatable, Sendable {
    static let defaultPort = 8188
    static let limit = 32

    let ids: Set<String>
    let port: Int

    init?(ids: String?, port: String?) {
        let names = (ids ?? "").split(separator: ",").map(String.init)
        guard !names.isEmpty, names.count <= Self.limit, names.allSatisfy(Self.isName) else { return nil }
        self.ids = Set(names)
        guard let port else {
            self.port = Self.defaultPort
            return
        }
        guard let number = Int(port), (1...65535).contains(number) else { return nil }
        self.port = number
    }

    private static func isName(_ name: String) -> Bool {
        name.count <= 64 && name.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 45 || byte == 95
        }
    }
}

/// The line of a ComfyUI on this machine.
enum RenderQueue {
    /// Every job it holds, waiting or being made, or nil when the answer is not a ComfyUI's. A job
    /// leaves the line and enters the history in one step, so one that is not here is over.
    static func jobs(in data: Data) -> Set<String>? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let running = object["queue_running"] as? [Any],
            let pending = object["queue_pending"] as? [Any]
        else { return nil }
        return Set((running + pending).compactMap { ($0 as? [Any])?.dropFirst().first as? String })
    }

    /// Whether anything at all answers on that port of this machine.
    static func isTaken(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        do {
            _ = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 4))
            return true
        } catch {
            return (error as? URLError)?.code != .cannotConnectToHost
        }
    }

    static func read(port: Int) async -> Set<String>? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/queue"),
            let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8))
        else { return nil }
        return jobs(in: data)
    }
}

/// Follows the line until the renders are out of it. A renderer that is busy loading can miss a look or
/// two, so its silence counts only once it has lasted.
struct RenderWatch: Sendable {
    static let patience: TimeInterval = 60

    let ids: Set<String>
    private var heardAt: Date

    init(ids: Set<String>, now: Date) {
        self.ids = ids
        heardAt = now
    }

    /// Nil while there is something to wait for.
    mutating func saw(_ line: Set<String>?, now: Date) -> RenderWaitState? {
        guard let line else {
            return now.timeIntervalSince(heardAt) >= Self.patience ? .unknown : nil
        }
        heardAt = now
        return line.isDisjoint(with: ids) ? .ended : nil
    }
}

/// `GET /renders/wait?ids=a,b&port=8188` holds until none of those jobs is in the line of the ComfyUI on
/// this machine, the way `/sessions/:id/wait` holds for a turn: a `\n` at once and every ten seconds,
/// then one ``RenderWaitBody``. A phone hands it to iOS as it leaves the screen, which is what wakes the
/// app for a picture or a clip that takes longer than the half minute it is given.
func registerRenderRoutes(
    _ router: Router<BridgeRequestContext>, waitMax: TimeInterval,
    line: @escaping @Sendable (Int) async -> Set<String>? = RenderQueue.read
) {
    router.get("renders/wait") { request, _ in
        let query = request.uri.queryParameters
        guard
            let ask = RenderWaitAsk(
                ids: query.get("ids")?.removingPercentEncoding, port: query.get("port").map { String($0) })
        else { return jsonResponse(["error": "bad request"], status: .badRequest) }
        let deadline = Date().addingTimeInterval(waitMax)
        let body = ResponseBody { writer in
            func write(_ data: Data) async throws {
                var buffer = ByteBuffer()
                buffer.writeBytes(data)
                try await writer.write(buffer)
            }
            func answer(_ state: RenderWaitState) async throws {
                try await write((try? JSONCoding.encoder.encode(RenderWaitBody(state: state))) ?? Data("{}".utf8))
                try await writer.finish(nil)
            }
            let heartbeat = Data("\n".utf8)
            try await write(heartbeat)
            var lastHeartbeat = Date()
            var watch = RenderWatch(ids: ask.ids, now: lastHeartbeat)
            while true {
                let seen = await line(ask.port)
                let now = Date()
                if let state = watch.saw(seen, now: now) { return try await answer(state) }
                if now >= deadline { return try await answer(.running) }
                if now.timeIntervalSince(lastHeartbeat) >= 10 {
                    try await write(heartbeat)
                    lastHeartbeat = now
                }
                try await Task.sleep(for: .seconds(2))
            }
        }
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        return Response(status: .ok, headers: headers, body: body)
    }
}
