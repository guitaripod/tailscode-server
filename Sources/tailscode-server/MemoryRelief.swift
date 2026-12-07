import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// Hands memory the server has freed back to the system.
///
/// The allocator keeps freed pages for the next allocation, so a server that has just let go of a
/// few hundred megabytes of conversations still counts them as its own until something asks.
/// glibc spreads them over one arena per thread that ever allocated and returns little of them
/// by itself; Darwin's zones give them up under memory pressure, which a machine with room never
/// reaches.
enum MemoryRelief {
    static func returnFreedPages() {
        #if canImport(Glibc)
            _ = trim?(0)
        #elseif canImport(Darwin)
            _ = malloc_zone_pressure_relief(nil, 0)
        #endif
    }

    /// Sets glibc's allocator up for a long-lived server, before any thread has allocated.
    ///
    /// By default glibc gives every thread that allocates an arena of its own, up to eight per
    /// core, and raises its threshold for handing a large block straight to the kernel each time
    /// such a block is freed, up to 32 MB. A server that parses transcripts on a pool of threads
    /// then keeps every large buffer it ever freed spread over dozens of arenas: on a copy of a
    /// machine's state the same searches and opened conversations left 413 MB in use with the
    /// defaults and 147 MB with four arenas and a fixed 1 MB threshold, at the same speed. A value
    /// set in the environment (`MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`) is left to win.
    static func tuneAllocator() {
        #if canImport(Glibc)
            guard let mallopt else { return }
            let environment = ProcessInfo.processInfo.environment
            if environment["MALLOC_ARENA_MAX"] == nil { _ = mallopt(arenaMax, 4) }
            if environment["MALLOC_MMAP_THRESHOLD_"] == nil { _ = mallopt(mmapThreshold, 1 << 20) }
        #endif
    }

    #if canImport(Glibc)
        private typealias Trim = @convention(c) (Int) -> Int32
        private typealias Option = @convention(c) (Int32, Int32) -> Int32

        /// `M_ARENA_MAX` and `M_MMAP_THRESHOLD` from glibc's malloc.h.
        private static let arenaMax: Int32 = -8
        private static let mmapThreshold: Int32 = -3

        /// glibc's `mallopt`, which its Swift module does not export either.
        private static let mallopt: Option? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: 0), "mallopt") else {
                return nil
            }
            return unsafeBitCast(symbol, to: Option.self)
        }()

        /// glibc's `malloc_trim`, which its Swift module does not export.
        private static let trim: Trim? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: 0), "malloc_trim") else {
                return nil
            }
            return unsafeBitCast(symbol, to: Trim.self)
        }()
    #endif
}
