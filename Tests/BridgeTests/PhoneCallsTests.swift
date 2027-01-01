import Foundation
import Logging
import NIOCore
import NIOPosix
import PairingKit
import Synchronization
import Testing

@testable import tailscode_server

/// What a stand-in phone was told, and what it says.
private final class Phone: Sendable {
    private let state: Mutex<(answers: [PairingCall.Answer?], calls: [String])>

    init(_ answers: PairingCall.Answer?...) { state = Mutex((answers, [])) }

    var calls: [String] { state.withLock { $0.calls } }

    func answer(_ address: String) -> PairingCall.Answer? {
        state.withLock { state in
            state.calls.append(address)
            return state.answers.count > 1 ? state.answers.removeFirst() : state.answers.first ?? nil
        }
    }
}

private let studio = PairingLink(host: "studio.tail1234.ts.net", port: 4098, agent: .claude, name: "Studio")!
private let hand = TailnetNeighbour(name: "phone", dnsName: nil, addresses: ["100.64.0.9"])
/// Rounds follow each other at once and the calling goes on until it is stopped, so a test waits for what happened and
/// not for a time a busy computer may not keep.
private func unhurried(takenFor: Duration) -> PhoneCallPace {
    PhoneCallPace(
        eager: .milliseconds(5), eagerFor: .seconds(60), patient: .milliseconds(5), until: .seconds(60),
        listFor: .milliseconds(1), takenFor: takenFor)
}

private func eventually(_ holds: () -> Bool) async -> Bool {
    for _ in 0..<2000 where !holds() { try? await Task.sleep(for: .milliseconds(5)) }
    return holds()
}

@Suite("Calling the person's phones") struct PhoneCallsTests {
    private static let status = Data("""
        {"Self": {"UserID": 42, "OS": "linux"},
         "Peer": {
          "a": {"HostName": "localhost", "DNSName": "iphone.tail1234.ts.net.", "OS": "iOS", "UserID": 42, "Online": true, "TailscaleIPs": ["100.64.0.9", "fd7a:115c:a1e0::9"]},
          "b": {"HostName": "localhost", "DNSName": "ipad.tail1234.ts.net.", "OS": "iOS", "UserID": 42, "Online": false, "TailscaleIPs": ["100.64.0.10"]},
          "c": {"HostName": "friend", "DNSName": "friend.tail1234.ts.net.", "OS": "iOS", "UserID": 7, "Online": true, "TailscaleIPs": ["100.64.0.11"]},
          "d": {"HostName": "kiosk", "DNSName": "kiosk.tail1234.ts.net.", "OS": "iOS", "UserID": 42, "Online": true, "Tags": ["tag:kiosk"], "TailscaleIPs": ["100.64.0.12"]},
          "e": {"HostName": "laptop", "DNSName": "laptop.tail1234.ts.net.", "OS": "macOS", "UserID": 42, "Online": true, "TailscaleIPs": ["100.64.0.13"]}}}
        """.utf8)

    @Test("only the person's own phones that are up are called")
    func picksTheirPhones() {
        let phones = TailnetNeighbour.own(statusJSON: Self.status, running: TailnetNeighbour.phones)
        #expect(phones.map(\.name) == ["iphone"])
        #expect(phones.first?.addresses.first == "100.64.0.9")
        #expect(TailnetNeighbour.own(statusJSON: Self.status).map(\.name) == ["laptop"])
    }

    @Test("a phone is called until it takes the call, and then left alone")
    func callsUntilTaken() async {
        let phone = Phone(nil, .busy, .taken)
        let rounds = Mutex(0)
        let calls = PhoneCalls(
            link: { studio }, phones: { rounds.withLock { $0 += 1 }; return [hand] },
            dial: { address, _ in phone.answer(address) }, pace: unhurried(takenFor: .seconds(60)))
        #expect(await calls.start())
        #expect(await eventually { phone.calls.count == 3 })
        let taken = rounds.withLock { $0 }
        #expect(await eventually { rounds.withLock { $0 } > taken + 3 })
        #expect(phone.calls == ["100.64.0.9", "100.64.0.9", "100.64.0.9"])
        await calls.stop()
    }

