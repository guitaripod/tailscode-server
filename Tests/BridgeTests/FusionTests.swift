import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import Testing

@testable import tailscode_server

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    func read() -> Date { lock.withLock { now } }
    func pass(_ seconds: TimeInterval) { lock.withLock { now += seconds } }
}

private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String] = []
    var all: [String] { lock.withLock { held } }
    func add(_ word: String) { lock.withLock { held.append(word) } }
}

private func get(_ target: String, _ headers: HTTPFields = [:]) -> Request {
    Request(
        head: .init(method: .get, scheme: "http", authority: "here", path: target, headerFields: headers),
        body: .init(buffer: ByteBuffer()))
}

@Suite("What is put to another server")
struct FusedReadTests {
    @Test("a raw read goes on as the client sent it, and is looked for without its fit")
    func raw() {
        let read = FusedRead.raw(query: "path=~%2Fclips%2Fa%20b.mp4&rev=m1&fit=1024")
        #expect(read.target == "/files/raw?path=~%2Fclips%2Fa%20b.mp4&rev=m1&fit=1024")
        #expect(read.probe == "/files/raw?path=~%2Fclips%2Fa%20b.mp4&rev=m1")
    }

    @Test("one file goes by one name however it is read")
    func oneName() {
        let raw = FusedRead.raw(query: "path=%2Fhome%2Fme%2F%C3%A9.mp4&rev=2")
        let content = FusedRead.content(path: "/home/me/é.mp4")
        #expect(raw.key == content.key)
        #expect(content.probe == "/files/raw?path=%2Fhome%2Fme%2F%C3%A9.mp4")
    }

    @Test("bytes relayed from another server are counted from where they sit in the file")
    func countedFrom() {
        #expect(Fusion.start(of: "bytes 12345678-17345678/67108864") == 12_345_678)
        #expect(Fusion.start(of: "bytes 0-0/1") == 0)
        #expect(Fusion.start(of: nil) == 0)
        #expect(Fusion.start(of: "bytes */0") == 0)
    }

    @Test("a path cannot add to the query it is put in")
    func pathStaysAPath() {
        #expect(FusedRead.content(path: "/a&ticket=1#x").target == "/files/content?path=%2Fa%26ticket%3D1%23x")
    }

    @Test("an attachment's address leads to an attachment and nowhere else")
    func attachments() {
        #expect(FusedRead.attachment(session: "S-1", name: "a.png")?.target == "/attachments/S-1/a.png")
        for (session, name) in [("..", "terminals"), ("S", ".."), ("S", "a/b"), ("S", "%2e%2e"), ("", "a"), ("S", "a?b")] {
            #expect(FusedRead.attachment(session: session, name: name) == nil)
        }
    }
}

@Suite("Finding the person's other servers")
struct FusedServersTests {
    static let status = """
        {"Self": {"UserID": 7, "HostName": "mac"},
         "Peer": {
          "a": {"HostName": "Arch", "DNSName": "arch.tail.ts.net.", "UserID": 7, "Online": true, "OS": "linux", "TailscaleIPs": ["100.0.0.2", "fd7a::2"]},
          "b": {"HostName": "asleep", "UserID": 7, "Online": false, "OS": "linux", "TailscaleIPs": ["100.0.0.3"]},
          "c": {"HostName": "phone", "UserID": 7, "Online": true, "OS": "iOS", "TailscaleIPs": ["100.0.0.4"]},
          "d": {"HostName": "friend", "UserID": 8, "Online": true, "OS": "linux", "TailscaleIPs": ["100.0.0.5"]},
          "e": {"HostName": "tagged", "UserID": 7, "Online": true, "OS": "linux", "Tags": ["tag:ci"], "TailscaleIPs": ["100.0.0.6"]},
          "f": {"HostName": "studio", "UserID": 7, "Online": true, "OS": "macOS", "TailscaleIPs": ["100.0.0.7"]}}}
        """

    @Test("only the person's own computers that are up and can run a server are asked")
    func neighbours() {
        let found = TailnetNeighbour.own(statusJSON: Data(Self.status.utf8))
        #expect(found.map(\.name) == ["arch", "studio"])
        #expect(found[0].answers(to: "ARCH.tail.ts.net"))
        #expect(found[0].answers(to: "100.0.0.2"))
        #expect(!found[0].answers(to: "studio"))
    }

