import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOHTTP1
import NIOPosix

/// A read of a file, as it is put to another server.
///
/// Only these are ever put to one. Each is a plain read, so none can start, change or remove
/// anything on the machine that answers it.
struct FusedRead: Sendable, Equatable {
    /// The request itself, path and query.
    let target: String
    /// The smallest request that says whether the file is there.
    let probe: String
    /// What the file goes by when the server that has it is remembered.
    let key: String

    /// `GET /files/raw` as the client sent it. Its query goes on as it is, so a path under `~` is
    /// read against the home folder of the machine that answers; the probe leaves out `fit`, which
    /// would have a smaller copy made only to say that there is a picture.
    static func raw(query: String) -> FusedRead {
        let plain = query.split(separator: "&").filter { !$0.hasPrefix("fit=") }.joined(separator: "&")
        let path = query.split(separator: "&").first { $0.hasPrefix("path=") }.map(String.init) ?? plain
        return FusedRead(
            target: "/files/raw?\(query)", probe: "/files/raw?\(plain)",
            key: path.removingPercentEncoding ?? path)
    }

    /// `GET /files/content`, whose file is looked for by its first byte.
    static func content(path: String) -> FusedRead {
        let file = file(path: path)
        return FusedRead(target: "/files/content?path=\(encoded(path))", probe: file.probe, key: file.key)
    }

    /// A file by its path, or as it stood when the call or message `rev` spoke of it.
    static func file(path: String, rev: String? = nil) -> FusedRead {
        let moment = rev.map { "&rev=\(encoded($0))" } ?? ""
        let target = "/files/raw?path=\(encoded(path))\(moment)"
        return FusedRead(target: target, probe: target, key: "path=\(path)")
    }

    /// `GET /attachments/:session/:name`, or nil for a name no server gives an attachment: a
    /// component that could lead elsewhere is never put in another server's address.
    static func attachment(session: String, name: String) -> FusedRead? {
        guard [session, name].allSatisfy(isPlainComponent) else { return nil }
        let target = "/attachments/\(encoded(session))/\(encoded(name))"
        return FusedRead(target: target, probe: target, key: target)
    }

    private static func isPlainComponent(_ text: String) -> Bool {
        !text.isEmpty && text != "." && text != ".." && SessionStore.safeFileComponent(text) == text
    }

    static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

/// A request that another server answers with tickets, kept so that it can be made again.
struct FusedAsk: Sendable, Hashable {
    /// The place of a ticket in an answer that is one ticket and nothing else.
    static let whole = ""

    let route: String
    let fields: [String: String]
    /// Asks a server to try again what failed there. It is said once and is no part of what the
    /// request is, so a ticket renewed later does not have the work done over.
    let again: Bool

    init(route: String, fields: [String: String?], again: Bool = false) {
        self.route = route
        self.fields = fields.compactMapValues { $0 }
        self.again = again
    }

    var settled: FusedAsk { FusedAsk(route: route, fields: fields) }

    var body: Data? {
        var object: [String: Any] = fields
        if again { object["again"] = true }
        return try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }
}

/// A file on another server that a ticket of this one admits (``FileTickets``).
struct FusedFile: Sendable, Equatable {
    /// What makes two of them the same file. The address is no part of it: another server's
    /// address for a file changes when that server is started again.
    struct Name: Hashable, Sendable {
        let server: String
        let ask: FusedAsk
        let place: String
    }

