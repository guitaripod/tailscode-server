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

    #if canImport(Glibc)
        private typealias Trim = @convention(c) (Int) -> Int32

        /// glibc's `malloc_trim`, which its Swift module does not export.
        private static let trim: Trim? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: 0), "malloc_trim") else {
                return nil
            }
            return unsafeBitCast(symbol, to: Trim.self)
        }()
    #endif
}
