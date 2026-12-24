import Foundation
import Synchronization
import Testing

@testable import tailscode_server

/// What a person chose on one device is worn on all of them. The promise under test: whatever order
/// devices are heard in and however often, every server ends at the same choices, and what a server does
/// not understand it keeps.
@Suite struct SharedChoiceTests {
    private func choice(_ value: String?, _ at: Int) -> SharedChoice { SharedChoice(value: value, at: at) }

    @Test func everyOrderOfArrivalEndsTheSame() {
        let devices: [[String: SharedChoice]] = [
            ["house:claude": choice("moth", 5), "corner": choice("agent", 9)],
            ["house:claude": choice("koala", 7), "model:opus": choice("fox", 1)],
            ["house:claude": choice(nil, 6), "model:opus": choice(nil, 3), "corner": choice("nothing", 9)],
        ]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0], [2, 2, 1, 0, 1]]
        let ends = orders.map { order in
            var ledger = SharedChoiceLedger()
            for index in order { ledger.merge(devices[index], into: "icons") }
            return ledger
        }
        #expect(ends.allSatisfy { $0 == ends[0] })
        #expect(ends[0].shelves["icons"]?["house:claude"] == choice("koala", 7))
        #expect(ends[0].shelves["icons"]?["model:opus"] == choice(nil, 3))
        #expect(ends[0].shelves["icons"]?["corner"] == choice("nothing", 9))
    }

    @Test func whatIsAlreadyHeldChangesNothing() {
        var ledger = SharedChoiceLedger()
        let arrivals = [["a": choice("x", 2)], ["a": choice("x", 2)], ["a": choice("y", 1)], [:]]
        let changes = arrivals.map { ledger.merge($0, into: "icons") }
        #expect(changes == [true, false, false, false])
    }

    @Test func whatIsNoChoiceIsLeftOutAndTheRestKept() {
        var ledger = SharedChoiceLedger()
        ledger.merge(
            [
                "": choice("x", 1), String(repeating: "k", count: 201): choice("x", 1),
                "long": choice(String(repeating: "v", count: 4097), 1), "before": choice("x", -1),
                "after": choice("x", .max), "good": choice("x", 1),
            ], into: "icons")
        #expect(ledger.shelves["icons"]?.keys.sorted() == ["good"])
        for shelf in ["../icons", "Icons", ""] { ledger.merge(["a": choice("x", 1)], into: shelf) }
        #expect(ledger.shelves.keys.sorted() == ["icons"])
    }

    @Test func aFullShelfLetsGoOfWhatWasTakenBackFirst() {
        var ledger = SharedChoiceLedger()
        var many = Dictionary(uniqueKeysWithValues: (0..<500).map { ("k\($0)", choice("x", $0 + 1)) })
        many["gone"] = choice(nil, 9_000)
        many["new"] = choice("x", 8_000)
        ledger.merge(many, into: "icons")
        let kept = ledger.shelves["icons"] ?? [:]
        #expect(kept.count == 500)
        #expect(kept["gone"] == nil && kept["k0"] == nil && kept["new"] != nil && kept["k1"] != nil)
        for index in 0..<40 { ledger.merge(["a": choice("x", 1)], into: "shelf-\(index)") }
        #expect(ledger.shelves.count == 16)
    }

    @Test func choicesOutliveARestartAndOnlyAChangeIsToldOf() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("choices.json")
        let store = SharedChoiceStore(url: url)
        let told = Mutex(0)
        await store.observe { told.withLock { $0 += 1 } }
        let words = #"{"mark":"a character no server knows"}"#
        let answer = await store.merge(["house:claude": choice(words, 5)], into: "icons")
        #expect(answer == ["house:claude": choice(words, 5)])
        _ = await store.merge(["house:claude": choice(words, 5)], into: "icons")
        #expect(told.withLock { $0 } == 1)
        #expect(await SharedChoiceStore(url: url).shelf("icons") == answer)
        #expect(await SharedChoiceStore(url: url).shelf("other").isEmpty)
    }
}
