import Foundation
import Testing

@testable import tailscode_server

@Suite("A plan this machine has no sign-in for")
struct NoSignInTests {
    @Test("It is said under a code every client reads, in words for those that do not know it")
    func wire() throws {
        let data = try JSONCoding.encoder.encode(UsageSnapshot.noSignIn(provider: "Grok"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["errorCode"] as? String == "no_sign_in")
        #expect(json["error"] as? String == "No Grok limits to read")
        #expect(json["live"] as? Bool == false)
        #expect((json["gauges"] as? [Any])?.isEmpty == true)
    }

    @Test("Only a file that is not there is no sign-in: one that cannot be read is a failure in words")
    func aFileThatWillNotBeRead() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-sign-in-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(".credentials.json")

        #expect(throws: NoSignIn.self) { try SignInFile.read(file) }
        try Data().write(to: file)
        #expect(throws: NoSignIn.self) { try SignInFile.read(file) }
        try Data(#"{"claudeAiOauth": {"accessToken""#.utf8).write(to: file)
        #expect(throws: SignInFile.Unreadable.self) { try SignInFile.read(file) }
        do {
            _ = try SignInFile.read(file)
        } catch {
            #expect("\(error)" == ".credentials.json does not read as a sign-in")
        }
        try Data(#"{"claudeAiOauth": {"accessToken": "a"}}"#.utf8).write(to: file)
        #expect(try SignInFile.read(file)["claudeAiOauth"] != nil)
    }
}
