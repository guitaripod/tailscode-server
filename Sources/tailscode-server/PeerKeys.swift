import Crypto
import Foundation

/// The bridge's own secret for peer work, and everything signed with it: the token a lead's tool
/// server shows to reach its own bridge, and the grants this bridge hands out so a lead on another
/// machine may start runs here. Signed rather than stored, so a restart forgets nothing and a
/// grant can be checked without a lookup. A grant is never logged.
actor PeerKeys {
    private let key: SymmetricKey
    private var revoked: Set<String> = []
    private let revokedURL: URL

    static let grantLife: TimeInterval = 24 * 3600

    init(stateDirectory: URL) {
        let folder = stateDirectory.appendingPathComponent("peers")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("secret")
        if let data = try? Data(contentsOf: url), data.count == 32 {
            key = SymmetricKey(data: data)
        } else {
            let fresh = SymmetricKey(size: .bits256)
            let bytes = fresh.withUnsafeBytes { Data($0) }
            FileManager.default.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600])
            key = fresh
        }
        revokedURL = folder.appendingPathComponent("revoked.json")
        revoked = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: revokedURL))) ?? []
    }

    init(key: SymmetricKey, stateDirectory: URL) {
        self.key = key
        revokedURL = stateDirectory.appendingPathComponent("revoked.json")
    }

    private func mac(_ text: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
        return Data(code).map { String(format: "%02x", $0) }.joined()
    }

    /// What a lead conversation's tool server shows this bridge to act for that conversation.
    func leadToken(for session: String) -> String { mac("lead:" + session) }

    func admitsLead(session: String, token: String) -> Bool {
        AccessMiddleware.matches(token, leadToken(for: session))
    }

    /// Leave for a lead conversation on another machine to start, follow, message and stop runs
    /// here, and only runs it started itself. It lives a day from when it is made; the client asks
    /// for a fresh one with every message that names a peer here.
    func grant(leadSession: String, machine: String?, now: Date = Date()) -> PeerGrantAnswer {
        let expires = now.addingTimeInterval(Self.grantLife)
        let payload = "\(leadSession)|\(machine ?? "")|\(Int(expires.timeIntervalSince1970))"
        let body = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return PeerGrantAnswer(grant: body + "." + mac(payload), expires: expires)
    }

    /// The lead conversation a grant speaks for, when it is genuine, current and not taken back.
    func leadSession(of grant: String, now: Date = Date()) -> String? {
        let pieces = grant.split(separator: ".", maxSplits: 1).map(String.init)
        guard pieces.count == 2 else { return nil }
        var base = pieces[0].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        guard let data = Data(base64Encoded: base), let payload = String(data: data, encoding: .utf8),
            AccessMiddleware.matches(pieces[1], mac(payload))
        else { return nil }
        let fields = payload.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, let stamp = Double(fields[2]), Date(timeIntervalSince1970: stamp) > now,
            !revoked.contains(fields[0])
        else { return nil }
        return fields[0]
    }

    /// Takes back every grant made for a lead conversation, for when it is deleted.
    func revoke(leadSession: String) {
        revoked.insert(leadSession)
        if let data = try? JSONEncoder().encode(revoked) { try? data.write(to: revokedURL, options: .atomic) }
    }
}