    let name: Name
    /// The other server's own address for it, `/files/raw?ticket=…`.
    var address: String
}

/// Which server had a file, so that a film is not looked for again at each seek and every part of
/// it comes from one machine. In memory only, for as long as it is read and `life` after.
actor FusedHolders {
    private var held: [String: (server: String, at: Date)] = [:]
    private let life: TimeInterval
    private let most: Int
    private let clock: @Sendable () -> Date

    init(life: TimeInterval = 600, most: Int = 2048, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.life = life
        self.most = most
        self.clock = clock
    }

    var count: Int { held.count }

    func holder(of key: String) -> String? {
        let now = clock()
        guard let entry = held[key] else { return nil }
        guard now.timeIntervalSince(entry.at) < life else {
            held[key] = nil
            return nil
        }
        held[key] = (entry.server, now)
        return entry.server
    }

    func remember(_ server: String, for key: String) {
        let now = clock()
        if held.count >= most {
            held = held.filter { now.timeIntervalSince($0.value.at) < life }
            if held.count >= most, let oldest = held.min(by: { $0.value.at < $1.value.at }) {
                held[oldest.key] = nil
            }
        }
        held[key] = (server, now)
    }

    func forget(_ key: String) { held[key] = nil }
}

/// The person's servers answering as one: a read of a file that is not on this machine is answered
/// with the file from whichever of the others has it.
///
/// An agent on one computer names a file on another all the time (it copied it there, rendered it
/// there, or was told of it), and an app asks the server its chat is on. That server used to say
/// the file did not exist. Now it asks the others and passes the bytes through as they come, a
/// piece at a time, so a film costs no more memory than a picture and nothing is kept on disk.
///
/// Four rules hold everywhere here. A file on this machine is always the answer. Only a request
/// that this server itself let in as the person's is put to another (``isPersons(_:)``). A request
/// that came from another server is answered from this machine alone, so none goes round in a
/// circle. And a server that does not answer costs one short wait (``FusedServers``).
final class Fusion: Sendable {
    /// Says that a request comes from another server, which has looked on its own machine already.
    static let marker = HTTPField.Name("X-Tailscode-Fused")!

    struct Patience: Sendable {
        /// For a word from a computer that may have no server.
        var greeting: TimeAmount = .milliseconds(1500)
        /// For whether a server has a file.
        var probe: TimeAmount = .milliseconds(2500)
        /// For the first byte of a file that is known to be there; a preview may have to be made.
        var answer: TimeAmount = .seconds(75)
        /// For a ticket, which may have to wait for a film to be converted.
        var ticket: TimeAmount = .seconds(600)
        /// For the next piece of a file that is on its way.
        var piece: Duration = .seconds(30)
    }

    enum Outcome: Sendable {
        case response(HTTPClientResponse)
        case silent
    }

    private let client: HTTPClient
    let servers: FusedServers
    private let holders: FusedHolders
    private let gate: TailnetGate?
    private let patience: Patience

    init(
        client: HTTPClient, servers: FusedServers, gate: TailnetGate?, holders: FusedHolders = FusedHolders(),
        patience: Patience = Patience()
    ) {
        self.client = client
        self.servers = servers
        self.gate = gate
        self.holders = holders
        self.patience = patience
    }

    /// A client that follows no redirect, which could carry a password elsewhere, and undoes no
    /// compression. It has no read timeout of its own: that one also runs while a paused player
    /// takes nothing, and ``Patience/piece`` does not.
    static func makeClient() -> HTTPClient {
        var configuration = HTTPClient.Configuration(
            redirectConfiguration: .disallow,
            timeout: .init(connect: .milliseconds(1500), read: nil), decompression: .disabled)
        configuration.httpVersion = .http1Only
        return HTTPClient(
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton), configuration: configuration)
    }

    // MARK: Who may be asked for

    /// Whether a request may be put to the other servers at all.
    func mayAsk(_ request: Request, access: AccessGrant?) async -> Bool {
        guard request.headers[Self.marker] == nil else { return false }
        return await isPersons(access)
    }

    /// Whether a request was let in as the person's own: with the password, or from a device on
    /// their own Tailscale account. Somebody `BRIDGE_TAILNET_AUTH` names was let in to this
    /// machine and to no other, and a server without a door knows nobody.
    func isPersons(_ access: AccessGrant?) async -> Bool {
        switch access {
        case .password: return true
        case .tailnet(let peer): return await gate?.isOwn(peer) ?? false
        case .ticket, .open, nil: return false
        }
    }