    @Test("a tagged machine belongs to nobody, so it has no neighbours")
    func taggedSelf() {
        let tagged = Self.status.replacingOccurrences(of: #""HostName": "mac"}"#, with: #""HostName": "mac", "Tags": ["tag:x"]}"#)
        #expect(TailnetNeighbour.own(statusJSON: Data(tagged.utf8)).isEmpty)
        #expect(TailnetNeighbour.own(statusJSON: Data()).isEmpty)
    }

    private static let arch = TailnetNeighbour(name: "arch", dnsName: "arch.tail.ts.net", addresses: ["100.0.0.2"])
    private static let bare = TailnetNeighbour(name: "bare", dnsName: nil, addresses: ["100.0.0.9"])

    private func servers(
        clock: Clock = Clock(), linked: [FusedServer] = [], around: [TailnetNeighbour] = [arch, bare],
        said: Tally = Tally(), greet: @escaping @Sendable (FusedServer) async -> FusedGreeting
    ) -> FusedServers {
        FusedServers(
            port: 4098, linked: { linked }, neighbours: { around }, greet: greet, clock: { clock.read() },
            log: { said.add($0) })
    }

    @Test("a computer with no server on it is not one of them, and is not reported")
    func onlyServers() async {
        let found = servers { $0.host == "100.0.0.2" ? .welcome : .silent }
        #expect(await found.ready().map(\.address) == ["http://100.0.0.2:4098"])
        #expect(await found.report().map(\.state) == ["linked"])
        #expect(await found.away().isEmpty)
    }

    @Test("a refusal says once what to do, and that server is not asked for files")
    func refusal() async {
        let clock = Clock()
        let said = Tally()
        let found = servers(clock: clock, around: [Self.arch], said: said) { _ in .refused }
        #expect(await found.ready().isEmpty)
        clock.pass(FusedServers.life + 1)
        #expect(await found.ready().isEmpty)
        #expect(await found.report().first?.fix?.contains("pair --link-only") == true)
        #expect(said.all.count == 1)
    }

    @Test("a server that stops answering is left alone for a while and then asked again")
    func rests() async {
        let clock = Clock()
        let found = servers(clock: clock, around: [Self.arch]) { _ in .welcome }
        let arch = await found.ready()[0]
        await found.missed(arch)
        #expect(await found.ready().isEmpty)
        #expect(await found.away() == ["arch"])
        clock.pass(FusedServers.rest)
        #expect(await found.ready() == [arch])
    }

    @Test("whoever asks right after a server went silent does not wait for it once more")
    func oneWait() async {
        let clock = Clock()
        let greeted = Tally()
        let found = servers(clock: clock, around: [Self.arch]) { greeted.add($0.host); return .welcome }
        let arch = await found.ready()[0]
        let looks = greeted.all.count
        clock.pass(FusedServers.rest + 1)
        await found.missed(arch)
        #expect(await found.ready().isEmpty)
        #expect(greeted.all.count == looks)
    }

    @Test("a computer seen before is asleep and not unknown, also after a restart, until a week has gone")
    func remembersTheSleeping() async {
        let clock = Clock()
        let written = Tally()
        let seen = SeenServers.Entry(name: "arch", host: "100.0.0.2", port: 4098, at: clock.read())
        let found = FusedServers(
            port: 4098, linked: { [] }, neighbours: { [] }, greet: { _ in .silent }, clock: { clock.read() },
            log: { _ in }, seen: [seen], keep: { written.add("\($0.map(\.name))") })
        #expect(await found.ready().isEmpty)
        #expect(await found.away() == ["arch"])
        #expect(written.all.isEmpty)
        clock.pass(SeenServers.life)
        #expect(await found.ready().isEmpty)
        #expect(await found.away().isEmpty)
        #expect(written.all == ["[]"])
    }

    @Test("a link by hand stands before the same computer found on the tailnet")
    func linkWins() async {
        let link = FusedServer(name: "box", host: "arch.tail.ts.net", port: 5000, key: "k")
        let asked = Tally()
        let found = servers(linked: [link], around: [Self.arch]) {
            asked.add($0.id)
            return .welcome
        }
        #expect(await found.ready() == [link])
        #expect(asked.all == ["arch.tail.ts.net:5000"])
    }

    @Test("many who ask at once cause one look, and a fresh list causes none")
    func oneLook() async {
        let asked = Tally()
        let found = servers(around: [Self.arch]) {
            asked.add($0.id)
            try? await Task.sleep(for: .milliseconds(30))
            return .welcome
        }
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<20 { group.addTask { await found.ready().count } }
            for await count in group { #expect(count == 1) }
        }
        #expect(asked.all.count == 1)
    }

    @Test("nothing that prints a server prints its password")
    func passwordStaysHidden() async throws {
        let link = FusedServer(name: "box", host: "box", port: 1, key: "hunter2")
        let said = Tally()
        let found = servers(linked: [link], around: [], said: said) { _ in .welcome }
        let report = String(decoding: try JSONEncoder().encode(await found.report()), as: UTF8.self)
        for text in ["\(link)", String(reflecting: link), report] + said.all { #expect(!text.contains("hunter2")) }
    }
}

@Suite("Linking by hand")
struct LinkedServersTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a link is kept for its owner alone, replaced by a newer one, and forgotten by name")
    func keeps() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let linked = LinkedServers(stateDirectory: folder)
        #expect(linked.all().isEmpty)
        try linked.add(FusedServer(name: "arch", host: "arch", port: 4098, key: "old"))
        try linked.add(FusedServer(name: "arch", host: "ARCH", port: 4098, key: "new"))
        #expect(linked.all().map(\.key) == ["new"])
        let mode = try FileManager.default.attributesOfItem(atPath: linked.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        #expect(try linked.remove("nobody").isEmpty)
        #expect(try linked.remove("Arch").count == 1)
        #expect(linked.all().isEmpty)
    }

    @Test("the words after link")
    func parses() {
        #expect(LinkCommand.parse([]) == .list)
        #expect(LinkCommand.parse(["-"]) == .addFromInput)
        #expect(LinkCommand.parse(["--remove", "arch"]) == .remove("arch"))
        #expect(LinkCommand.parse(["nonsense"]) == nil)
        #expect(LinkCommand.parse(["a", "b"]) == nil)
        let link = "tailscode://connect?v=1&host=arch&port=4098&agent=claude&name=Arch&key=pw"
        #expect(LinkCommand.parse([link]) == .add(FusedServer(name: "Arch", host: "arch", port: 4098, key: "pw")))
        #expect(BridgeVersion.unknownCommand(["tailscode-server", "link"]) == nil)
    }
}

@Suite("Remembering who had a file")
struct FusedHoldersTests {
    @Test("remembered while it is read, forgotten after, and never more than so many")
    func bounded() async {
        let clock = Clock()
        let holders = FusedHolders(life: 100, most: 2, clock: { clock.read() })
        await holders.remember("arch", for: "a")
        for _ in 0..<3 {
            clock.pass(80)
            #expect(await holders.holder(of: "a") == "arch")
        }
        clock.pass(1)
        await holders.remember("arch", for: "b")
        clock.pass(1)
        await holders.remember("arch", for: "c")
        #expect(await holders.count == 2)
        #expect(await holders.holder(of: "a") == nil)
        clock.pass(101)
        #expect(await holders.holder(of: "c") == nil)
    }
}

@Suite("A ticket for a file on another server")
struct FusedTicketTests {
    @Test("it keeps its name when the other server gives the file a new address")
    func renewed() async {
        let tickets = FileTickets()
        let ask = FusedAsk(route: "/files/model", fields: ["path": "/a.mkv", "rev": nil])
        var file = FusedFile(name: .init(server: "arch:4098", ask: ask, place: "model"), address: "/files/raw?ticket=1")
        let ticket = await tickets.issue(.elsewhere(file))
        file.address = "/files/raw?ticket=2"
        #expect(await tickets.issue(.elsewhere(file)) == ticket)
        #expect(await tickets.file(for: ticket) == .elsewhere(file))
        #expect(await tickets.path(for: ticket) == nil)
        #expect(await tickets.issue(path: "/a.mkv") != ticket)
        let still = FusedFile(name: .init(server: "arch:4098", ask: ask, place: "still"), address: file.address)
        #expect(await tickets.issue(.elsewhere(still)) != ticket)
    }
}

/// Another server of the person's, small enough to say exactly what it was asked.
private struct OtherServer {
    let server: FusedServer
    let asked: Tally
    let serving: Task<Void, any Error>

