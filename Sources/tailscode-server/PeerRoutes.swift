import Foundation
import HTTPTypes
import Hummingbird

struct PeerMessageRequest: Codable, Sendable {
    var text: String
}

/// What `GET /sessions/:id/peers` answers: the conversation's roster without its grants, and
/// every run it has started.
struct PeerSessionReport: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var handle: String
        var name: String
        var machine: String
        var model: String
        var label: String?
        var level: String?
        var role: PeerRole
        var copies: Int?
        var chat: PeerChatRef?
    }

    var roster: [Entry]
    var runs: [PeerCard]
}

/// The routes of peer work. `/peers/grant`, `/peers/folder` and `/sessions/:id/peers` are asked by
/// the person's client like any other route; `/peers/runs…` and `/peers/chats/:id` by a lead's bridge
/// holding a grant, which reaches only the chats the grant names;
/// `/peers/tool` by a lead's own tool server on this machine. Paths, keys and answers are read
/// by every installed app and bridge, added to and never renamed.
func registerPeerRoutes(
    _ router: Router<BridgeRequestContext>, desk: PeerDesk, host: PeerHost, keys: PeerKeys, store: SessionStore,
    machine: String
) {
    @Sendable func grantedLead(_ request: Request) async -> String? {
        guard let grant = request.headers[.init("X-Peer-Grant")!] else { return nil }
        return await keys.leadSession(of: grant)
    }

    /// The lead a run request speaks for: the grant's, or, from the person's own client or this
    /// bridge, the run's own lead.
    @Sendable func admitted(_ request: Request, _ context: BridgeRequestContext, run: String) async -> Bool {
        guard request.headers[.init("X-Peer-Grant")!] != nil else { return true }
        guard let lead = await grantedLead(request) else { return false }
        return await host.owns(run, lead: lead)
    }

    router.post("peers/grant") { request, _ in
        guard let body = try? await decodeBody(PeerGrantRequest.self, request), !body.leadSession.isEmpty else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        return jsonResponse(
            await keys.grant(leadSession: body.leadSession, machine: body.leadMachine, chats: body.chats ?? []))
    }

    router.get("peers/folder") { request, _ in
        guard let remote = request.uri.queryParameters.get("remote").map({ String($0) }), !remote.isEmpty else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        let folder = await host.checkout(for: remote)
        return jsonResponse(["folder": folder])
    }

    router.post("peers/runs") { request, _ in
        guard let body = try? await decodeBody(PeerHostStart.self, request, limit: 160 << 20) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        if let grant = request.headers[.init("X-Peer-Grant")!] {
            guard await keys.leadSession(of: grant) == body.lead.session else {
                return jsonResponse(["error": "the grant is for another conversation"], status: .forbidden)
            }
            if let chat = body.chat, await !keys.admitsChat(grant, chat: chat) {
                return jsonResponse(["error": "the grant does not name that chat"], status: .forbidden)
            }
        }
        switch await host.start(body) {
        case .success(let report): return jsonResponse(report)
        case .failure(let failure): return jsonResponse(["error": failure.words], status: .unprocessableContent)
        }
    }

    router.get("peers/chats/:id") { request, context in
        let raw = context.parameters.get("id") ?? ""
        let id = raw.removingPercentEncoding ?? raw
        if let grant = request.headers[.init("X-Peer-Grant")!], await !keys.admitsChat(grant, chat: id) {
            return jsonResponse(["error": "the grant does not name that chat"], status: .forbidden)
        }
        let before = request.uri.queryParameters.get("before").flatMap { Int($0) }
        guard let page = await host.chatPage(id, before: before) else {
            return jsonResponse(["error": "That chat is not on \(machine) any more."], status: .notFound)
        }
        var headers = HTTPFields()
        headers[.contentType] = "text/plain; charset=utf-8"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: page)))
    }

    router.get("peers/runs/:id") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard await admitted(request, context, run: id) else { return jsonResponse(["error": "not found"], status: .notFound) }
        let after = request.uri.queryParameters.get("after").flatMap { Int($0) } ?? -1
        let wait = request.uri.queryParameters.get("wait").flatMap { Double($0) } ?? 0
        guard let report = await host.report(id, after: after, wait: wait) else {
            return jsonResponse(["error": "This machine no longer has that run."], status: .notFound)
        }
        return jsonResponse(report)
    }

    router.get("peers/runs/:id/patch") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard await admitted(request, context, run: id), let patch = await host.patch(id) else {
            return jsonResponse(["error": "The run handed back no change."], status: .notFound)
        }
        var headers = HTTPFields()
        headers[.contentType] = "text/x-diff; charset=utf-8"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: patch)))
    }

    router.get("peers/runs/:id/transcript") { request, context in
        let id = context.parameters.get("id") ?? ""
        let from = request.uri.queryParameters.get("from").flatMap { Int($0) } ?? 0
        guard await admitted(request, context, run: id), let text = await host.transcript(id, from: from) else {
            return jsonResponse(["error": "This machine no longer has that run."], status: .notFound)
        }
        var headers = HTTPFields()
        headers[.contentType] = "text/plain; charset=utf-8"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: text)))
    }

    router.get("peers/runs/:id/messages") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard await admitted(request, context, run: id), let messages = await host.messages(id) else {
            return jsonResponse(["error": "This machine no longer has that run."], status: .notFound)
        }
        return jsonResponse(messages)
    }

    router.post("peers/runs/:id/message") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard await admitted(request, context, run: id) else { return jsonResponse(["error": "not found"], status: .notFound) }
        guard let body = try? await decodeBody(PeerMessageRequest.self, request), !body.text.isEmpty else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        switch await host.message(id, text: body.text) {
        case .success(let report): return jsonResponse(report)
        case .failure(let failure): return jsonResponse(["error": failure.words], status: .unprocessableContent)
        }
    }

    router.post("peers/runs/:id/stop") { request, context in
        let id = context.parameters.get("id") ?? ""
        guard await admitted(request, context, run: id) else { return jsonResponse(["error": "not found"], status: .notFound) }
        await host.stop(id)
        return jsonResponse(["stopped": true])
    }

    router.get("sessions/:id/peers") { _, context in
        let id = context.parameters.get("id") ?? ""
        let roster = await store.peerRoster(id).map { entry in
            PeerSessionReport.Entry(
                handle: entry.handle, name: entry.name,
                machine: entry.server.address == nil ? machine : entry.server.name, model: entry.model,
                label: entry.label, level: entry.level, role: entry.role, copies: entry.copies, chat: entry.chat)
        }
        let runs = await desk.cards(id).compactMap(\.peer)
        return jsonResponse(PeerSessionReport(roster: roster, runs: runs))
    }

    router.post("sessions/:id/peers/:run/stop") { _, context in
        let id = context.parameters.get("id") ?? ""
        let raw = context.parameters.get("run") ?? ""
        let run = raw.removingPercentEncoding ?? raw
        guard await desk.stopFromCard(id, run: run) else {
            return jsonResponse(["error": "no such run going"], status: .notFound)
        }
        return jsonResponse(["ok": true])
    }

    router.post("peers/tool") { request, _ in
        let session = request.headers[.init("X-Peer-Session")!] ?? ""
        let token = request.headers[.init("X-Peer-Lead")!] ?? ""
        guard !session.isEmpty, await keys.admitsLead(session: session, token: token) else {
            return jsonResponse(["error": "unauthorized"], status: .unauthorized)
        }
        guard let buffer = try? await request.body.collect(upTo: 4 << 20),
            let object = (try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView))) as? [String: Any],
            let tool = object["tool"] as? String
        else { return jsonResponse(["error": "bad request"], status: .badRequest) }
        let arguments = object["arguments"] as? [String: Any] ?? [:]
        let answer = await desk.call(session, tool: tool, arguments: PeerArguments(arguments))
        return jsonResponse(answer)
    }
}

/// A tool call's arguments as JSON gave them, carried across actors.
struct PeerArguments: @unchecked Sendable {
    let values: [String: Any]

    init(_ values: [String: Any]) { self.values = values }

    subscript(key: String) -> Any? { values[key] }
}
