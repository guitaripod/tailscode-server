import Foundation

/// Runs one step of a loop and lets go of what Foundation handed out during it. On a Mac that
/// waits for an autorelease pool to end, and neither a thread that reads for as long as an agent
/// lives nor a scan of a long file reaches the end of one by itself: every piece read stayed in
/// memory until the whole loop was over. Elsewhere nothing waits, and this only runs the step.
func pooled<Result>(_ step: () throws -> Result) rethrows -> Result {
    #if canImport(ObjectiveC)
        try autoreleasepool(invoking: step)
    #else
        try step()
    #endif
}