    @Test("a phone that took a call is called again later, and by the next pair at once")
    func callsAgain() async {
        let phone = Phone(.taken)
        let soon = PhoneCalls(
            link: { studio }, phones: { [hand] }, dial: { address, _ in phone.answer(address) },
            pace: unhurried(takenFor: .milliseconds(20)))
        _ = await soon.start()
        #expect(await eventually { phone.calls.count >= 2 })
        await soon.stop()

        let other = Phone(.taken)
        let calls = PhoneCalls(
            link: { studio }, phones: { [hand] }, dial: { address, _ in other.answer(address) },
            pace: unhurried(takenFor: .seconds(60)))
        for expected in 1...2 {
            _ = await calls.start()
            #expect(await eventually { other.calls.count == expected })
        }
        await calls.stop()
    }

    @Test("the calling ends by itself")
    func ends() async {
        let phone = Phone(.busy)
        let pace = PhoneCallPace(eager: .milliseconds(1), eagerFor: .milliseconds(1), patient: .milliseconds(1), until: .milliseconds(20))
        let calls = PhoneCalls(link: { studio }, phones: { [hand] }, dial: { address, _ in phone.answer(address) }, pace: pace)
        _ = await calls.start()
        await calls.finished()
        #expect(!phone.calls.isEmpty)
    }

    @Test("without a link that needs no password nobody is called")
    func needsAnOpenDoor() async {
        let phone = Phone(.taken)
        let keyed = PairingLink(host: "100.64.0.7", port: 4098, agent: .claude, key: "secret")
        for link in [nil, keyed] {
            let calls = PhoneCalls(link: { link }, phones: { [hand] }, dial: { address, _ in phone.answer(address) }, pace: unhurried(takenFor: .seconds(60)))
            #expect(await !calls.start())
            await calls.finished()
        }
        #expect(phone.calls.isEmpty)
    }

    @Test("a phone that joins the tailnet later is called as well")
    func seesNewPhones() async {
        let phone = Phone(.taken)
        let asked = Mutex(0)
        let calls = PhoneCalls(
            link: { studio }, phones: { asked.withLock { $0 += 1; return $0 > 1 ? [hand] : [] } },
            dial: { address, _ in phone.answer(address) }, pace: unhurried(takenFor: .seconds(60)))
        _ = await calls.start()
        #expect(await eventually { !phone.calls.isEmpty })
        await calls.stop()
    }

    @Test("the pace is eager, then patient, then over")
    func pace() {
        let pace = PhoneCallPace()
        #expect(pace.wait(after: .seconds(0)) == .seconds(3))
        #expect(pace.wait(after: .seconds(899)) == .seconds(3))
        #expect(pace.wait(after: .seconds(900)) == .seconds(60))
        #expect(pace.wait(after: .seconds(3600)) == nil)
    }

    @Test("a call says its line over a real socket and hears the answer, and a closed port is no answer")
    func speaksTheWire() async throws {
        let heard = Mutex(Data())
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        Listening { bytes in
                            heard.withLock { $0.append(bytes) }
                            return PairingCall.Answer.taken.line
                        })
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        let line = PairingCall.line(for: studio)!
        #expect(await PhoneCalls.call("127.0.0.1", port: port, line: line) == .taken)
        #expect(heard.withLock { $0 } == line)
        try await server.close()
        #expect(await PhoneCalls.call("127.0.0.1", port: port, line: line) == nil)
    }
}

private final class Listening: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    private let answer: @Sendable (Data) -> Data

    init(answer: @escaping @Sendable (Data) -> Data) { self.answer = answer }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let reply = answer(Data(unwrapInboundIn(data).readableBytesView))
        context.channel.writeAndFlush(ByteBuffer(bytes: reply), promise: nil)
    }
}
