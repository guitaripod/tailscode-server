import AgentCore
import Foundation

/// Every conversation this machine holds, wherever it was found: in the store, in a transcript the
/// CLI wrote at a terminal, or in an agent's own list. What a route or another chat reads or sends
/// into goes through here, so a conversation nobody opened yet is as reachable as one on screen.
struct ConversationDoor: Sendable {
    let store: SessionStore
    let index: TranscriptIndex
    var conversations: AgentConversations?

    /// Takes a conversation found on disk or with its agent into the store, where a message can
    /// reach it. False when no such conversation is on this machine.
    @discardableResult
    func adopt(_ id: String) async -> Bool {
        if await store.record(id) != nil { return true }
        if let discovered = await index.session(id) {
            _ = await store.adopt(discovered)
            return true
        }
        if let found = await conversations?.conversation(id) {
            _ = await store.adopt(found)
            return true
        }
        return false
    }

    /// A stored conversation with an agent, brought up to the agent's own copy when somebody
    /// continued it elsewhere since this bridge last read it.
    func caughtUp(_ session: Session) async -> Session {
        guard let conversations, let agentID = session.agentSessionID,
            let row = await conversations.currentRow(agentID),
            await store.agentCopyMoved(session.id, to: row.updatedAt)
        else { return session }
        await store.followAgentRevert(session.id)
        if let history = await conversations.history(of: agentID) {
            await store.mergeAgentHistory(session.id, history)
        }
        return await store.get(session.id) ?? session
    }

    /// What the CLI's own file holds of a conversation past what the store does, for words nobody sent
    /// through this bridge. Nil while this bridge runs a turn in it, which writes the same file.
    func fileSaysMore(than session: Session, whole: Bool) async -> (messages: [Message], said: Date)? {
        guard let claudeID = session.claudeSessionID,
            await !store.hasRunnerTurnInFlight(claudeSessionID: claudeID),
            let said = await index.lastSaid(
                claudeID, after: session.updatedAt.addingTimeInterval(SessionStore.fileSlack)),
            let messages = whole ? await index.session(claudeID)?.messages : await index.end(of: claudeID),
            !messages.isEmpty
        else { return nil }
        return (messages, said)
    }

    /// The whole conversation as it stands this moment, the turn being written included, without
    /// taking one that was only found into the store.
    func read(_ id: String) async -> Session? {
        if let stored = await store.open(id) {
            let session = await caughtUp(stored)
            let file = await fileSaysMore(than: session, whole: true)
            guard let now = await store.moment(of: id) else { return session }
            return now.reading(of: session, file: file, whole: true)
        }
        if let discovered = await index.session(id) { return discovered }
        return await conversations?.conversation(id)
    }

    /// Whether somebody is at work in the conversation outside this bridge, at a terminal, so that a
    /// message now would run a second process beside theirs.
    func isAtWorkElsewhere(_ id: String) async -> Bool {
        let claudeID = (await store.record(id))?.claudeSessionID ?? id
        guard await !store.recentRunnerActivity(claudeSessionID: claudeID, within: 45) else { return false }
        return await index.isAtWorkElsewhere(
            claudeID, countingAgents: !(await store.carriesWork(claudeSessionID: claudeID, within: 45)))
    }
}
