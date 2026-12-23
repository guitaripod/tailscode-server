import Foundation
@_exported import TranscriptKit

/// What this server makes of a terminal chat. The transcripts themselves are read by
/// `TranscriptKit`, the reader an app on the same machine uses with no server at all; a chat found in
/// one is listed and opened here in the shape every client already knows a session by.
extension TranscriptIndex {
    init(
        root: URL, defaults: MachineDefaults,
        owners: @escaping @Sendable () -> Set<String>? = { nil }
    ) {
        self.init(root: root, defaultModel: { defaults.model() }, owners: owners)
    }

    func list(excluding claimed: Set<String>, hidden: Set<String>) -> [SessionSummary] {
        rows(excluding: claimed, hidden: hidden).map(SessionSummary.init)
    }

    func session(_ id: String) async -> Session? {
        await conversation(id).map(Session.init)
    }

    func recentSession(_ id: String) async -> Session? {
        await recentConversation(id).map(Session.init)
    }

    func subagents(for id: String) -> [SubagentSummary] {
        sidecarAgents(for: id).map(SubagentSummary.init)
    }
}

extension SessionSummary {
    init(_ row: TranscriptRow) {
        self.init(
            id: row.id, title: row.title, directory: row.directory, model: row.model ?? "",
            effort: row.effort ?? "", createdAt: row.createdAt, updatedAt: row.updatedAt,
            active: row.active, turnOpen: row.turnOpen, agents: row.agents, agentTask: row.agentTask,
            lastWords: row.lastWords, asks: row.asks.map { AskedQuestion(id: $0.id, text: $0.text) })
    }
}

extension Session {
    /// A terminal chat keeps the name it has there. The next look at whether its topic has moved waits
    /// for a few more messages, as it does after a title written here, and a name the person gave stays.
    init(_ chat: TranscriptConversation) {
        self.init(
            id: chat.id, title: chat.title, directory: chat.directory, claudeSessionID: chat.id,
            model: chat.model ?? "", effort: chat.effort ?? "", createdAt: chat.createdAt,
            updatedAt: chat.updatedAt, messages: chat.messages)
        switch chat.titledBy {
        case .person: customTitle = true
        case .claude: autoTitled = true
        case .firstPrompt: return
        }
        titledAtTurn = messages.count { $0.role == .user }
    }
}

extension SubagentSummary {
    init(_ agent: SidecarAgent) {
        self.init(
            id: agent.id, title: agent.title, agentType: agent.agentType, toolUseID: agent.toolUseID,
            updatedAt: agent.updatedAt, active: agent.active, completed: agent.completed,
            runID: agent.runID, startedAt: agent.startedAt, toolCount: agent.toolCount,
            currentTool: agent.currentTool, todosDone: agent.todosDone, todosTotal: agent.todosTotal,
            currentTodo: agent.currentTodo)
    }
}
