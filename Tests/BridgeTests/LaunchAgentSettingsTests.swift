import Foundation
import Testing

@testable import tailscode_server

/// A launchd that holds one service and one job, remembers which plist each was loaded from, and
/// refuses to load what it is told to refuse.
private final class ScriptedLaunchd: @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [String: String] = [:]
    private var asked: [String] = []
    private var refusal: (@Sendable (String) -> Bool)?
    private let pid: Int32

    init(pid: Int32) { self.pid = pid }

    var commands: [String] { lock.withLock { asked } }

    /// What the plist said when launchd loaded the label from it.
    func text(of label: String) -> String? { lock.withLock { loaded[label] } }

    func refuse(_ text: @escaping @Sendable (String) -> Bool) { lock.withLock { refusal = text } }

    func answer(_ executable: String, _ arguments: [String]) -> ServiceAnswer {
        lock.withLock {
            asked.append(([executable] + arguments).joined(separator: " "))
            let last = arguments.last ?? ""
            let label = last.split(separator: "/").last.map(String.init) ?? ""
            switch arguments.first {
            case "bootout":
                loaded[label] = nil
            case "bootstrap":
                guard let text = try? String(contentsOfFile: last, encoding: .utf8), refusal?(text) != true,
                    let plist = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil)
                        as? [String: Any], let named = plist["Label"] as? String, loaded[named] == nil
                else { return ServiceAnswer(status: 5, output: "Bootstrap failed: 5: Input/output error") }
                loaded[named] = text
            case "print":
                return loaded[label] == nil
                    ? ServiceAnswer(status: 113, output: "Could not find service")
                    : ServiceAnswer(status: 0, output: "\(label) = {\n\tstate = running\n\tpid = \(pid)\n}\n")
            default: break
            }
            return ServiceAnswer(status: 0, output: "")
        }
    }
}

@Suite("The launch agent brought up to date")
struct LaunchAgentSettingsTests {
    private static let label = "com.guitaripod.tailscode-server"
    private static let written = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>com.guitaripod.tailscode-server</string>
          <key>ProgramArguments</key><array><string>/Users/me/.tailscode-server/run.sh</string></array>
          <key>EnvironmentVariables</key>
          <dict><key>MY_OWN</key><string>kept &amp; escaped</string></dict>
          <key>KeepAlive</key><true/>
        </dict>
        </plist>

