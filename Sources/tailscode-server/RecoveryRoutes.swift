import Foundation
import Hummingbird

/// How the server is keeping itself and the machine answering, for whoever asks.
struct RecoveryReport: Codable, Sendable {
    struct Limits: Codable, Sendable {
        var memoryHigh: UInt64?
        var memoryMax: UInt64?
        var swapMax: UInt64?
        var cpu: String
    }

    struct WatchdogState: Codable, Sendable {
        /// `well`, `ailing` or `off`.
        var state: String
        var detail: String?
        var limit: Double
    }

    /// Whether the server stands in a group of its own, apart from the work it starts.
    var apart: Bool
    var limits: Limits?
    var watchdog: WatchdogState
    /// Percent of the last ten seconds the whole machine, and this server's work, stood waiting
    /// for memory.
    var machineStall: Double?
    var workStall: Double?
    var work: [WorkGroupReading]
    var events: [ReliefEvent]

    static func read(groups: WorkGroups?, warden: Warden?, limit: Double) -> RecoveryReport {
        let reading = warden?.reading
        return RecoveryReport(
            apart: groups != nil,
            limits: groups.map {
                Limits(
                    memoryHigh: $0.limits.memoryHigh, memoryMax: $0.limits.memoryMax,
                    swapMax: $0.limits.swapMax, cpu: cpu($0.limits.share))
            },
            watchdog: watchdog(Watchdog.shared.verdict, limit: limit),
            machineStall: reading?.machineStall, workStall: reading?.workStall,
            work: (reading?.groups ?? []).sorted { $0.footprint > $1.footprint },
            events: warden?.recent ?? [])
    }

    static func cpu(_ share: WorkLimits.Share) -> String {
        switch share {
        case .idle: return "idle"
        case .weight(let weight): return "\(weight)"
        }
    }

    static func watchdog(_ verdict: WatchdogJudge.Verdict, limit: Double) -> WatchdogState {
        guard limit > 0 else { return WatchdogState(state: "off", detail: nil, limit: 0) }
        switch verdict {
        case .well: return WatchdogState(state: "well", detail: nil, limit: limit)
        case .ailing(let what, _), .failed(let what, _):
            return WatchdogState(state: "ailing", detail: what, limit: limit)
        }
    }
}

/// `GET /recovery`: what the server holds apart, what each conversation's processes hold, and
/// what it ended to keep the machine answering. Keys are added to and never renamed.
func registerRecoveryRoutes(
    _ router: Router<BridgeRequestContext>, groups: WorkGroups?, warden: Warden?
) {
    let limit = Watchdog.Settings.limit(environment: ProcessInfo.processInfo.environment)
    router.get("recovery") { _, _ -> Response in
        let report = RecoveryReport.read(groups: groups, warden: warden, limit: limit)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(report)
        return Response(
            status: .ok, headers: [.contentType: "application/json"],
            body: .init(byteBuffer: ByteBuffer(bytes: body)))
    }
}
