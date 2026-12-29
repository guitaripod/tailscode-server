#if canImport(ObjectiveC)
    import Foundation
    import Testing

    @testable import tailscode_server

    /// What an agent's process says is read by one thread for as long as the process lives. Each
    /// read has to be let go of before the next: on a Mac they used to pile up, 16 KB for every few
    /// words of an answer, until the process ended hours later.
    @Suite struct PooledTests {
        @Test func theLineReaderLetsGoOfEachReadBeforeTheNext() async {
            let shelf = ReadShelf(reads: 200)
            var lines = 0
            for await _ in ClaudeRunner.lineStream(reading: { shelf.next() }, closing: {}) { lines += 1 }
            #expect(lines == 200)
            #expect(shelf.mostHeld == 1)
        }
    }

    /// Hands out one line a read, leaves something behind for the autorelease pool each time the
    /// way Foundation does, and counts how much of that is still in memory.
    private final class ReadShelf: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        private var held = 0
        private var most = 0

        var mostHeld: Int { lock.withLock { most } }

        init(reads: Int) { left = reads }

        func next() -> Data {
            let more = lock.withLock {
                guard left > 0 else { return false }
                left -= 1
                held += 1
                most = max(most, held)
                return true
            }
            guard more else { return Data() }
            _ = Unmanaged.passRetained(Leftover { [self] in lock.withLock { held -= 1 } }).autorelease()
            return Data("line\n".utf8)
        }
    }

    private final class Leftover: NSObject {
        private let gone: () -> Void

        init(gone: @escaping () -> Void) { self.gone = gone }

        deinit { gone() }
    }
#endif
