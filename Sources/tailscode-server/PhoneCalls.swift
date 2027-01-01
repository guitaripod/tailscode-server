import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import PairingKit

/// How often phones are called after a code was printed: every few seconds while the person most likely has the phone in
/// their hand, then once a minute for the rest of an hour, and after that not until the next `pair`.
struct PhoneCallPace: Sendable {
    var eager: Duration = .seconds(3)
    var eagerFor: Duration = .seconds(15 * 60)
    var patient: Duration = .seconds(60)
    var until: Duration = .seconds(60 * 60)
    /// How long the list of phones is good for, since asking for it starts a program.
    var listFor: Duration = .seconds(15)
    /// How long a phone that took the call is left alone. It is called again after that, because a setup screen that
    /// was closed without connecting opens empty.
    var takenFor: Duration = .seconds(60)

    /// How long to wait after a round `elapsed` into the calling, or nil once it is over.
    func wait(after elapsed: Duration) -> Duration? {
        if elapsed >= until { return nil }
        return elapsed < eagerFor ? eager : patient
    }
}

/// Introduces this computer to the phones of the person it belongs to, so the setup screen they are looking at shows it
/// without a code to scan. `pair` starts it; it ends by itself.
actor PhoneCalls {
    typealias Dial = @Sendable (_ address: String, _ line: Data) async -> PairingCall.Answer?

    private let link: @Sendable () async -> PairingLink?
    private let phones: @Sendable () async -> [TailnetNeighbour]
    private let dial: Dial
    private let pace: PhoneCallPace
    private let logger: Logger
    private var calling: Task<Void, Never>?
    /// Which `start` the calling belongs to. A round of an earlier one can still be out when the next begins, and what
    /// it hears then is no longer this one's business.
    private var turn = 0
    private var taken: [String: ContinuousClock.Instant] = [:]
    private var listed: (phones: [TailnetNeighbour], at: ContinuousClock.Instant)?

    init(
        link: @escaping @Sendable () async -> PairingLink?,
        phones: @escaping @Sendable () async -> [TailnetNeighbour],
        dial: @escaping Dial = PhoneCalls.overTCP, pace: PhoneCallPace = PhoneCallPace(),
        logger: Logger = Logger(label: "phone-calls")
    ) {
        self.link = link
        self.phones = phones
        self.dial = dial
        self.pace = pace
        self.logger = logger
    }

    /// Starts calling, or starts the hour again where it was under way. False where there is no link a phone could use
    /// without a password, and then nobody is called.
    func start() async -> Bool {
        guard let link = await link(), let line = PairingCall.line(for: link) else { return false }
        calling?.cancel()
        taken = [:]
        listed = nil
        turn += 1
        calling = Task { [turn] in await self.call(with: line, turn: turn) }
        return true
    }

    func stop() {
        calling?.cancel()
        calling = nil
    }

    /// Waits for the calling to end, for a test.
    func finished() async { await calling?.value }

    private func call(with line: Data, turn: Int) async {
        let clock = ContinuousClock()
        let began = clock.now
        while !Task.isCancelled {
            await round(line, turn: turn)
            guard let wait = pace.wait(after: began.duration(to: clock.now)) else { return }
            try? await Task.sleep(for: wait)
        }
    }

    private func round(_ line: Data, turn: Int) async {
        let now = ContinuousClock.now
        let phones = await list(now)
        guard turn == self.turn else { return }
        let waiting = phones.filter { phone in
            taken[phone.name].map { $0.duration(to: now) >= pace.takenFor } ?? true
        }
        let dial = self.dial
        await withTaskGroup(of: (TailnetNeighbour, PairingCall.Answer?).self) { group in
            for phone in waiting { group.addTask { (phone, await dial(phone.addresses[0], line)) } }
            for await (phone, answer) in group where answer == .taken && turn == self.turn {
                taken[phone.name] = .now
                logger.info("phone took this computer's introduction", metadata: ["phone": "\(phone.name)"])
            }
        }
    }

    private func list(_ now: ContinuousClock.Instant) async -> [TailnetNeighbour] {
        if let listed, listed.at.duration(to: now) < pace.listFor { return listed.phones }
        let phones = await phones()
        listed = (phones, now)
        return phones
    }

    /// One call: connect, say the line, hear the answer. A phone that is not waiting refuses at once; one that is asleep
    /// says nothing, and two seconds is as long as it is waited for.
    static let overTCP: Dial = { address, line in await call(address, port: PairingCall.port, line: line) }

    static func call(_ address: String, port: Int, line: Data) async -> PairingCall.Answer? {
        let heard = NIOLockedValueBox<PairingCall.Answer?>(nil)
        let channel = try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(2))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(AnswerHandler(heard: heard))
                }
            }
            .connect(host: address, port: port)
            .get()
        guard let channel else { return nil }
        let hangUp = channel.eventLoop.scheduleTask(in: .seconds(3)) { channel.close(promise: nil) }
        channel.writeAndFlush(ByteBuffer(bytes: line), promise: nil)
        try? await channel.closeFuture.get()
        hangUp.cancel()
        return heard.withLockedValue { $0 }
    }
}

/// Reads the phone's one word and hangs up.
private final class AnswerHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let heard: NIOLockedValueBox<PairingCall.Answer?>
    private var received = Data()

    init(heard: NIOLockedValueBox<PairingCall.Answer?>) { self.heard = heard }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        received.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        guard PairingCall.isWhole(received) || received.count > 64 else { return }
        let answer = PairingCall.Answer(line: received)
        heard.withLockedValue { $0 = answer }
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
}

extension PhoneCalls {
    /// The calls of the running server: the link `pair` prints, read afresh because Tailscale may have been signed in
    /// since the server started, and the phones on the account this computer is signed in with.
    static func live(cli: String?) -> PhoneCalls {
        PhoneCalls(
            link: { await Task.detached { PairingCommand.linkWithoutPassword(.live) }.value },
            phones: {
                guard let cli else { return [] }
                return await Task.detached {
                    TailnetNeighbour.own(
                        statusJSON: Shell.data(cli, ["status", "--json"], timeout: 5), running: TailnetNeighbour.phones)
                }.value
            })
    }
}

/// `POST /pairing/call`: `pair` asks the running server to introduce itself to the person's phones. 202 once it is
/// calling, 409 where a phone could only get in with a password, which is never sent this way.
func registerPhoneCallRoutes(_ router: Router<BridgeRequestContext>, calls: PhoneCalls) {
    router.post("pairing/call") { _, _ in
        guard await calls.start() else {
            return jsonResponse(["error": "this server needs a password, so its code has to be scanned"], status: .conflict)
        }
        return jsonResponse(["calling": true], status: .accepted)
    }
}
