import Foundation
import Testing

@testable import tailscode_server

@Suite("Status says how many phones carry the app, so a desk stops offering it to someone who has it")
struct PhoneCountTests {
    @Test("Every phone that registered counts once, and one silent past the kept month does not")
    func counts() async {
        let pusher = DevicePusher(client: nil, devicesURL: nil)
        #expect(await pusher.phoneCount() == 0)
        await pusher.register(token: "aa", environment: "production")
        await pusher.register(token: "bb", environment: "sandbox")
        await pusher.register(token: "aa", environment: "production")
        #expect(await pusher.phoneCount() == 2)
        #expect(await pusher.phoneCount(now: Date().addingTimeInterval(31 * 86400)) == 0)
    }

    @Test("Status carries the count, and a bridge that never heard from a phone says none")
    func statusCarriesIt() throws {
        let seen = BridgeStatus(
            agent: "claude", model: "sonnet", version: "1.76.0", authenticated: true, access: nil,
            proto: 2, epoch: "e", turnWait: 2, marks: 2, queue: 1, phones: 2)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(seen)) as? [String: Any]
        #expect(object?["phones"] as? Int == 2)
        let none = BridgeStatus(
            agent: "claude", model: "sonnet", version: "1.76.0", authenticated: true, access: nil,
            proto: 2, epoch: "e", turnWait: 2, marks: 2, queue: 1)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(none)) as? [String: Any]
        #expect(plain?["phones"] as? Int == 0)
    }
}
