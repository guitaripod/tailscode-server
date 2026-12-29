import AsyncHTTPClient
import Foundation
import PairingKit

/// `tailscode-server link`: names another of the person's servers for this one to read files from,
/// for two that do not find each other by a Tailscale account they share.
enum LinkCommand {
    static let word = "link"
    static let usage = """
        usage: link '<pairing link>'     read files from that server too (- reads the link from standard input)
               link                     list the servers linked this way
               link --remove <name>     forget one

        """

    enum Ask: Equatable {
        case list
        case add(FusedServer)
        case addFromInput
        case remove(String)
    }

    static func isRequest(_ arguments: [String]) -> Bool { arguments.dropFirst().first == word }

    /// What the words after `link` ask for, or nil when they are not a use of it.
    static func parse(_ arguments: [String]) -> Ask? {
        switch arguments.count {
        case 0: return .list
        case 1 where arguments[0] == "-": return .addFromInput
        case 1: return server(in: arguments[0]).map(Ask.add)
        case 2 where arguments[0] == "--remove": return .remove(arguments[1])
        default: return nil
        }
    }

    static func server(in text: String) -> FusedServer? {
        guard let link = PairingLink(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            link.agent == .claude
        else { return nil }
        return FusedServer(name: link.name ?? link.host, host: link.host, port: link.port, key: link.key)
    }

    /// Where the running server keeps its state, read the way the service reads it.
    static func stateDirectory(_ context: PairingContext) -> URL {
        let home = ServerIdentity.homeFolder(home: context.home)
        let file = PairingConfigFile.values(at: "\(home)/config.env")
        guard let store = context.value("BRIDGE_STORE", file: file) else { return URL(fileURLWithPath: home) }
        return URL(fileURLWithPath: store).deletingLastPathComponent()
    }

    static func run(arguments: [String], context: PairingContext) async -> Int32 {
        let linked = LinkedServers(stateDirectory: stateDirectory(context))
        guard var ask = parse(arguments) else { return complain(usage, 2) }
        if ask == .addFromInput {
            guard let server = readLine().flatMap(server(in:)) else { return complain(usage, 2) }
            ask = .add(server)
        }
        do {
            switch ask {
            case .list, .addFromInput:
                let servers = linked.all()
                print(servers.isEmpty ? "No server is linked by hand." : servers.map(\.description).joined(separator: "\n"))
                return 0
            case .remove(let name):
                let gone = try linked.remove(name)
                guard !gone.isEmpty else { return complain("No linked server is called \(name).\n", 1) }
                print("Forgot \(gone.map(\.description).joined(separator: ", ")).")
                return 0
            case .add(let server):
                return try await add(server, to: linked)
            }
        } catch {
            return complain("\(linked.file.path) could not be written.\n", 1)
        }
    }

    /// Asks the server before it is written down, so a link that will never work is refused here
    /// and not found out later. One that is only asleep is kept.
    private static func add(_ server: FusedServer, to linked: LinkedServers) async throws -> Int32 {
        let client = Fusion.makeClient()
        let greeting = await Fusion.greet(server, client: client, within: .seconds(5))
        try? await client.shutdown()
        switch greeting {
        case .refused:
            return complain(refusal(server), 1)
        case .stranger:
            return complain("What answers at \(server.address) is not \(ServerIdentity.program).\n", 1)
        case .welcome:
            try linked.add(server)
            print("Linked \(server). Files that are not on this computer are read from it within a minute; nothing has to be restarted.")
        case .silent:
            try linked.add(server)
            print("Linked \(server), which does not answer now. Its files are read once it does.")
        }
        return 0
    }

    static func refusal(_ server: FusedServer) -> String {
        guard server.key == nil else { return "\(server) does not take the password in this link.\n" }
        return "\(server) does not let this computer in and the link carries no password. "
            + "On \(server.name), add the account this computer is signed in to Tailscale with to "
            + "BRIDGE_TAILNET_AUTH in config.env and restart its server; no link is needed then.\n"
    }

    private static func complain(_ words: String, _ status: Int32) -> Int32 {
        FileHandle.standardError.write(Data(words.utf8))
        return status
    }
}