    static func start(_ routes: (Router<BasicRequestContext>, Tally) -> Void) async -> OtherServer {
        let asked = Tally()
        let router = Router()
        routes(router, asked)
        let (ports, bound) = AsyncStream<Int>.makeStream()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: ServerIdentity.program),
            onServerRunning: { bound.yield($0.localAddress?.port ?? 0) })
        let serving = Task { try await app.runService() }
        let port = await ports.first { _ in true } ?? 0
        return OtherServer(
            server: FusedServer(name: "other", host: "127.0.0.1", port: port, key: "pw"), asked: asked,
            serving: serving)
    }
}

/// What a relayed answer writes, taken a piece at a time and as slowly as a test likes.
private struct Taken: ResponseBodyWriter {
    final class Bytes: @unchecked Sendable { var data = Data() }
    let bytes: Bytes
    var pause: Duration = .zero

    mutating func write(_ buffer: ByteBuffer) async throws {
        if pause > .zero { try await Task.sleep(for: pause) }
        bytes.data.append(contentsOf: buffer.readableBytesView)
    }

    consuming func finish(_ trailingHeaders: HTTPFields?) async throws {}
}

@Suite("Reading from another server")
struct FusionTests {
    private func with(
        _ other: OtherServer, gate: TailnetGate? = nil, patience: Fusion.Patience = .init(),
        _ body: (Fusion) async throws -> Void
    ) async throws {
        let client = Fusion.makeClient()
        let server = other.server
        let fusion = Fusion(
            client: client,
            servers: FusedServers(
                port: 1, linked: { [server] }, neighbours: { [] },
                greet: { await Fusion.greet($0, client: client, within: .seconds(5)) }, log: { _ in }),
            gate: gate, patience: patience)
        var failure: (any Error)?
        do { try await body(fusion) } catch { failure = error }
        try await client.shutdown()
        other.serving.cancel()
        if let failure { throw failure }
    }

