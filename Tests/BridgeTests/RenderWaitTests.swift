import Foundation
import Testing

@testable import tailscode_server

@Suite struct RenderWaitTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func onlyPlainNamesAndRealPortsAreAsked() throws {
        let ask = try #require(RenderWaitAsk(ids: "a-1,b_2", port: nil))
        #expect(ask.ids == ["a-1", "b_2"])
        #expect(ask.port == 8188)
        #expect(RenderWaitAsk(ids: "a", port: "9000")?.port == 9000)
        #expect(RenderWaitAsk(ids: nil, port: nil) == nil)
        #expect(RenderWaitAsk(ids: "", port: nil) == nil)
        #expect(RenderWaitAsk(ids: "../x", port: nil) == nil)
        #expect(RenderWaitAsk(ids: "a", port: "0") == nil)
        #expect(RenderWaitAsk(ids: "a", port: "80@elsewhere") == nil)
        #expect(RenderWaitAsk(ids: (0...32).map(String.init).joined(separator: ","), port: nil) == nil)
    }

    @Test func theLineIsReadFromBothHalves() {
        let line = #"{"queue_running":[[4,"a",{}]],"queue_pending":[[5,"b",{}],[6,"c",{}]]}"#
        #expect(RenderQueue.jobs(in: Data(line.utf8)) == ["a", "b", "c"])
        #expect(RenderQueue.jobs(in: Data(#"{"queue_running":[],"queue_pending":[]}"#.utf8)) == [])
        #expect(RenderQueue.jobs(in: Data("{}".utf8)) == nil)
        #expect(RenderQueue.jobs(in: Data("<html>".utf8)) == nil)
    }

    @Test func itEndsWithTheLastOfThem() {
        var watch = RenderWatch(ids: ["a", "b"], now: now)
        #expect(watch.saw(["a", "b", "z"], now: now) == nil)
        #expect(watch.saw(["b"], now: now) == nil)
        #expect(watch.saw(["z"], now: now) == .ended)
    }

    @Test func aSilentRendererIsUnknownOnlyOnceItHasLasted() {
        var watch = RenderWatch(ids: ["a"], now: now)
        #expect(watch.saw(nil, now: now.addingTimeInterval(59)) == nil)
        #expect(watch.saw(["a"], now: now.addingTimeInterval(59.5)) == nil)
        #expect(watch.saw(nil, now: now.addingTimeInterval(100)) == nil)
        #expect(watch.saw(nil, now: now.addingTimeInterval(120)) == .unknown)
    }
}
