import Foundation
import Testing

@testable import tailscode_server

/// The note that tells Claude its replies are read in Tailscode rides on every conversation's
/// command line as an append, never as a replacement of Claude Code's own prompt.
@Suite("Client note")
struct ClientNoteTests {
    private static let fresh = ClaudeLaunch(
        resume: nil, fork: false, directory: "/tmp/work", ultracode: false)

    private static func arguments(_ launch: ClaudeLaunch = fresh, note: Bool) -> [String] {
        ClaudeProcess.arguments(
            launch: launch, model: "sonnet", effort: "medium",
            permissionMode: "bypassPermissions", clientNote: note)
    }

    @Test func appendsTheNoteAndNeverReplacesThePrompt() throws {
        let arguments = Self.arguments(note: true)
        let flag = try #require(arguments.firstIndex(of: "--append-system-prompt"))
        #expect(arguments[flag + 1] == ClientNote.text)
        #expect(!arguments.contains("--system-prompt"))
        #expect(!arguments.contains("--system-prompt-file"))
    }

    @Test func leavesTheNoteOffWhenTurnedOff() {
        #expect(!Self.arguments(note: false).contains("--append-system-prompt"))
    }

    @Test func ridesAlongsideResumeForkAndUltracode() {
        let launch = ClaudeLaunch(
            resume: "abc", fork: true, directory: "/tmp/work", ultracode: true)
        let arguments = Self.arguments(launch, note: true)
        #expect(arguments.contains("--append-system-prompt"))
        #expect(arguments.suffix(3) == ["--resume", "abc", "--fork-session"])
        #expect(arguments.contains("--settings"))
    }

    /// Every person pays for the note on every request, so it has a ceiling a new sentence hits.
    @Test func everyVariantIsOneShortFixedLine() {
        for note in [ClientNote.text, ClientNote.mediaText, ClientNote.agentText] {
            #expect(!note.contains("\n"))
            #expect(note.count < 400)
        }
        #expect(ClientNote.mediaText.count < 300)
    }

    @Test func everyVariantSaysWhereItIsReadAndAsksForADraftItCanCopy() {
        for note in [ClientNote.text, ClientNote.mediaText, ClientNote.agentText] {
            #expect(note.hasPrefix("The user reads this in Tailscode, an app on a device that may not be this machine."))
            #expect(note.contains("not Mermaid, LaTeX or HTML."))
            #expect(note.hasSuffix("anything they will send elsewhere, like an email, as one fenced block of plain text."))
        }
    }

    @Test func saysHowToShowAFileOnlyWhereTheAppCan() {
        #expect(ClientNote.mediaText.contains("Write a picture, video or audio file's bare absolute path to show it"))
        #expect(ClientNote.text.contains("open it with your Read tool"))
        #expect(!ClientNote.agentText.contains("path"))
    }
}
