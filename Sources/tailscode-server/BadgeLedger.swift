import Foundation

/// What each device's app icon counts, as the device last said and as this server has kept it up
/// since, so a push can carry the icon's number itself.
///
/// iOS applies a push's `badge` with no app to wake, while the app's own wake for a background push
/// is rationed and often never comes: a chat read at a desk used to leave its number on the phone's
/// icon until the app was next opened. The device tells each server it pushes through which chats
/// it counts and when each one's newest news came (`POST /push/device/badge`); the server adds the
/// chats it alerts about and takes away the ones it learns were read, and every alert and every
/// withdrawal it sends wears the number that leaves.
///
/// A device counts chats from every server it holds, and a server hears only of its own alerts in
/// between the device's reports, so a number set here can be short by a chat another server raised
/// since. The device's next report, at its next wake, puts that right.
struct BadgeLedger: Codable, Sendable, Equatable {
    struct Device: Codable, Sendable, Equatable {
        /// The chats the icon counts, each with when its newest news came.
        var chats: [String: Date] = [:]
        /// The chats this server knows were read after their news, with when, kept until the
        /// device reports without them: carried in every push to it so whichever wakes first, the
        /// app or its notification service, takes them off the count and out of Notification
        /// Center.
        var cleared: [String: Date] = [:]
    }

    private(set) var devices: [String: Device] = [:]

    static let clearedKept = 32
    static let clearedMaxAge: TimeInterval = 7 * 86400
    static let chatsKept = 500

    func knows(_ token: String) -> Bool { devices[token] != nil }

    /// The number the icon should wear, with `sessionID` counted when given; nil for a device that
    /// has never said what it counts, whose icon is better left alone than set from nothing.
    func count(_ token: String, adding sessionID: String? = nil) -> Int? {
        guard let device = devices[token] else { return nil }
        guard let sessionID, device.chats[sessionID] == nil else { return device.chats.count }
        return device.chats.count + 1
    }

    /// The chats known read that the device may still show, newest first.
    func cleared(_ token: String) -> [String] {
        (devices[token]?.cleared ?? [:]).sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map(\.key)
    }

    /// Takes what the device counts now. A chat it counts whose news came before this server
    /// learned it was read is answered back for the device to take down, and is not counted; one
    /// whose news came after is news again.
    mutating func report(token: String, chats: [(id: String, since: Date)], now: Date) -> [String] {
        var cleared = (devices[token]?.cleared ?? [:]).filter {
            now.timeIntervalSince($0.value) < Self.clearedMaxAge
        }
        var counted: [String: Date] = [:]
        var withdraw: [String] = []
        for chat in chats.prefix(Self.chatsKept) {
            if let readAt = cleared[chat.id], readAt > chat.since {
                withdraw.append(chat.id)
                continue
            }
            cleared[chat.id] = nil
            counted[chat.id] = max(counted[chat.id] ?? .distantPast, chat.since)
        }
        let answered = Set(withdraw)
        devices[token] = Device(chats: counted, cleared: cleared.filter { answered.contains($0.key) })
        return withdraw.sorted()
    }

    /// An alert about `sessionID` reached the device: one more chat counted, and no longer read.
    mutating func alerted(_ token: String, _ sessionID: String, now: Date) {
        guard var device = devices[token] else { return }
        device.chats[sessionID] = now
        device.cleared[sessionID] = nil
        devices[token] = device
    }

    /// These chats were read at `now`: each one the device counts for news that came no later
    /// stops counting, and so does each one in `alerted`, which this server sent the device an
    /// alert about before the read. True when the device's count or what it should take down
    /// changed.
    mutating func read(
        _ token: String, _ sessionIDs: Set<String>, alerted: [String] = [], now: Date
    ) -> Bool {
        guard var device = devices[token] else { return false }
        let gone = Set(
            device.chats.filter { sessionIDs.contains($0.key) && $0.value <= now }.map(\.key)
        ).union(alerted)
        guard !gone.isEmpty else { return false }
        for id in gone {
            device.chats[id] = nil
            device.cleared[id] = now
        }
        while device.cleared.count > Self.clearedKept,
            let oldest = device.cleared.min(by: { ($0.value, $0.key) < ($1.value, $1.key) })
        {
            device.cleared[oldest.key] = nil
        }
        devices[token] = device
        return true
    }

    mutating func forget(_ token: String) {
        devices[token] = nil
    }

    /// Drops every device but these, the ones still registered.
    mutating func keep(only tokens: Set<String>) {
        devices = devices.filter { tokens.contains($0.key) }
    }
}
