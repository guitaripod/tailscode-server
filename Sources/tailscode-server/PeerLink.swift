import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Why a host could not be asked.
enum PeerLinkFailure: Error, Sendable, Equatable {
    /// The machine did not answer: asleep, off the tailnet, restarting. Asked again later.
    case away(String)
    /// The machine answered no, and asking again will not change that.
    case refused(String)

    var words: String {
        switch self {
        case .away(let text), .refused(let text): return text
        }
    }
}

/// The road from a lead to the bridge its peer runs on: this bridge itself, or another one over
/// the tailnet with the grant the person's client obtained for it.
protocol PeerLink: Sendable {
    func start(_ request: PeerHostStart) async -> Result<PeerRunReport, PeerLinkFailure>
    func report(_ id: String, after: Int, wait: TimeInterval) async -> Result<PeerRunReport, PeerLinkFailure>
    func message(_ id: String, text: String) async -> Result<PeerRunReport, PeerLinkFailure>
    func stop(_ id: String) async
    func patch(_ id: String) async -> Result<String, PeerLinkFailure>
    func transcript(_ id: String, from: Int) async -> Result<String, PeerLinkFailure>
    func messages(_ id: String) async -> Result<[Message], PeerLinkFailure>
    /// A page of a conversation on that machine, the newest or the one before message `before`.
    func chat(_ id: String, before: Int?) async -> Result<String, PeerLinkFailure>
}

struct LocalPeerLink: PeerLink {
    let host: PeerHost
    let store: SessionStore

    func start(_ request: PeerHostStart) async -> Result<PeerRunReport, PeerLinkFailure> {
        await host.start(request).mapError { .refused($0.words) }
    }

    func report(_ id: String, after: Int, wait: TimeInterval) async -> Result<PeerRunReport, PeerLinkFailure> {
        guard let report = await host.report(id, after: after, wait: wait) else {
            return .failure(.refused("This machine no longer has that run."))
        }
        return .success(report)
    }

    func message(_ id: String, text: String) async -> Result<PeerRunReport, PeerLinkFailure> {
        await host.message(id, text: text).mapError { .refused($0.words) }
    }

    func stop(_ id: String) async { await host.stop(id) }

    func patch(_ id: String) async -> Result<String, PeerLinkFailure> {
        guard let patch = await host.patch(id) else { return .failure(.refused("The run handed back no change.")) }
        return .success(patch)
    }

    func transcript(_ id: String, from: Int) async -> Result<String, PeerLinkFailure> {
        guard let text = await host.transcript(id, from: from) else {
            return .failure(.refused("This machine no longer has that run."))
        }
        return .success(text)
    }

    func messages(_ id: String) async -> Result<[Message], PeerLinkFailure> {
        guard let messages = await host.messages(id) else {
            return .failure(.refused("This machine no longer has that run."))
        }
        return .success(messages)
    }
}

extension LocalPeerLink {
    func chat(_ id: String, before: Int?) async -> Result<String, PeerLinkFailure> {
        guard let page = await host.chatPage(id, before: before) else {
            return .failure(.refused("That chat is not on this machine any more."))
        }
        return .success(page)
    }
}

/// Another bridge, asked over HTTP with the lead's grant for it.
struct RemotePeerLink: PeerLink {
    let address: String
    let grant: String
    let machine: String

    private func request(
        _ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval
    ) async -> Result<Data, PeerLinkFailure> {
        let base = address.hasSuffix("/") ? String(address.dropLast()) : address
        guard let url = URL(string: base + path) else { return .failure(.refused("\(address) is not an address.")) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(grant, forHTTPHeaderField: "X-Peer-Grant")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300: return .success(data)
            case 401, 403:
                return .failure(.refused("\(machine) refused the lead's leave to run there. Send the message again from the app to renew it."))
            case 404:
                let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
                return .failure(.refused(detail ?? "\(machine)'s server does not take peer runs; it needs updating."))
            case 502, 503, 504: return .failure(.away("\(machine) is restarting."))
            default:
                let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
                return .failure(.refused(detail ?? "\(machine) answered \(status)."))
            }
        } catch {
            return .failure(.away("\(machine) does not answer."))
        }
    }

    private func decoded(_ result: Result<Data, PeerLinkFailure>) -> Result<PeerRunReport, PeerLinkFailure> {
        result.flatMap { data in
            guard let report = try? JSONCoding.decoder.decode(PeerRunReport.self, from: data) else {
                return .failure(.refused("\(machine) answered with something that is not a run."))
            }
            return .success(report)
        }
    }

    func start(_ request: PeerHostStart) async -> Result<PeerRunReport, PeerLinkFailure> {
        guard let body = try? JSONCoding.encoder.encode(request) else { return .failure(.refused("The run could not be written.")) }
        return decoded(await self.request("POST", "/peers/runs", body: body, timeout: 300))
    }

    func report(_ id: String, after: Int, wait: TimeInterval) async -> Result<PeerRunReport, PeerLinkFailure> {
        decoded(
            await request("GET", "/peers/runs/\(id)?after=\(after)&wait=\(Int(wait))", timeout: wait + 20))
    }

    func message(_ id: String, text: String) async -> Result<PeerRunReport, PeerLinkFailure> {
        let body = try? JSONEncoder().encode(["text": text])
        return decoded(await request("POST", "/peers/runs/\(id)/message", body: body, timeout: 300))
    }

    func stop(_ id: String) async {
        _ = await request("POST", "/peers/runs/\(id)/stop", timeout: 30)
    }

    func patch(_ id: String) async -> Result<String, PeerLinkFailure> {
        await request("GET", "/peers/runs/\(id)/patch", timeout: 60).map { String(decoding: $0, as: UTF8.self) }
    }

    func transcript(_ id: String, from: Int) async -> Result<String, PeerLinkFailure> {
        await request("GET", "/peers/runs/\(id)/transcript?from=\(from)", timeout: 60).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    func messages(_ id: String) async -> Result<[Message], PeerLinkFailure> {
        await request("GET", "/peers/runs/\(id)/messages", timeout: 60).flatMap { data in
            guard let messages = try? JSONCoding.decoder.decode([Message].self, from: data) else {
                return .failure(.refused("\(machine) answered with something that is not a conversation."))
            }
            return .success(messages)
        }
    }

    func chat(_ id: String, before: Int?) async -> Result<String, PeerLinkFailure> {
        let name = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? id
        let page = before.map { "?before=\($0)" } ?? ""
        return await request("GET", "/peers/chats/\(name)\(page)", timeout: 60).map {
            String(decoding: $0, as: UTF8.self)
        }
    }
}
