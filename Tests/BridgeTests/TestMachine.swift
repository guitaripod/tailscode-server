import Foundation
import Testing

/// What the machine a test runs on is and does, for a test of something only some of them have.
enum TestMachine {
    static var isLinux: Bool {
        #if os(Linux)
            true
        #else
            false
        #endif
    }

    /// Whether `pgrep -f` run by a shell finds that shell by its own command line. On Linux it does,
    /// which is the trap ``SelfChase`` is about. A Mac's leaves out every process it was started
    /// from, so there a wait on it ends by itself.
    static var pgrepFindsItsOwnShell: Bool { isLinux }

    /// A path as the kernel and git spell it. Foundation takes `/private` off a Mac's temporary
    /// folder again when it resolves links, and git leaves it on.
    static func realPath(_ path: String) throws -> String {
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