    private func bytes(_ response: Response, pause: Duration = .zero) async throws -> Data {
        let taken = Taken.Bytes()
        try await response.body.write(Taken(bytes: taken, pause: pause))
        return taken.data
    }

    private static let ask = FusedAsk(route: "/files/ticket", fields: ["path": "/film"])

    private static func filesRoute(_ router: Router<BasicRequestContext>, _ asked: Tally) {
        router.get("health") { _, _ in "ok" }
        router.get("files/raw") { request, _ -> Response in
            let headers = request.headers
            asked.add(
                "\(request.uri.string) range=\(headers[.range] ?? "-") marked=\(headers[Fusion.marker] ?? "-") "
                    + "signed=\(headers[.authorization] == "Basic " + Data("claude:pw".utf8).base64EncodedString())")
            switch request.uri.queryParameters.get("path") {
            case "/film":
                return Response(
                    status: .partialContent,
                    headers: [.contentRange: "bytes 5-9/10", .contentType: "video/mp4", .setCookie: "no"],
                    body: .init(byteBuffer: ByteBuffer(string: "bytes")))
            case "/shut": return Response(status: .unauthorized)
            default: return Response(status: .notFound)
            }
        }
    }

    @Test("the range, the mark and the server's own password go on; the file's headers come back")
    func relays() async throws {
        let other = await OtherServer.start(Self.filesRoute)
        try await with(other) { fusion in
            let read = FusedRead.raw(query: "path=/film")
            let request = get("/files/raw?path=/film", [.range: "bytes=5-9", .authorization: "Basic client"])
            let answer = try #require(await fusion.answer(read, request, access: .password))
            #expect(answer.status == .partialContent)
            #expect(answer.headers[.contentRange] == "bytes 5-9/10")
            #expect(answer.headers[.setCookie] == nil)
            #expect(try await bytes(answer) == Data("bytes".utf8))
            #expect(
                other.asked.all == [
                    "/files/raw?path=/film range=bytes=0-0 marked=1 signed=true",
                    "/files/raw?path=/film range=bytes=5-9 marked=1 signed=true",
                ])
            _ = await fusion.answer(read, request, access: .password)
            #expect(other.asked.all.count == 3)
        }
    }

    @Test("a file nobody has is nobody's, and a refusal between servers is not the client's 401")
    func missingAndShut() async throws {
        let other = await OtherServer.start(Self.filesRoute)
        try await with(other) { fusion in
            let nowhere = await fusion.answer(.raw(query: "path=/none"), get("/"), access: .password)
            #expect(nowhere == nil)
            let missing = await fusion.missing("not readable", get("/"), access: .password)
            #expect(missing.status == .notFound)
            let said = try await bytes(missing)
            #expect(try JSONDecoder().decode([String: String].self, from: said) == ["error": "not readable"])
            #expect(await fusion.answer(.raw(query: "path=/shut"), get("/"), access: .password) == nil)
        }
    }

    @Test("what another server asks is never put to a third")
    func noCircles() async throws {
        let other = await OtherServer.start(Self.filesRoute)
        try await with(other) { fusion in
            let marked = get("/", [Fusion.marker: "1"])
            #expect(await fusion.answer(.raw(query: "path=/film"), marked, access: .password) == nil)
            #expect(
                await fusion.tickets(
                    Self.ask, of: .file(path: "/film"), places: [FusedAsk.whole], marked, access: .password
                ) { $0.address } == nil)
            let file = FusedFile(name: .init(server: other.server.id, ask: Self.ask, place: ""), address: "/files/raw?ticket=1")
            #expect(await fusion.stream(file, marked) { _ in } == nil)
            #expect(other.asked.all.isEmpty)
        }
    }

    @Test("only the person is read to from their other servers")
    func onlyThePerson() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cli = folder.appendingPathComponent("tailscale").path
        let script = "#!/bin/sh\necho '{\"Self\": {\"UserID\": 7}, \"User\": {\"7\": {\"LoginName\": \"me@example.com\"}}}'\n"
        FileManager.default.createFile(atPath: cli, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755])
        let gate = TailnetGate(policy: .allow(["friend@example.com"]), cli: cli)
        let other = await OtherServer.start(Self.filesRoute)
        try await with(other, gate: gate) { fusion in
            #expect(await fusion.isPersons(.password))
            #expect(await fusion.isPersons(.tailnet(TailnetPeer(login: "Me@example.com"))))
            #expect(await !fusion.isPersons(.tailnet(TailnetPeer(login: "friend@example.com"))))
            #expect(await !fusion.isPersons(.tailnet(TailnetPeer(login: "me@example.com", tags: ["tag:ci"]))))
            #expect(await !fusion.isPersons(.open))
            #expect(await !fusion.isPersons(.ticket))
            #expect(await !fusion.isPersons(nil))
            let friend = AccessGrant.tailnet(TailnetPeer(login: "friend@example.com"))
            #expect(await fusion.answer(.raw(query: "path=/film"), get("/"), access: friend) == nil)
            #expect(other.asked.all.isEmpty)
        }
    }

    @Test("a ticket the other server has forgotten is asked for once more")
    func renewsTicket() async throws {
        let other = await OtherServer.start { router, asked in
            router.get("health") { _, _ in "ok" }
            router.get("files/raw") { request, _ -> Response in
                let fresh = request.uri.queryParameters.get("ticket") == "new"
                asked.add(request.uri.string)
                return Response(status: fresh ? .ok : .notFound, body: .init(byteBuffer: ByteBuffer(string: "film")))
            }
            router.post("files/ticket") { _, _ in
                asked.add("ticket")
                return jsonResponse(FileTicketAnswer(url: "/files/raw?ticket=new", size: 4, mime: "video/mp4"))
            }
        }
        try await with(other) { fusion in
            let old = FusedFile(
                name: .init(server: other.server.id, ask: Self.ask, place: ""), address: "/files/raw?ticket=old")
            let kept = Tally()
            let answer = try #require(await fusion.stream(old, get("/")) { kept.add($0.address) })
            #expect(try await bytes(answer) == Data("film".utf8))
            #expect(kept.all == ["/files/raw?ticket=new"])
            #expect(other.asked.all == ["/files/raw?ticket=old", "ticket", "/files/raw?ticket=new"])
        }
    }

    @Test("a model's tickets are each put behind one of ours, and all else it says is passed on")
    func modelTickets() async throws {
        let other = await OtherServer.start { router, asked in
            router.get("health") { _, _ in "ok" }
            router.get("files/raw") { request, _ -> Response in
                asked.add(request.uri.string)
                return Response(status: .partialContent)
            }
            router.post("files/model") { request, _ -> Response in
                asked.add(String(buffer: try await request.body.collect(upTo: 1024)))
                let body = #"{"model":{"url":"/files/raw?ticket=m","size":3},"still":{"url":"http://evil/","size":1},"parts":7}"#
                return Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: body)))
            }
        }
        try await with(other) { fusion in
            let ask = FusedAsk(route: "/files/model", fields: ["path": "/a.blend", "rev": "m1", "format": nil], again: true)
            let kept = Tally()
            let answer = try #require(
                await fusion.tickets(
                    ask, of: .file(path: "/a.blend", rev: "m1"), places: ["model", "still"], get("/"), access: .password
                ) { file in
                    #expect(file.name.ask.again == false)
                    kept.add("\(file.name.place) \(file.address)")
                    return "/files/raw?ticket=ours"
                })
            let said = try await bytes(answer)
            let object = try #require(try JSONSerialization.jsonObject(with: said) as? [String: Any])
            #expect((object["model"] as? [String: Any])?["url"] as? String == "/files/raw?ticket=ours")
            #expect(object["parts"] as? Int == 7)
            #expect(kept.all == ["model /files/raw?ticket=m"])
            #expect(other.asked.all == ["/files/raw?path=%2Fa.blend&rev=m1", #"{"again":true,"path":"\/a.blend","rev":"m1"}"#])
        }
    }

    @Test("a file is only called missing when every server was asked")
    func missingOrUnknown() async throws {
        let other = await OtherServer.start(Self.filesRoute)
        try await with(other) { fusion in
            _ = await fusion.servers.ready()
            #expect(await fusion.missing("not readable", get("/"), access: .password).status == .notFound)
            await fusion.servers.missed(other.server)
            #expect(await fusion.missing("not readable", get("/"), access: .password).status == .serviceUnavailable)
            #expect(await fusion.missing("not readable", get("/"), access: nil).status == .notFound)
        }
    }

    private static func slowRoute(pieces: Int, gap: Duration) -> (Router<BasicRequestContext>, Tally) -> Void {
        { router, _ in
            router.get("health") { _, _ in "ok" }
            router.get("files/raw") { request, _ -> Response in
                guard request.headers[.range] == nil else { return Response(status: .rangeNotSatisfiable) }
                return Response(
                    status: .ok,
                    body: ResponseBody { writer in
                        for piece in 0..<pieces {
                            if piece > 0 { try await Task.sleep(for: gap) }
                            try await writer.write(ByteBuffer(repeating: UInt8(piece), count: 1 << 16))
                        }
                        try await writer.finish(nil)
                    })
            }
        }
    }

    @Test("a player that pauses longer than a piece may take still gets the whole film")
    func pausedPlayer() async throws {
        let other = await OtherServer.start(Self.slowRoute(pieces: 6, gap: .zero))
        var patience = Fusion.Patience()
        patience.piece = .milliseconds(150)
        try await with(other, patience: patience) { fusion in
            let answer = try #require(await fusion.answer(.raw(query: "path=/film"), get("/"), access: .password))
            #expect(try await bytes(answer, pause: .milliseconds(250)).count == 6 << 16)
        }
    }

    @Test("a server that falls silent halfway ends the answer rather than holding it for good")
    func stalls() async throws {
        let other = await OtherServer.start(Self.slowRoute(pieces: 2, gap: .seconds(20)))
        var patience = Fusion.Patience()
        patience.piece = .milliseconds(200)
        try await with(other, patience: patience) { fusion in
            let answer = try #require(await fusion.answer(.raw(query: "path=/film"), get("/"), access: .password))
            let started = ContinuousClock.now
            await #expect(throws: (any Error).self) { try await bytes(answer) }
            #expect(ContinuousClock.now - started < .seconds(5))
        }
    }
}
