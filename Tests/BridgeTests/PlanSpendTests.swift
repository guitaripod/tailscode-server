import Foundation
import Testing

@testable import tailscode_server

@Suite("What a plan's windows have cost here")
struct PlanSpendTests {
    private let now = Date(timeIntervalSince1970: 1_798_512_000)

    private func line(_ id: String, at: Date, model: String = "claude-opus-5-6", output: Int = 1_000_000) -> String {
        """
        {"type":"assistant","uuid":"\(UUID().uuidString)","timestamp":"\(BridgeTimestamps.string(at))","message":{"id":"\(id)","role":"assistant","model":"\(model)","content":[],"usage":{"input_tokens":0,"output_tokens":\(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
        """
    }

    private func read(_ lines: [String], into slots: inout SpendSlots, from offset: Int = 0) -> Int {
        PlanSpendScan.read(
            Data(lines.joined(separator: "\n").utf8), from: offset,
            since: now.addingTimeInterval(-SpendSlots.keeps), into: &slots)
    }

    @Test("A call written on several lines, or copied by a fork, is counted once")
    func countsOnce() {
        var slots = SpendSlots()
        let at = now.addingTimeInterval(-3600)
        _ = read([line("a", at: at), line("a", at: at), line("b", at: at), ""], into: &slots)
        _ = read([line("a", at: at), line("c", at: at), ""], into: &slots)
        #expect(abs(slots.spent(since: at.addingTimeInterval(-600)) - 60) < 1e-6)
    }

    @Test("A line still being written waits for the next look, which starts where the last ended")
    func resumes() {
        var slots = SpendSlots()
        let at = now.addingTimeInterval(-3600)
        let first = line("a", at: at) + "\n"
        let whole = first + line("b", at: at)
        let end = PlanSpendScan.read(
            Data(whole.utf8), from: 0, since: .distantPast, into: &slots)
        #expect(end == first.utf8.count)
        #expect(abs(slots.spent(since: .distantPast) - 20) < 1e-6)
        _ = PlanSpendScan.read(Data((whole + "\n").utf8), from: end, since: .distantPast, into: &slots)
        #expect(abs(slots.spent(since: .distantPast) - 40) < 1e-6)
    }

    @Test("Only what came after the window opened counts, and only the model a window is for")
    func windowsAndFamilies() {
        var slots = SpendSlots()
        let opened = Date(timeIntervalSince1970: 1_798_146_000)
        _ = read(
            [
                line("old", at: opened.addingTimeInterval(-10)), line("new", at: opened.addingTimeInterval(10)),
                line("fable", at: opened.addingTimeInterval(400), model: "claude-fable-5-2"),
                line("local", at: opened.addingTimeInterval(400), model: "qwen-claude-like"), "",
            ], into: &slots)
        #expect(abs(slots.spent(since: opened) - 60) < 1e-6)
        #expect(abs(slots.spent(since: opened, family: "Fable") - 40) < 1e-6)
    }

    @Test("What no open window can reach is forgotten, and the rest survives being saved")
    func prunesAndSaves() throws {
        var slots = SpendSlots()
        slots.count(id: "a", model: "claude-opus-5-6", usd: 5, at: now.addingTimeInterval(-9 * 86_400))
        slots.count(id: "b", model: "claude-opus-5-6", usd: 7, at: now)
        slots.offsets = ["gone": 1, "here": 2]
        slots.prune(now: now) { $0 == "here" }
        #expect(slots.spent(since: .distantPast) == 7)
        #expect(slots.offsets == ["here": 2])
        let copy = try JSONDecoder().decode(SpendSlots.self, from: JSONEncoder().encode(slots))
        #expect(copy == slots)
        var again = copy
        again.count(id: "b", model: "claude-opus-5-6", usd: 7, at: now)
        #expect(again.spent(since: .distantPast) == 7)
    }

    @Test("A machine that cannot read the plan hands out the same money, by the hour and then by the slot")
    func tableAddsUpToTheSame() {
        var slots = SpendSlots()
        let opened = Date(timeIntervalSince1970: 1_798_146_000)
        let ages: [TimeInterval] = [0, 400, 5 * 3600, 30 * 3600, 90 * 3600]
        for (index, back) in ages.enumerated() {
            slots.count(id: "\(index)", model: "claude-opus-5-6", usd: 1, at: now.addingTimeInterval(-back))
        }
        slots.count(id: "old", model: "claude-opus-5-6", usd: 100, at: opened.addingTimeInterval(-10))
        slots.count(id: "f", model: "claude-fable-5-2", usd: 3, at: now)
        let table = slots.table(now: now)
        #expect(table.map(\.model) == ["claude-fable-5-2", "claude-opus-5-6"])
        let since = Int(opened.timeIntervalSince1970)
        var total = 0.0
        for model in table { for (at, usd) in zip(model.at, model.usd) where at >= since { total += usd } }
        #expect(abs(total - slots.spent(since: opened)) < 1e-6 && abs(total - 8) < 1e-6)
    }

    private func gauge(_ fraction: Double, resets: TimeInterval, key: String = "weekly_all") -> UsageGauge {
        UsageGauge(
            key: key, label: key, fraction: fraction,
            resetsAt: BridgeTimestamps.string(now.addingTimeInterval(resets)), trustedReset: true)
    }

    @Test("A window opened where the last one ended, unless the percent fell or the reset moved early")
    func openings() {
        var openings = WindowOpenings()
        let usual = now.addingTimeInterval(86_400 - 7 * 86_400)
        #expect(openings.opening(of: gauge(0.5, resets: 86_400), now: now) == usual)
        #expect(openings.opening(of: gauge(0.49, resets: 86_400), now: now) == usual)
        #expect(openings.opening(of: gauge(0.01, resets: 86_400), now: now) == now)
        let later = now.addingTimeInterval(600)
        #expect(openings.opening(of: gauge(0.04, resets: 86_400), now: later) == now)
        #expect(openings.opening(of: gauge(0.4, resets: 3 * 86_400), now: later) == nil)
        #expect(openings.opening(of: gauge(0.45, resets: 3 * 86_400), now: later) == nil)
        #expect(openings.opening(of: gauge(0.1, resets: 3600, key: "extra_usage"), now: now) == nil)
    }

    @Test("The window after one that ended on time opens at that reset")
    func nextWindow() {
        var openings = WindowOpenings()
        _ = openings.opening(of: gauge(0.9, resets: 60), now: now)
        let after = now.addingTimeInterval(120)
        let reset = now.addingTimeInterval(60)
        #expect(openings.opening(of: gauge(0.02, resets: 60 + 7 * 86_400), now: after) == reset)
    }
}