    // MARK: Reading

    /// The answer of the server that has the file, or nil when no server that answers has it. Call
    /// it only for a file that is not here.
    func answer(
        _ read: FusedRead, _ request: Request, access: AccessGrant?,
        onSent: (@Sendable (_ lower: Int, _ sent: Int) -> Void)? = nil
    ) async -> Response? {
        guard await mayAsk(request, access: access) else { return nil }
        let range = request.headers[.range]
        let before = await holders.holder(of: read.key)
        if let before, let server = await servers.ready(before) {
            if case .response(let answer) = await send(.GET, read.target, to: server, range: range, within: patience.answer) {
                if answer.status != .notFound { return await relayed(answer, from: server, onSent: onSent) }
                await holders.forget(read.key)
            }
        }
        guard let server = await holder(of: read) else { return await unreachable(before) }
        switch await send(.GET, read.target, to: server, range: range, within: patience.answer) {
        case .response(let answer): return await relayed(answer, from: server, onSent: onSent)
        case .silent: return Self.unavailable(server.name)
        }
    }

    /// The first server to say it has the file. All are asked at once, for as long as the probe
    /// lasts and no longer.
    private func holder(of read: FusedRead) async -> FusedServer? {
        let candidates = await servers.ready()
        guard !candidates.isEmpty else { return nil }
        let found = await withTaskGroup(of: FusedServer?.self) { group -> FusedServer? in
            for server in candidates {
                group.addTask { await self.has(read, server) ? server : nil }
            }
            for await answer in group {
                if let answer {
                    group.cancelAll()
                    return answer
                }
            }
            return nil
        }
        if let found { await holders.remember(found.id, for: read.key) }
        return found
    }

    /// Asks for one byte. An empty file has none to give and says so with 416.
    private func has(_ read: FusedRead, _ server: FusedServer) async -> Bool {
        guard case .response(let answer) = await send(.GET, read.probe, to: server, range: "bytes=0-0", within: patience.probe)
        else { return false }
        if answer.status != .ok { _ = try? await answer.body.collect(upTo: 1 << 14) }
        return [200, 206, 416].contains(answer.status.code)
    }

    /// What to say of a file whose holder is known, when nobody could give it: nothing, unless the
    /// holder is what does not answer.

    private func unreachable(_ id: String?) async -> Response? {
        guard let id, await servers.ready(id) == nil else { return nil }
        return Self.unavailable(await servers.name(of: id))
    }

    /// A file that was there a moment ago, on a computer that does not answer now: worth trying
    /// again, which a 404 would deny.
    private static func unavailable(_ name: String) -> Response {
        jsonResponse(["error": "\(name) does not answer"], status: .serviceUnavailable)
    }

    /// What a read that nobody could answer says. When every server was asked the file is missing.
    /// When one of the person's could not be, nobody knows, and that is said: an app takes a 404 for
    /// good and never asks for that file again, though the computer that has it was only asleep.
    func missing(_ words: String, _ request: Request, access: AccessGrant?) async -> Response {
        let away = await mayAsk(request, access: access) ? await servers.away() : []
        return away.isEmpty
            ? jsonResponse(["error": words], status: .notFound)
            : Self.unavailable(away.joined(separator: ", "))
    }

    // MARK: Tickets

