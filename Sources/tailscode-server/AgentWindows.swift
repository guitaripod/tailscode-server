import Foundation

/// Where an agent says how many tokens each of its models holds. ACP has no word for it, so it is
/// asked of the agent's own program, in a short-lived process beside the proof. Named by the
/// agent's recipe.
enum AgentWindowSource: String, Sendable, Codable {
    /// `omp models --json`: every model with its `selector`, the id Oh My Pi offers it by over ACP.
    case ohMyPiModels
    /// `opencode api GET /api/model`: every model with its provider and its `limit`.
    case opencodeAPI

    var arguments: [String] {
        switch self {
        case .ohMyPiModels: return ["models", "--json"]
        case .opencodeAPI: return ["api", "--standalone", "GET", "/api/model"]
        }
    }

    /// The limit of each model that has one, by the id a session offers the model under. Nil when
    /// the program did not answer in words this bridge reads.
    func read(_ data: Data) -> [String: Int]? {
        let stated: [(id: String, window: Int?)]
        switch self {
        case .ohMyPiModels:
            guard let list = try? JSONDecoder().decode(OhMyPiModels.self, from: data) else { return nil }
            stated = list.models.map { ($0.selector, $0.contextWindow) }
        case .opencodeAPI:
            guard let list = try? JSONDecoder().decode(OpencodeModels.self, from: data) else { return nil }
            stated = list.data.map { ("\($0.providerID)/\($0.id)", $0.limit?.context) }
        }
        return stated.reduce(into: [:]) { windows, model in
            if let window = model.window, window > 0 { windows[model.id] = window }
        }
    }

    /// The selectors a program lists, without reading their limits: the set a proof is
    /// compared against so a model added since the proof makes it stale.
    func selectors(_ data: Data) -> Set<String>? {
        guard case .ohMyPiModels = self,
            let list = try? JSONDecoder().decode(OhMyPiModels.self, from: data)
        else { return nil }
        return Set(list.models.map(\.selector))
    }

    private struct OhMyPiModels: Decodable {
        struct Model: Decodable {
            var selector: String
            var contextWindow: Int?
        }

        var models: [Model]
    }

    private struct OpencodeModels: Decodable {
        struct Model: Decodable {
            struct Limit: Decodable {
                var context: Int?
            }

            var id: String
            var providerID: String
            var limit: Limit?
        }

        var data: [Model]
    }
}