        """

    /// A home holding the plist, a launchd that runs the service from it as this process, and the
    /// settings that speak to both.
    private struct Machine {
        let home: URL
        let launchd = ScriptedLaunchd(pid: getpid())
        var settings: LaunchAgentSettings

        init(_ text: String = LaunchAgentSettingsTests.written) throws {
            home = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
                .appendingPathComponent("launch-agent-\(UUID().uuidString)", isDirectory: true)
            let agents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            let state = home.appendingPathComponent(".tailscode-server", isDirectory: true)
            for folder in [agents, state] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let launchd = launchd
            settings = LaunchAgentSettings(
                home: home.path, stateDirectory: state.path, user: "501", label: LaunchAgentSettingsTests.label,
                run: { launchd.answer($0, $1) }, pause: 0)
            try text.write(toFile: settings.plist, atomically: true, encoding: .utf8)
            _ = launchd.answer("launchctl", ["bootstrap", "gui/501", settings.plist])
        }

        var plist: String? { try? String(contentsOfFile: settings.plist, encoding: .utf8) }
        var mode: NSNumber? {
            (try? FileManager.default.attributesOfItem(atPath: settings.plist))?[.posixPermissions] as? NSNumber
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @Test("the key is added at the end of the plist and every other line stays as it was")
    func completes() throws {
        let after = try #require(LaunchAgentSettings.completed(Self.written))
        #expect(
            after
                == Self.written.replacingOccurrences(
                    of: "<true/>\n</dict>",
                    with: "<true/>\n  <key>ProcessType</key><string>Interactive</string>\n</dict>"))
        #expect(LaunchAgentSettings.completed(after) == nil)
    }

    @Test(
        "a plist that names a ProcessType of its own, and one that is no plist, are left alone",
        arguments: [
            written.replacingOccurrences(
                of: "<key>KeepAlive</key>", with: "<key>ProcessType</key><string>Background</string><key>KeepAlive</key>"),
            "ExecStart=/home/me/run.sh", "", "<plist version=\"1.0\"><dict><key>Label</key>",
            written + "<!-- </dict> -->",
        ])
    func leavesAlone(_ text: String) throws {
        #expect(LaunchAgentSettings.completed(text) == nil)
        let machine = try Machine(text)
        defer { machine.remove() }
        #expect(!machine.settings.isOwed())
    }

    @Test("a start asks for one job, and the job loads the service again under the completed plist")
    func settles() throws {
        let machine = try Machine()
        defer { machine.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: machine.settings.plist)
        #expect(machine.settings.isOwed())
        #expect(machine.settings.isService())
        #expect(machine.settings.start(executable: "/opt/tailscode-server"))
        #expect(machine.plist == Self.written)
        let job = try #require(machine.launchd.text(of: machine.settings.jobLabel))
        let said = try PropertyListSerialization.propertyList(from: Data(job.utf8), format: nil) as? [String: Any]
        #expect(said?["ProgramArguments"] as? [String] == ["/opt/tailscode-server", "settle-service", Self.label, machine.home.path])

        #expect(machine.settings.isUnderWay)
        #expect(machine.settings.settle() == .settled)
        #expect(machine.launchd.commands.suffix(3).map { $0.split(separator: " ")[1] } == ["bootout", "print", "bootstrap"])
        #expect(machine.plist == LaunchAgentSettings.completed(Self.written))
        #expect(machine.launchd.text(of: Self.label) == machine.plist)
        #expect(machine.mode == 0o600)
        machine.settings.leave()
        #expect(!machine.settings.isUnderWay)
        #expect(machine.launchd.text(of: machine.settings.jobLabel) == nil)
        #expect(!machine.settings.isOwed())
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: (machine.settings.plist as NSString).deletingLastPathComponent) == ["\(Self.label).plist"])
    }

    @Test("a plist launchd will not take is put back, loaded, and not tried again at the next start")
    func putsBack() throws {
        let machine = try Machine()
        defer { machine.remove() }
        machine.launchd.refuse { $0.contains("ProcessType") }
        #expect(machine.settings.start(executable: "/opt/tailscode-server"))
        guard case .kept = machine.settings.settle() else {
            Issue.record("a refused plist was called settled")
            return
        }
        #expect(machine.plist == Self.written)
        #expect(machine.launchd.text(of: Self.label) == Self.written)
        #expect(!machine.settings.isOwed())
        #expect(machine.settings.isOwed(now: Date().addingTimeInterval(601)))
    }

    @Test("the service is never stopped for a server that is not the one that asked, or that asked a minute ago")
    func neverStopsAServingServer() throws {
        let machine = try Machine()
        defer { machine.remove() }
        guard case .kept = machine.settings.settle() else {
            Issue.record("settled with nothing asking for it")
            return
        }
        #expect(machine.settings.start(executable: "/opt/tailscode-server", process: getpid() + 1))
        guard case .kept = machine.settings.settle() else {
            Issue.record("settled for a server that has ended")
            return
        }
        #expect(machine.settings.start(executable: "/opt/tailscode-server"))
        guard case .kept = machine.settings.settle(now: { Date().addingTimeInterval(61) }) else {
            Issue.record("settled under a server that serves by now")
            return
        }
        #expect(machine.plist == Self.written)
        #expect(!machine.launchd.commands.contains("launchctl bootout gui/501/\(Self.label)"))
        #expect(LaunchAgentSettings.wait > .seconds(LaunchAgentSettings.patience))
    }

    @Test("a server started from an agent's shell, which inherits the service's label, is not the service")
    func inheritedLabel() throws {
        let machine = try Machine()
        defer { machine.remove() }
        #expect(!machine.settings.isService(process: getpid() + 1))
    }

    @Test("the change is made only by the job the server asked for")
    func onlyTheJob() {
        for name in [nil, Self.label, "0"] {
            #expect(
                LaunchAgentSettingsCommand.run(
                    arguments: ["tailscode-server", "settle-service", Self.label, "/nowhere"],
                    environment: name.map { ["XPC_SERVICE_NAME": $0] } ?? [:]) == 2)
        }
        #expect(LaunchAgentSettingsCommand.run(arguments: ["tailscode-server", "settle-service"]) == 2)
    }

    @Test("an installer that writes a launch agent writes the key into it")
    func installer() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("install.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        #expect(text.contains("  <key>ProcessType</key><string>Interactive</string>\n"))
    }
}