    /// An answer made of tickets from the server that has the file, each at one of `places` in it.
    /// `admit` puts a ticket of this server over each. Nil when no server that answers has the file;
    /// a refusal comes back in the words of the server that has it.
    func tickets(
        _ ask: FusedAsk, of read: FusedRead, places: [String], _ request: Request, access: AccessGrant?,
        admit: @Sendable (FusedFile) async -> String
    ) async -> Response? {
        guard await mayAsk(request, access: access) else { return nil }
        let before = await holders.holder(of: read.key)
        var server: FusedServer?
        if let before, let known = await servers.ready(before), await has(read, known) { server = known }
        if server == nil { server = await holder(of: read) }
        guard let server else { return await unreachable(before) }
        guard case .response(let answer) = await send(.POST, ask.route, to: server, body: ask.body, within: patience.ticket),
            let held = try? await answer.body.collect(upTo: 4 << 20)
        else { return Self.unavailable(server.name) }
        guard answer.status == .ok else {
            if answer.status == .notFound { return nil }
            if [401, 403].contains(answer.status.code) { return Self.unavailable(server.name) }
            return Self.json(Data(held.readableBytesView), status: .init(code: Int(answer.status.code)))
        }
        guard var object = Self.object(held) else { return jsonResponse(["error": "not readable"], status: .badGateway) }
        for place in places {
            guard let address = Self.address(at: place, in: object) else { continue }
            let file = FusedFile(name: .init(server: server.id, ask: ask.settled, place: place), address: address)
            let own = await admit(file)
            if place == FusedAsk.whole {
                object["url"] = own
            } else if var part = object[place] as? [String: Any] {
                part["url"] = own
                object[place] = part
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
        else { return jsonResponse(["error": "not readable"], status: .badGateway) }
        return Self.json(data)
    }

    private static func object(_ buffer: ByteBuffer) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView))) as? [String: Any]
    }

    /// A ticket's address in an answer, only when it is one: whatever else a server might write
    /// there is never asked of it.
    private static func address(at place: String, in object: [String: Any]) -> String? {
        let part = place == FusedAsk.whole ? object : object[place] as? [String: Any]
        guard let url = part?["url"] as? String, url.hasPrefix("/files/raw?ticket=") else { return nil }
        return url
    }

    private static func json(_ data: Data, status: HTTPResponse.Status = .ok) -> Response {
        Response(
            status: status, headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    /// The bytes behind a ticket. The other server forgets its tickets when it starts again, so one
    /// it no longer knows is asked for anew, once, and handed to `renewed` to be kept.
    func stream(
        _ file: FusedFile, _ request: Request, onSent: (@Sendable (_ lower: Int, _ sent: Int) -> Void)? = nil,
        renewed: @Sendable (FusedFile) async -> Void
    ) async -> Response? {
        guard request.headers[Self.marker] == nil else { return nil }
        guard let server = await servers.ready(file.name.server) else {
            return Self.unavailable(await servers.name(of: file.name.server))
        }
        let range = request.headers[.range]
        guard case .response(let answer) = await send(.GET, file.address, to: server, range: range, within: patience.answer)
        else { return Self.unavailable(server.name) }
        guard answer.status == .notFound else { return await relayed(answer, from: server, onSent: onSent) }
        guard case .response(let made) = await send(
            .POST, file.name.ask.route, to: server, body: file.name.ask.body, within: patience.ticket)
        else { return Self.unavailable(server.name) }
        guard made.status == .ok, let held = try? await made.body.collect(upTo: 4 << 20),
            let object = Self.object(held), let address = Self.address(at: file.name.place, in: object)
        else { return nil }
        let fresh = FusedFile(name: file.name, address: address)
        await renewed(fresh)
        guard case .response(let again) = await send(.GET, fresh.address, to: server, range: range, within: patience.answer)
        else { return Self.unavailable(server.name) }
        return await relayed(again, from: server, onSent: onSent)
    }

    // MARK: The road

    /// Whether a server of the person's is at an address, and lets this one in.
    static func greet(_ server: FusedServer, client: HTTPClient, within: TimeAmount) async -> FusedGreeting {
        guard let answer = try? await client.execute(Self.request(.GET, "/health", to: server), timeout: within)
        else { return .silent }
        guard answer.headers.first(name: "server") == ServerIdentity.program else { return .stranger }
        switch answer.status.code {
        case 200: return .welcome
        case 401, 403: return .refused
        default: return .silent
        }
    }

    private static func request(
        _ method: HTTPMethod, _ target: String, to server: FusedServer, range: String? = nil, body: Data? = nil
    ) -> HTTPClientRequest {
        var request = HTTPClientRequest(url: server.address + target)
        request.method = method
        request.headers.add(name: marker.rawName, value: "1")
        if let authorization = server.authorization {
            request.headers.add(name: "Authorization", value: authorization)
        }
        if let range { request.headers.add(name: "Range", value: range) }
        if let body {
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(body)
        }
        return request
    }

    /// Sends a request and tells ``FusedServers`` how it went. A kept connection the other end has
    /// just closed fails at once and says nothing about the server, so that is tried again once.
    private func send(
        _ method: HTTPMethod, _ target: String, to server: FusedServer, range: String? = nil, body: Data? = nil,
        within: TimeAmount
    ) async -> Outcome {
        let request = Self.request(method, target, to: server, range: range, body: body)
        for attempt in 0..<2 {
            do {
                let answer = try await client.execute(request, timeout: within)
                await servers.answered(server)
                return .response(answer)
            } catch let error as HTTPClientError where error == .remoteConnectionClosed && attempt == 0 {
                continue
            } catch {
                if Task.isCancelled { return .silent }
                break
            }
        }
        await servers.missed(server)
        return .silent
    }

    /// Where in the file an answer's bytes begin: what `Content-Range` says, or the start of a whole one.
    static func start(of contentRange: String?) -> Int {
        contentRange?.split(separator: " ").last?.split(separator: "-").first.flatMap { Int($0) } ?? 0
    }

    private static let passedOn = [
        "content-type", "content-length", "content-range", "accept-ranges", "cache-control", "x-file-version",
    ]

    /// The other server's answer as this one gives it: its status, the headers that describe the
    /// file, and the bytes as they arrive. A refusal between the two servers is theirs and not the
    /// client's, which would take a 401 for its own password having gone wrong.
    private func relayed(
        _ answer: HTTPClientResponse, from server: FusedServer,
        onSent: (@Sendable (_ lower: Int, _ sent: Int) -> Void)? = nil
    ) async -> Response {
        if [401, 403].contains(answer.status.code) { return Self.unavailable(server.name) }
        var headers = HTTPFields()
        for name in Self.passedOn {
            if let value = answer.headers.first(name: name), let field = HTTPField.Name(name) {
                headers[field] = value
            }
        }
        let patience = patience.piece
        let source = answer.body
        let lower = Self.start(of: answer.headers.first(name: "content-range"))
        return Response(
            status: .init(code: Int(answer.status.code)), headers: headers,
            body: ResponseBody { writer in
                let pieces = FusedPieces(source)
                var sent = 0
                while let piece = try await pieces.next(within: patience) {
                    try await writer.write(piece)
                    sent += piece.readableBytes
                    onSent?(lower, sent)
                }
                try await writer.finish(nil)
            })
    }
}

/// The pieces of a file on its way from another server, each waited for no longer than it may take.
/// The clock runs only while a piece is waited for, never while the client takes the last one, so a
/// film may stand paused for an hour. The next piece is not asked for until the last was taken.
final class FusedPieces: @unchecked Sendable {
    struct Stalled: Error {}

    private var iterator: HTTPClientResponse.Body.AsyncIterator

    init(_ body: HTTPClientResponse.Body) { iterator = body.makeAsyncIterator() }

    func next(within patience: Duration) async throws -> ByteBuffer? {
        let wait = Task { try await self.iterator.next() }
        let alarm = Task {
            try await Task.sleep(for: patience)
            wait.cancel()
        }
        defer { alarm.cancel() }
        return try await withTaskCancellationHandler {
            try await wait.value
        } onCancel: {
            wait.cancel()
        }
    }
}

extension TailnetGate {
    /// Whether a device belongs to the account this computer is signed in to, whoever else the
    /// policy lets in.
    func isOwn(_ peer: TailnetPeer) async -> Bool {
        guard peer.tags.isEmpty else { return false }
        return TailnetPolicy.sameUser.admits(peer, selfLogin: await ownLogin())
    }
}
