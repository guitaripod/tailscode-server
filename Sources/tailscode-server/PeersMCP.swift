import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// `tailscode-server peers-mcp`: the tool server a lead's agent starts beside itself. It speaks
/// MCP over stdin and stdout and hands every tool call to its own bridge, which does the work; it
/// holds no state of its own. The tool names are read by every agent that learned them, added to
/// and never renamed.
enum PeersMCP {
    static let word = "peers-mcp"

    static func isRequest(_ arguments: [String]) -> Bool { arguments.dropFirst().first == word }

    struct Launch: Sendable, Equatable {
        var executable: String
        var bridge: String
        var session: String
        var token: String

        var arguments: [String] { [word, "--bridge", bridge, "--session", session, "--token", token] }

        /// Claude Code's `--mcp-config`.
        var claudeConfig: String {
            let object: [String: Any] = [
                "mcpServers": ["tailscode": ["type": "stdio", "command": executable, "args": arguments]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }

        /// An ACP `mcpServers` entry.
        var acpServer: [String: Any] {
            ["name": "tailscode", "command": executable, "args": arguments, "env": [Any]()]
        }
    }

    static var tools: [[String: Any]] { [
        [
            "name": "peer_start",
            "description": "Start runs on the peers the person named with @ in this conversation. Each run is a self-contained task for one peer, which works in its own conversation on its own machine and does not see this one unless carry is true. Several runs start together. A work peer changes files in its own copy of the project and hands the change back as a patch; an ask peer only answers; a check peer reviews every change before it can be applied. Results come back to you as a notice when each run settles, so you may end your turn.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "runs": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "peer": ["type": "string", "description": "The peer's handle, such as astra or qwen-2."],
                                "task": ["type": "string", "description": "Everything the peer needs to do the work, self-contained."],
                                "title": ["type": "string", "description": "A few words for the run's card."],
                                "files": ["type": "array", "items": ["type": "string"], "description": "Paths to look at first."],
                                "carry": ["type": "boolean", "description": "Hand the peer this conversation's prose too."],
                            ],
                            "required": ["peer", "task"],
                        ],
                    ]
                ],
                "required": ["runs"],
            ],
        ],
        [
            "name": "peer_wait",
            "description": "Wait up to 50 seconds for runs to settle and get their results. Without runs, waits on every run of this conversation. Returns at once with what is ready, what is still going, and what waits for the person.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "runs": ["type": "array", "items": ["type": "string"], "description": "Run ids such as astra#1."],
                    "seconds": ["type": "number", "maximum": 50],
                ],
            ],
        ],
        [
            "name": "peer_read",
            "description": "Read a run's state and its conversation, thirty messages a page.",
            "inputSchema": [
                "type": "object",
                "properties": ["run": ["type": "string"], "from": ["type": "integer"]],
                "required": ["run"],
            ],
        ],
        [
            "name": "peer_send",
            "description": "Say something more to a run in its own conversation, which keeps everything it knew, such as what a checker found. A settled run starts again where it left off.",
            "inputSchema": [
                "type": "object",
                "properties": ["run": ["type": "string"], "message": ["type": "string"]],
                "required": ["run", "message"],
            ],
        ],
        [
            "name": "peer_stop",
            "description": "Stop a run. What it had done comes back as its result.",
            "inputSchema": ["type": "object", "properties": ["run": ["type": "string"]], "required": ["run"]],
        ],
        [
            "name": "peer_apply",
            "description": "Apply a done work run's change to this conversation's project, unstaged and never committed. Refused while its checkers are still reading it. Conflicts are left as markers in the files named.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "run": ["type": "string"],
                    "paths": ["type": "array", "items": ["type": "string"], "description": "Only these files."],
                ],
                "required": ["run"],
            ],
        ],
    ] }

    /// Serves until stdin closes.
    static func run(arguments: [String]) -> Never {
        var bridge = "http://127.0.0.1:4098"
        var session = ""
        var token = ""
        var index = 2
        while index < arguments.count {
            let value = index + 1 < arguments.count ? arguments[index + 1] : ""
            switch arguments[index] {
            case "--bridge": bridge = value
            case "--session": session = value
            case "--token": token = value
            default: break
            }
            index += 2
        }
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let data = line.data(using: .utf8),
                let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            guard let id = message["id"] else { continue }
            let method = message["method"] as? String ?? ""
            let params = message["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? "2025-06-18"
                reply(id, result: [
                    "protocolVersion": version,
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "tailscode", "version": BridgeVersion.running?.version ?? BridgeVersion.fallback],
                ])
            case "ping":
                reply(id, result: [String: Any]())
            case "tools/list":
                reply(id, result: ["tools": tools])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let answer = call(bridge: bridge, session: session, token: token, tool: name, arguments: arguments)
                reply(id, result: ["content": [["type": "text", "text": answer.text]], "isError": answer.isError])
            default:
                reply(id, error: ["code": -32601, "message": "Unknown method \(method)"])
            }
        }
        exit(0)
    }

    private static func reply(_ id: Any, result: Any? = nil, error: [String: Any]? = nil) {
        var object: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let error { object["error"] = error } else { object["result"] = result ?? [String: Any]() }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    private final class Box: @unchecked Sendable {
        var answer = PeerDesk.ToolAnswer(text: "The bridge did not answer.", isError: true)
    }

    private static func call(bridge: String, session: String, token: String, tool: String, arguments: [String: Any])
        -> PeerDesk.ToolAnswer
    {
        guard let url = URL(string: bridge + "/peers/tool"),
            let body = try? JSONSerialization.data(withJSONObject: ["tool": tool, "arguments": arguments])
        else { return PeerDesk.ToolAnswer(text: "The tool call could not be written.", isError: true) }
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(session, forHTTPHeaderField: "X-Peer-Session")
        request.setValue(token, forHTTPHeaderField: "X-Peer-Lead")
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if let data, let answer = try? JSONDecoder().decode(PeerDesk.ToolAnswer.self, from: data) {
                box.answer = answer
            } else if let status = (response as? HTTPURLResponse)?.statusCode {
                box.answer = PeerDesk.ToolAnswer(text: "The bridge answered \(status).", isError: true)
            }
            done.signal()
        }.resume()
        done.wait()
        return box.answer
    }
}
