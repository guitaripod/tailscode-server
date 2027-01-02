import struct AgentCore.FinishedWork
import Foundation
import TranscriptKit

/// Thread-safe fan-out of ``BridgeEvent``s to any number of subscribed SSE clients for one session.
final class Broadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<BridgeEvent>.Continuation] = [:]
    /// Every event published to this session also flows into the bridge-wide hub, where it gets
    /// a sequence number. Installed at creation; the per-session stream is unchanged.
    var tap: (@Sendable (BridgeEvent) -> Void)?

    var hasSubscribers: Bool {
        lock.withLock { !continuations.isEmpty }
    }

    /// A subscriber that stops reading — a phone that slept, a tunnel that hung — used to hold
    /// every frame of the turn it is missing, unbounded, for as long as the connection stayed
    /// nominally open: one wedged client could pin the whole of a long turn's deltas in memory.
    /// The buffer is bounded to the newest `backlog` frames instead. A client far enough behind
    /// to lose frames has already lost the thread and refetches the turn whole, which every
    /// client does anyway when a stream goes stale.
    static let backlog = 2_048

    func subscribe() -> (id: UUID, stream: AsyncStream<BridgeEvent>) {
        let id = UUID()
        let stream = AsyncStream<BridgeEvent>(bufferingPolicy: .bufferingNewest(Self.backlog)) {
            continuation in
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
            }
        }
        return (id, stream)
    }

    func send(_ event: BridgeEvent) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets { continuation.yield(event) }
        tap?(event)
    }

    /// Ends one subscriber's stream. An SSE response otherwise never completes,
    /// so a graceful shutdown waits on it forever: the process ignores SIGTERM,
    /// survives its own restart, and a second bridge ends up sharing the store.
    func close(_ id: UUID) {
        let continuation = lock.withLock { continuations.removeValue(forKey: id) }
        continuation?.finish()
    }
}

actor SessionStore {
    private let sessions: SessionShelf
    private var order: [String] = []
    private var broadcasters: [String: Broadcaster] = [:]
    private var hubTap: (@Sendable (String, BridgeEvent) -> Void)?
    private let runner: ClaudeRunner
    private let defaults: MachineDefaults
    private let storeURL: URL
    /// The files sent ahead of the messages that name them.
    private let uploads: UploadShelf?
    private let writer: StoreWriter
    private let projectsDir: String
    let pusher: LiveActivityPusher
    let cardFeed = CardFeed()
    let devicePusher: DevicePusher
    private var hiddenTranscripts: Set<String>
    private var standInModel: String?
    private var marks: MarksLedger
    private var marksDirty = false
    private var pullRequests: [String: [PullRequestSummary]] = [:]
    /// Counted, not a set: a `--fork-session` turn resumes its parent's Claude id, so parent and
    /// fork can legitimately hold the same key at once and whichever finishes first must not
    /// declare the other's turn over.
    private var runnerTurnClaudeIDs: [String: Int] = [:]
    /// Sessions with a turn this bridge is running, and the prompts waiting behind them. Two
    /// clients on one session are the normal case, so a second prompt queues rather than starting
    /// a second `claude -p --resume` against the same transcript in the same working directory.
    private var inFlight: Set<String> = []
    /// Conversations with a title call out, so a second turn ending meanwhile does not send
    /// another look at the same messages.
    private var titlingInFlight: Set<String> = []
    private var ownTitleSeen: [String: Int] = [:]
    /// Conversations whose history this process has already tried to split into chapters, so a
    /// failed split is not asked again every time the chat is read.
    private var backfillTried: Set<String> = []
    private var pendingPrompts: [String: [QueuedPrompt]] = [:]
    /// The messages people queued behind a running turn, per session, in arrival order. Held here
    /// rather than on each device so every client of the conversation sees and can change the
    /// same queue; the journal keeps it across a restart.
    private var sharedQueues: [String: [HeldQueueItem]] = [:]
    /// Sessions whose queue is not draining: a Stop ended the running turn, or a restart brought
    /// the queue back and nobody has said to carry on. Cleared by a new message, an enqueue or a
    /// resume.
    private var pausedQueues: Set<String> = []
    /// The newest ids of queue items that left the queue for a turn, so a retried enqueue does not
    /// run twice and a cancel can tell "already started" from "already gone".
    private var startedQueueIDs: [String: [String]] = [:]
    /// Sessions whose queue came back from the journal at boot, announced once the hub is wired.
    private var restoredQueueIDs: [String] = []
    /// How many turns in a row this bridge has started on its own to finish background work the
    /// previous turn left running. Reset by any prompt a person sends, so the cap only ever counts
    /// unattended continuations.
    private var autoContinues: [String: Int] = [:]
    /// How far each workflow run had got the last time this bridge picked it up, per session. A
    /// run stays orphaned on disk forever once it is abandoned, so a run that has not moved since
    /// it was last continued is left alone — while a long one that keeps advancing keeps being
    /// continued, which is the whole point.
    private var handledOrphans: [String: [String: Int]] = [:]
    /// Sessions asleep until the account has quota again, and when that is.
    private var cooldowns: [String: Date] = [:]
    /// Every stretch of work the pushes wait to see the end of, and the generation of the settle
    /// check each is owed, so a check overtaken by a newer one does nothing.
    private var work = WorkSpans()
    private var settleChecks: [String: Int] = [:]
    /// The same two facts — what is running, what is waiting — written where they survive the
    /// process. Everything above this line is lost the moment the machine stops, which is exactly
    /// when it matters most.
    private var journal: TurnJournal
    private let journalURL: URL
    /// A turn stopped by `abortTurn`, or one that reported an error before it closed — the same two
    /// facts a Live Activity card keeps, tracked here too because a session nobody has ever opened
    /// a card for has no card to ask. Set when a turn opens, consumed by ``lastEndings`` when it
    /// closes.
    private var stoppedTurns: Set<String> = []
    /// When a person last stopped each conversation, until they next say something in it.
    private var stoppedAt: [String: Date] = [:]
    private var failedTurns: Set<String> = []
    private var failedMessages: [String: String] = [:]
    /// What `/sessions/:id/wait` answers once a session is idle, recorded at the same choke points
    /// that settle a Live Activity card. Transient like the rest of this turn-scoped bookkeeping —
    /// a restart loses it, exactly as it loses ``autoContinues`` and everything else above.
    private var lastEndings: [String: LastTurnEnding] = [:]
    /// The wait between attempts each open turn is in, if any — so a client that opens the chat in
    /// the middle of one reads it off the fetch instead of waiting for the next attempt to fail.
    private var retryWaits: [String: RetryWait] = [:]

    private struct QueuedPrompt {
        let prompt: String
        let displayPrompt: String
        let model: String?
        let effort: String?
        /// The harness's own turn (work coming back, a wake), which never says what level the
        /// person's conversation runs at.
        var fromHarness = false

        var record: QueuedRecord {
            QueuedRecord(
                prompt: prompt, displayPrompt: displayPrompt, model: model, effort: effort)
        }

        init(prompt: String, displayPrompt: String, model: String?, effort: String?, fromHarness: Bool = false) {
            self.prompt = prompt
            self.displayPrompt = displayPrompt
            self.model = model
            self.effort = effort
            self.fromHarness = fromHarness
        }

        init(_ record: QueuedRecord) {
            prompt = record.prompt
            displayPrompt = record.displayPrompt
            model = record.model
            effort = record.effort
        }
    }

    /// What ``send(_:request:)`` did with a prompt. Both outcomes are accepted (202): a client
    /// treats any non-2xx as message-lost and hands the text back to the composer, so refusing a
    /// queued prompt would eat it.
    enum SendOutcome: Sendable, Equatable {
        case started
        case queued(position: Int)
        case unknownSession
    }
    /// Attached after construction (the index is built from the same config, but later), so a
    /// finished turn can report *why* it ended when a goal drove it.
    private weak var index: TranscriptIndex?

    func attach(agents: AgentService) { agentService = agents }

    func attach(agentHistory: @escaping @Sendable (String) async -> [Message]?) {
        self.agentHistory = agentHistory
    }

    /// Reads runs from somewhere other than the agents' own records, which a test scripts.
    func attach(runWatches: @escaping @Sendable (String) async -> (any AgentRunWatch)?) {
        self.runWatches = runWatches
    }

    /// Told what the first ready agent would run, each time the agents change.
    func noteStandIn(_ model: String?) { standInModel = model }

    /// Whether Claude Code is on this machine. Asked each time: somebody may install it while
    /// the bridge runs.
    var hasClaude: Bool { runner.claude.isInstalled }

    /// The model a conversation that names none runs: what this machine's own Claude would, and
    /// on a machine without Claude Code the first ready agent's, so a chat started there works
    /// instead of failing on a program that is not installed.
    func modelForNewChats() -> String {
        if !hasClaude, let standInModel { return standInModel }
        return defaults.model()
    }

    /// The effort that goes with ``modelForNewChats()``. A hosted agent keeps its own.
    private func effortForNewChats() -> String {
        if !hasClaude, standInModel != nil { return "" }
        return defaults.effort()
    }

    func observeTurnEnds(_ observer: @escaping @Sendable (String, TurnEndNote) async -> Void) {
        turnEndObserver = observer
    }

    func attach(index: TranscriptIndex) {
        self.index = index
    }

    /// Whether an interrupted turn continues on its own when the session has no opinion of its own.
    /// A machine that is left running work unattended wants this; a machine somebody is sitting in
    /// front of does not, which is why it is a decision and not a behaviour.
    private let autoResumeDefault: Bool

    /// Whether a conversation ended to free memory goes on by itself (``PickUpJudge``).
    private let picksUpPending: Bool

    /// The long-lived CLI behind each conversation, and the turn each one currently has open. A
    /// process outlives its turns so the work a turn leaves running in the background outlives it
    /// too; it is let go once it has been idle for ``processTTL`` with nothing running.
    private var processes: [String: ClaudeProcess] = [:]
    /// The ACP agents this machine runs besides Claude, attached after construction.
    private var agentService: AgentService?
    /// One agent process per conversation with an agent, kept between turns like Claude's.
    private var agentConnections: [String: AcpConnection] = [:]
    /// The kinds of peer each agent's session was opened with tools for.
    private var agentOffers: [String: Set<PeersMCP.Offer>] = [:]
    private var agentSessionFacts: [String: AcpSessionFacts] = [:]
    private var agentTranslators: [String: AcpTranslator] = [:]
    /// The model and level each agent connection was last set to, so a turn changes them only
    /// when the person did.
    private var agentChoices: [String: AgentChoice] = [:]
    /// The last reading each agent gave of its session's window.
    private var agentWindows: [String: AgentWindow] = [:]
    /// When each agent conversation's last turn here ended, for the short while its agent is
    /// still writing that turn down.
    private var agentTurnClosedAt: [String: Date] = [:]
    /// Where Oh My Pi keeps its transcripts on this machine, for reading the background jobs a
    /// conversation carries between turns without asking the model anything.
    private let ompSessionsRoot: String
    /// The transcript file each conversation's Oh My Pi session was found in, once located.
    private var ompTranscriptPaths: [String: String] = [:]
    /// The last reading of each Oh My Pi transcript's background jobs, so a pulse on a file that
    /// has not moved costs one `lstat` and no JSON parse.
    private var ompJobReadings: [String: OmpJobReading] = [:]
    /// Background jobs a closed Oh My Pi turn left running, by job id: when Oh My Pi's own result
    /// notice lands the bridge picks the work back up for the agent, since an ACP session records
    /// that notice without starting a turn.
    private var awaitedAgentJobs: [String: Set<String>] = [:]

    /// When opencode's message store was last asked about each conversation's background jobs.
    private var opencodeLastPoll: [String: Date] = [:]
    private var opencodeRefreshing: Set<String> = []
    private static let opencodeBackgroundPoll: TimeInterval = 3

    private struct OmpJobReading {
        var path: String
        var size: UInt64
        var modified: Date?
        var jobs: [AgentBackgroundJob]
    }
    /// Names given to a hosted agent's conversation while a turn ran, owed to the agent.
    private var namesOwed: [String: String] = [:]
    /// The turn each agent's open prompt is feeding, by when that turn began. An agent that asks
    /// the person something stays inside one prompt across the turn that asked and the turn the
    /// answer starts, so the prompt's end closes whichever of them it is feeding and no other.
    private var agentPromptTurns: [String: Date] = [:]
    /// Turns waiting for the agent's open prompt to end before they send one of their own.
    private var agentPromptWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    /// The question each agent is waiting on, asked on a card its turn ended with.
    private var agentQuestions: [String: HeldQuestion] = [:]
    /// What each agent's open turn is waiting on the person's leave for.
    private var agentPermissions: [String: [HeldPermission]] = [:]
    /// Conversations last written to by an app that shows permission cards.
    private var showsPermissionCards: Set<String> = []
    /// Told when a turn ends, with the session and how it ended: the scheduler's ear.
    private var turnEndObserver: (@Sendable (String, TurnEndNote) async -> Void)?
    /// The brief an expert's conversation starts every process with, asked of the expert store.
    private var briefProvider: (@Sendable (String, String) async -> String?)?
    private var openTurns: [String: OpenTurn] = [:]
    private let processTTL: TimeInterval
    /// How many idle processes are kept at once. Each is a whole CLI in memory; past this the
    /// least recently used goes, whatever its keep.
    private let processPool: Int
    /// How long an interrupted turn is given to close before its process is ended outright — a
    /// tool that will not die under the CLI's own interrupt is not one to wait on forever.
    private let abortGrace: TimeInterval
    /// How long a turn whose process has never written a line is given before the launch is called
    /// failed. A CLI that is going to speak speaks in seconds; one that never does is wedged on
    /// startup — loading a transcript it cannot load, or waiting on something nobody will answer —
    /// and the turn it holds open would otherwise never close.
    private let launchTimeout: TimeInterval
    /// How long an open turn may go without a single line from its process before the process is
    /// ended and the turn closed. Generous on purpose: one foreground tool call can run for a very
    /// long time without the CLI saying anything, and ending a turn that is merely slow is worse
    /// than leaving a wedged one a while longer.
    private let turnSilenceTTL: TimeInterval
    /// How long a background shell past its budget must show no CPU time and no output before
    /// the bridge ends it. Zero leaves stuck shells to the person, reported but running.
    private let stallWindow: TimeInterval
    /// How often the agent's own record is read while a run whose prompt failed is followed.
    private let agentFollowInterval: TimeInterval
    /// How long a run whose prompt failed is followed at most before the failure is said after all.
    static let agentFollowLimit: TimeInterval = 86_400
    /// Readings of the agent's record in a row that may go unanswered before the failure is said.
    static let agentFollowPatience = 5
    /// Reads a conversation's history from where its agent keeps it, by the agent's session id.
    private var agentHistory: (@Sendable (String) async -> [Message]?)?
    /// What reads an agent's runs in place of ``AgentService/runWatch(for:)``.
    private var runWatches: (@Sendable (String) async -> (any AgentRunWatch)?)?

    private struct OpenTurn {
        var assembler: Assembler
        let startedAt: Date
        let turnClaudeID: String
        let resume: String?
        var reportedSessionID: String?
        /// The answer the turn closes with in place of what was assembled from its stream: the
        /// agent's own copy of a run that went on after its stream had stopped.
        var settled: [Message]? = nil
        /// Began by itself just after a stop, to be stopped before it says anything.
        var unwanted = false
        /// The line put in the conversation for what started it, when nobody typed.
        var wakeID: String? = nil
    }

    /// The last background work each conversation's process reported ended, until a turn begins:
    /// a turn the CLI then starts by itself is about it.
    private var reportedWork: [String: HarnessWake] = [:]

    init(
        runner: ClaudeRunner, defaults: MachineDefaults, storeURL: URL,
        projectsDir: String = "", pusher: LiveActivityPusher = LiveActivityPusher(client: nil),
        devicePusher: DevicePusher = DevicePusher(client: nil, devicesURL: nil),
        autoResumeDefault: Bool = false, picksUpPending: Bool = true, processTTL: TimeInterval = 1800, processPool: Int = 4,
        abortGrace: TimeInterval = 5, launchTimeout: TimeInterval = 300,
        turnSilenceTTL: TimeInterval = 7200, stallWindow: TimeInterval = ClaudeProcess.stallWindow,
        agentFollowInterval: TimeInterval = 4, ompSessionsRoot: String? = nil,
        uploads: UploadShelf? = nil
    ) {
        self.uploads = uploads
        self.autoResumeDefault = autoResumeDefault
        self.picksUpPending = picksUpPending
        self.agentFollowInterval = agentFollowInterval
        self.ompSessionsRoot =
            ompSessionsRoot
            ?? OmpLibrary.sessionsDirectory(
                home: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment)
        self.stallWindow = stallWindow
        self.processTTL = processTTL
        self.processPool = max(1, processPool)
        self.abortGrace = abortGrace
        self.launchTimeout = launchTimeout
        self.turnSilenceTTL = turnSilenceTTL
        self.pusher = pusher
        self.devicePusher = devicePusher
        self.runner = runner
        self.defaults = defaults
        self.storeURL = storeURL
        let writer = StoreWriter(url: storeURL)
        self.writer = writer
        sessions = SessionShelf(read: { session in
            let id = session.id
            let messages = Self.healed(
                StoreWriter.messages(of: id, besides: storeURL), agent: session.agent)
            writer.noteRead(id, messages)
            return messages
        })
        self.projectsDir = projectsDir
        journalURL = TurnJournal.url(besides: storeURL)
        journal = TurnJournal.load(from: journalURL)
        hiddenTranscripts = Self.loadHidden(from: Self.hiddenURL(for: storeURL))
        marks = MarksLedger.load(
            from: Self.marksURL(for: storeURL), legacySaved: Self.savedURL(for: storeURL))
        let stored = Self.loadStored(from: storeURL)
        for session in stored.sessions {
            if stored.filed.contains(session.id) {
                sessions.placeShelved(session)
                if Self.staysInMemory(session) { _ = sessions[session.id] }
            } else {
                sessions[session.id] = session
            }
            order.append(session.id)
        }
        writer.noteLoaded(stored.filed)
        let restored = Self.restoredQueues(journal: &journal, sessions: sessions)
        sharedQueues = restored.items
        pausedQueues = Set(restored.ids)
        restoredQueueIDs = restored.ids
        if restored.rewritten { journal.write(to: journalURL) }
    }

    /// Brings the journaled queues back, all of them paused: after a restart or a crash nothing
    /// runs unattended, and the clients offer Resume. A queue whose session is gone is dropped.
    private static func restoredQueues(
        journal: inout TurnJournal, sessions: SessionShelf
    ) -> (items: [String: [HeldQueueItem]], ids: [String], rewritten: Bool) {
        var items: [String: [HeldQueueItem]] = [:]
        var changed = false
        for (id, queue) in journal.queues.sorted(by: { $0.key < $1.key }) {
            guard sessions.contains(id), !queue.items.isEmpty else {
                journal.queues[id] = nil
                changed = true
                continue
            }
            items[id] = queue.items
            if !queue.paused {
                journal.queues[id]?.paused = true
                changed = true
            }
        }
        return (items, items.keys.sorted(), changed)
    }

    func list(
        activeClaudeIDs: Set<String> = [], transcriptDates: [String: Date] = [:],
        agents: [String: AgentActivity] = [:], settings: [String: TranscriptSettings] = [:],
        lastWords: [String: String] = [:], agentDates: [String: Date] = [:],
        work: [String: WorkedTime] = [:], places: [String: WorkedPlace] = [:]
    ) -> [SessionSummary] {
        order.compactMap { id -> SessionSummary? in
            guard let session = sessions.peek(id) else { return nil }
            var summary = session.summary
            let claudeID = session.claudeSessionID ?? session.id
            // A turn this bridge is running IS liveness, regardless of transcript recency: a
            // single tool can run quietly for ten minutes, and the row must not flicker to idle
            // while the process the bridge spawned is still working.
            let waiting = waitingWork(of: session, transcriptMoved: transcriptDates[claudeID])
            summary.active = waiting == nil
                && (activeClaudeIDs.contains(claudeID)
                    || inFlight.contains(id)
                    || (runnerTurnClaudeIDs[claudeID] ?? 0) > 0)
            // The record says what the session was created with; the transcript says what
            // answered last. A `/model` typed into a terminal only exists in the transcript.
            if let observed = settings[claudeID] {
                if let model = observed.model { summary.model = model }
                summary.effort = Self.reconciledEffort(
                    stored: summary.effort, observed: observed.effort)
            }
            if waiting == nil, let working = agents[claudeID] {
                summary.agents = working.count
                summary.agentTask = working.task
            }
            if let fresh = transcriptDates[claudeID], fresh > summary.updatedAt {
                summary.updatedAt = fresh
            }
            if let agentID = session.agentSessionID, let moved = agentDates[agentID],
                agentCopyMoved(session, to: moved)
            {
                summary.updatedAt = moved
            }
            if let interruption = session.interruption, !interruption.isResumed {
                summary.interrupted = true
                summary.pending = waiting
            }
            if (autoContinues[id] ?? 0) > 0, summary.active == true {
                summary.resuming = true
            }
            if summary.turnOpen != true, let work = carriedWork[id] {
                summary.backgroundTasks = work.tasks
                summary.backgroundTask = work.task
                summary.backgroundSince = work.since
                summary.backgroundStalled = work.stalled
            }
            summary.lastWords = summary.active == true ? nil : lastWords[claudeID]
            tellWork(of: session, from: work, in: &summary)
            summary.workedIn = Self.place(of: session, in: places)
            return summary
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// What the conversation waits for, if its work was ended to free memory. The transcript such an
    /// ending leaves reads as a turn still going for minutes, so only one that was written to since
    /// says that somebody carried it on in a terminal.
    private func waitingWork(of session: Session, transcriptMoved moved: Date?) -> PendingWork? {
        guard let interruption = session.interruption, let pending = interruption.pending else { return nil }
        guard let moved, moved > interruption.detectedAt.addingTimeInterval(Self.endingSlack) else { return pending }
        return nil
    }

    /// Where the conversation worked, by the record it is in now, or by the last one that said when
    /// it was carried on in a new one.
    private static func place(of session: Session, in places: [String: WorkedPlace]) -> WorkedPlace? {
        guard session.agent == nil else { return session.agentSessionID.flatMap { places[$0] } }
        return places[session.claudeSessionID ?? session.id]
            ?? (session.priorClaudeSessionIDs ?? []).reversed().lazy.compactMap { places[$0] }.first
    }

    /// How long the conversation has been worked in. A turn this bridge runs may have begun before
    /// the transcript says so, and what the transcript holds open from before it is a turn that died.
    private func tellWork(
        of session: Session, from counted: [String: WorkedTime], in summary: inout SessionSummary
    ) {
        let began = openTurns[session.id]?.startedAt
        let transcript = session.agent == nil ? session.claudeSessionID ?? session.id : session.agentSessionID
        if let work = transcript.flatMap({ counted[$0] }) {
            let isPast = began.map { (work.lastAt ?? .distantPast) < $0 } ?? false
            summary.tell(work, turnOpen: !isPast && (began != nil || summary.active == true))
            if session.agent == nil {
                summary.workedSeconds? += earlierWork(session.priorClaudeSessionIDs ?? [], before: work, in: counted)
            }
        } else {
            summary.workedSeconds = session.agentWorked ?? (began != nil && Self.isFirstTurn(of: session) ? 0 : nil)
        }
        if summary.workedSeconds != nil, summary.turnStartedAt == nil { summary.turnStartedAt = began }
    }

    /// Whether a conversation whose turn runs, or has just ended, has had no other. Its messages are
    /// off the shelf while it does.
    private static func isFirstTurn(of session: Session) -> Bool {
        session.messages.count { $0.role == .user && $0.notice == nil } <= 1
    }

    /// The time in the transcripts the conversation went through before the one it is in. One that was
    /// carried on in a copy is in that copy already, so only what was over before the next began counts.
    private func earlierWork(
        _ priors: [String], before current: WorkedTime, in counted: [String: WorkedTime]
    ) -> Double {
        var start = current.beganAt ?? .distantPast
        var seconds = 0.0
        for prior in priors.reversed() {
            guard let work = counted[prior], let last = work.lastAt, last < start else { continue }
            seconds += work.reading(turnOpen: false).seconds
            start = work.beganAt ?? start
        }
        return seconds.rounded()
    }

    func get(_ id: String) -> Session? { sessions[id] }

    /// The session with its messages, read from disk away from this actor when they are on the
    /// shelf. A long conversation takes a hundred milliseconds to decode, and decoded here it held
    /// back every frame of every turn running on the machine.
    func open(_ id: String) async -> Session? {
        if let shelving = sessions.shelving(of: id) {
            let url = storeURL
            let agent = sessions.peek(id)?.agent
            let messages = await Task.detached(priority: .userInitiated) {
                Self.healed(StoreWriter.messages(of: id, besides: url), agent: agent)
            }.value
            if sessions.takeDown(id, with: messages, from: shelving) { writer.noteRead(id, messages) }
        }
        return sessions[id]
    }

    /// The session's record, without its messages when they are on the shelf: for what the
    /// conversation is (its ids, folder, title), never what was said in it.
    func record(_ id: String) -> Session? { sessions.peek(id) }

    /// The conversations with ACP agents, whose only transcript is this store.
    func agentConversations() -> [Session] {
        sessions.records.filter { $0.agent != nil }.map { record in
            var session = record
            session.messages = sessions.messages(of: record.id)
            return session
        }
    }

    // MARK: - An agent's own copy

    /// How far the agent's date may sit past the bridge's before its copy counts as moved. A
    /// conversation from before the bridge kept the date is given a minute: its agent stamped
    /// its own bookkeeping after the last turn here, and that is not somebody else writing.
    private static let agentCopySlack: TimeInterval = 1
    private static let agentCopyGrandfatherSlack: TimeInterval = 60
    /// How long after a turn here the agent's bookkeeping (a title, a summary) is still taken
    /// for the end of that turn.
    private static let agentSettleWindow: TimeInterval = 15

    /// Whether the agent's copy of a conversation was written by somebody else since this bridge
    /// last read it: continued in the agent's own terminal, or by an app that reaches the agent
    /// directly. Never while a turn runs here, since that turn is what is moving it.
    func agentCopyMoved(_ session: Session, to date: Date) -> Bool {
        guard session.agent != nil, !inFlight.contains(session.id), agentQuestions[session.id] == nil else {
            return false
        }
        guard let synced = session.agentSyncedAt else {
            return date.timeIntervalSince(session.updatedAt) > Self.agentCopyGrandfatherSlack
        }
        return date.timeIntervalSince(synced) > Self.agentCopySlack
    }

    func agentCopyMoved(_ id: String, to date: Date) -> Bool {
        sessions.peek(id).map { agentCopyMoved($0, to: date) } ?? false
    }

    /// Takes the dates the agents list for their conversations. A date stamped just after a turn
    /// here ended is that turn settling in the agent's own store, and is recorded as read.
    func noteAgentDates(_ dates: [String: Date], now: Date = Date()) {
        guard !agentTurnClosedAt.isEmpty else { return }
        var absorbed = false
        for (id, closed) in agentTurnClosedAt {
            guard now.timeIntervalSince(closed) <= Self.agentSettleWindow else {
                agentTurnClosedAt[id] = nil
                continue
            }
            guard let agentID = sessions.peek(id)?.agentSessionID, let date = dates[agentID],
                date > (sessions.peek(id)?.agentSyncedAt ?? .distantPast),
                date.timeIntervalSince(closed) <= Self.agentSettleWindow
            else { continue }
            sessions.edit(id) { $0.agentSyncedAt = date }
            absorbed = true
        }
        if absorbed { persist() }
    }

    /// Brings a conversation up to its agent's copy: what was said elsewhere is added after what
    /// this bridge holds, and nothing it holds is rewritten. Answers whether anything was new.
    @discardableResult
    func mergeAgentHistory(_ id: String, _ history: AgentConversations.History) -> Bool {
        guard var session = sessions[id], session.agent != nil, !inFlight.contains(id),
            agentQuestions[id] == nil
        else { return false }
        let date = history.row.updatedAt
        session.agentSyncedAt = max(date, session.agentSyncedAt ?? .distantPast)
        guard let merged = AgentHistoryMerge.merged(held: session.messages, read: history.messages)
        else {
            sessions[id] = session
            persist()
            return false
        }
        let known = Dictionary(session.messages.map { ($0.id, $0) }) { first, _ in first }
        session.messages = merged
        session.updatedAt = max(session.updatedAt, date)
        if session.customTitle != true, let title = history.title ?? history.row.title,
            session.title != title
        {
            session.title = title
            session.agentTitled = true
        }
        sessions[id] = session
        persist()
        let broadcaster = broadcaster(for: id)
        for message in merged where known[message.id] != message {
            broadcaster.send(.messageUpserted(message))
        }
        return true
    }

    // MARK: - Winding a conversation back

    enum RevertOutcome: Sendable, Equatable {
        case reverted(SessionRevert)
        case restored
        case unknownSession
        /// A turn holds the conversation, or another revert is under way: asked again in a
        /// moment, it may go through.
        case busy
        case refused(String)
    }

    static let cannotRevert = "This conversation's agent cannot wind it back."
    static let revertNeedsAnswer = "The agent is waiting on an answer. Answer or dismiss its question first."
    static let revertNotAPrompt = "A conversation is wound back to one of your own messages."
    static let revertNotHeld =
        "The agent holds no record of that message, so it cannot be wound back to. Pick the message before or after it."

    /// Conversations whose agent is being asked to wind them back, or to undo that, right now.
    /// A message sent meanwhile waits in the queue and starts once the agent has answered.
    private var rewinding: Set<String> = []

    /// Answers what winds an agent's conversations back, in place of asking the agents on the
    /// machine.
    private var rewinderSource: (@Sendable (_ agent: String) async -> (any AgentRewinder)?)?

    func windBack(with source: @escaping @Sendable (_ agent: String) async -> (any AgentRewinder)?) {
        rewinderSource = source
    }

    private func rewinder(for agent: String) async -> (any AgentRewinder)? {
        if let rewinderSource { return await rewinderSource(agent) }
        return await agentService?.rewinder(for: agent)
    }

    /// Whether the conversation's agent can wind it back.
    func canRevert(_ session: Session) async -> Bool {
        guard let agent = session.agent else { return false }
        return await rewinder(for: agent) != nil
    }

    /// Whether a message for the conversation waits its turn and does not start now.
    private func holdsMessages(_ id: String) -> Bool {
        inFlight.contains(id) || rewinding.contains(id)
    }

    /// Winds a conversation back to one of the person's messages: it and everything after it
    /// are set aside, and the agent puts the files it changed since back as they were. Nothing
    /// is dropped yet. A second revert further back replaces the first.
    func revert(_ id: String, to messageID: String) async -> RevertOutcome {
        guard let agent = sessions.peek(id)?.agent else {
            return !sessions.contains(id) ? .unknownSession : .refused(Self.cannotRevert)
        }
        guard let rewinder = await rewinder(for: agent) else { return .refused(Self.cannotRevert) }
        guard let session = sessions[id] else { return .unknownSession }
        guard let agentSession = session.agentSessionID else { return .refused(Self.cannotRevert) }
        guard !holdsMessages(id) else { return .busy }
        guard agentQuestions[id] == nil else { return .refused(Self.revertNeedsAnswer) }
        guard let index = session.messages.firstIndex(where: { $0.id == messageID }),
            session.messages[index].role == .user
        else { return .refused(Self.revertNotAPrompt) }
        rewinding.insert(id)
        defer { endRewind(id) }
        do {
            let prompts = try await rewinder.prompts(
                in: agentSession, since: AgentPromptMatch.readFrom(session.messages, at: index))
            guard
                let agentMessage = AgentPromptMatch.agentID(
                    for: index, in: session.messages, among: prompts)
            else { return .refused(Self.revertNotHeld) }
            let files = try await rewinder.rewind(agentSession, to: agentMessage)
            let revert = SessionRevert(messageID: messageID, files: files, agentMessageID: agentMessage)
            guard standRevert(id, revert) else { return .unknownSession }
            return .reverted(revert)
        } catch let failure as AgentRewindFailure {
            return .refused(failure.words)
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// Undoes the standing revert: what it set aside is in effect again and the files are as
    /// the agent left them. A conversation with none standing is already there.
    func restoreRevert(_ id: String) async -> RevertOutcome {
        guard let session = sessions[id] else { return .unknownSession }
        guard session.revert != nil else { return .restored }
        guard let agent = session.agent, let agentSession = session.agentSessionID,
            let rewinder = await rewinder(for: agent)
        else { return .refused(Self.cannotRevert) }
        guard !holdsMessages(id) else { return .busy }
        rewinding.insert(id)
        defer { endRewind(id) }
        do {
            try await rewinder.restore(agentSession)
            standRevert(id, nil)
            return .restored
        } catch let failure as AgentRewindFailure {
            return .refused(failure.words)
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// Records what the agent just did to the conversation and tells every client. The agent
    /// stamped its copy in doing it, which is this bridge's own doing and nobody else's.
    @discardableResult
    private func standRevert(_ id: String, _ revert: SessionRevert?) -> Bool {
        guard let session = sessions[id],
            revert.map({ standing in session.messages.contains { $0.id == standing.messageID } }) ?? true
        else { return false }
        sessions.edit(id) { $0.revert = revert }
        sessions.edit(id) { $0.agentSyncedAt = Date() }
        persist()
        broadcaster(for: id).send(.revert(revert))
        return true
    }

    private func endRewind(_ id: String) {
        rewinding.remove(id)
        drainQueueIfIdle(id)
    }

    /// Makes the standing revert final here, as the agent makes it final in its own store the
    /// moment it is prompted again: what was set aside leaves the transcript, and every client
    /// is told from which message on.
    private func commitRevert(_ id: String) {
        guard var session = sessions[id], let revert = session.revert else { return }
        session.revert = nil
        if let boundary = session.messages.firstIndex(where: { $0.id == revert.messageID }) {
            session.messages.removeSubrange(boundary...)
        }
        let rechaptered = ChapterBook.cut(&session)
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.revertCommitted(messageID: revert.messageID))
        if rechaptered { publishChapters(id) }
    }

    /// Brings a revert standing here in line with the agent's own word on it, for a
    /// conversation somebody went on with in the agent's own terminal: a message sent there
    /// made the revert final, and an undo there brought everything back. Either way the agent
    /// no longer holds it, and whether it still holds the message says which it was.
    func followAgentRevert(_ id: String) async {
        guard let session = sessions[id], let revert = session.revert, let agent = session.agent,
            let agentSession = session.agentSessionID, let agentMessage = revert.agentMessageID,
            let index = session.messages.firstIndex(where: { $0.id == revert.messageID }),
            !holdsMessages(id), let rewinder = await rewinder(for: agent)
        else { return }
        let undone: Bool
        do {
            guard try await rewinder.standing(in: agentSession) == nil else { return }
            undone = try await rewinder.prompts(
                in: agentSession, since: AgentPromptMatch.readFrom(session.messages, at: index)
            ).contains { $0.id == agentMessage }
        } catch {
            return
        }
        guard sessions.peek(id)?.revert == revert, !holdsMessages(id) else { return }
        if undone {
            sessions.edit(id) { $0.revert = nil }
            persist()
            broadcaster(for: id).send(.revert(nil))
        } else {
            commitRevert(id)
        }
    }

    /// The agent's own copies a conversation stands for, so deleting it here can delete them
    /// there too and they do not come back as conversations found in the agent's list.
    func agentCopies(of id: String) -> [String] {
        guard let session = sessions[id], session.agent != nil else { return [] }
        var copies = [session.agentSessionID].compactMap { $0 }
        if session.imported == true, !copies.contains(session.id) { copies.append(session.id) }
        return copies
    }

    /// The conversations bookmarked on this machine.
    func saved() -> Set<String> { marks.savedIDs }

    /// Records what a person decided about a conversation. Kept beside the store rather than
    /// inside a session record so a transcript the bridge has only discovered can be marked
    /// without being adopted into a store that would then own its title. The bookmark is also
    /// written where a downgraded bridge reads it.
    @discardableResult
    func applyMarks(_ id: String, _ change: MarkChange, updatedAt: Date?, now: Date = Date())
        -> Bool
    {
        let bookmarked = marks.savedIDs
        guard marks.apply(change, to: id, updatedAt: updatedAt, now: now) else { return false }
        persistMarks(bookmarkedBefore: bookmarked)
        return true
    }

    /// Takes in the marks a server that hosted an agent before this bridge kept for the agent's
    /// conversations. Each mark goes to its later decision, so this is safe to repeat for as
    /// long as that server is still written to.
    func inheritMarks(_ inherited: [String: SessionMarks], now: Date = Date()) {
        let bookmarked = marks.savedIDs
        guard marks.merge(inherited, now: now) else { return }
        persistMarks(bookmarkedBefore: bookmarked)
    }

    /// The read marks held for conversations by id, whoever hosts them.
    func readMarks(of ids: [String], now: Date = Date()) -> [String: Date] {
        let (found, moved) = marks.readMarks(of: ids, now: now)
        if moved { marksDirty = true }
        return found
    }

    /// The same rows, each carrying what the person decided about it. Applied to the whole
    /// listing rather than inside ``list(activeClaudeIDs:transcriptDates:agents:settings:lastWords:)``,
    /// because half of a listing is transcripts the store has never adopted.
    func stampingMarks(_ summaries: [SessionSummary], now: Date = Date()) -> [SessionSummary] {
        if marks.noteListed(summaries.map(\.id), now: now) { marksDirty = true }
        return summaries.map { summary in
            var stamped = marks.stamping(summary, now: now)
            stamped.pullRequests = pulls(of: summary.id)
            return stamped
        }
    }

    /// Takes what ``PullLedger`` last read, by transcript id.
    func notePullRequests(_ byTranscript: [String: [PullRequestSummary]]) {
        pullRequests = byTranscript
    }

    /// The pull requests of every transcript the conversation has written: its own id for one
    /// found on disk, and the CLI's ids, the current and the earlier, for one the bridge keeps.
    private func pulls(of id: String) -> [PullRequestSummary]? {
        guard !pullRequests.isEmpty else { return nil }
        var transcripts = [id]
        if let session = sessions.peek(id) {
            transcripts += [session.claudeSessionID].compactMap { $0 } + (session.priorClaudeSessionIDs ?? [])
        }
        var seen = Set<String>()
        let found = transcripts.flatMap { pullRequests[$0] ?? [] }.filter { seen.insert($0.url).inserted }
        return found.isEmpty ? nil : found
    }

    /// Forgets the marks of conversations nothing has listed for a month, and writes down the
    /// sightings that kept the others alive.
    func pruneMarks(listed: Set<String>, now: Date = Date()) {
        let dropped = marks.prune(listed: listed, now: now)
        if dropped || marksDirty { persistMarks() }
    }

    /// Claude session ids already represented by a stored session, plus transcripts the user
    /// deleted — both are excluded from transcript discovery.
    func excludedTranscriptIDs() -> (claimed: Set<String>, hidden: Set<String>) {
        var claimed = Set(sessions.ids)
        for session in sessions.records {
            if let claudeID = session.claudeSessionID { claimed.insert(claudeID) }
            if let priors = session.priorClaudeSessionIDs { claimed.formUnion(priors) }
            if let agentID = session.agentSessionID { claimed.insert(agentID) }
        }
        return (claimed, hiddenTranscripts)
    }

    /// Materializes a discovered transcript as a stored session so it can be resumed, forked,
    /// or cleared. The session keeps the Claude session id as its own id, so client-held ids
    /// stay valid across adoption.
    func adopt(_ session: Session) -> Session {
        if let existing = sessions[session.id] { return existing }
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    func hideTranscript(_ id: String) {
        hiddenTranscripts.insert(id)
        persistHidden()
    }

    func create(_ request: CreateRequest, features: [String]? = nil) -> Session {
        let now = Date()
        var session = Session(
            id: UUID().uuidString,
            title: request.title ?? "New chat",
            directory: Self.normalizedDirectory(request.directory),
            claudeSessionID: nil,
            model: request.model ?? modelForNewChats(),
            effort: request.effort ?? (request.model == nil ? effortForNewChats() : defaults.effort()),
            createdAt: now, updatedAt: now, messages: [], lastCostUSD: nil, lastTokens: nil,
            pendingFork: nil)
        session.clientFeatures = features
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    /// Branches a session: a new session seeded with the source's history and resumable id, flagged
    /// to run its first turn with `--fork-session` so Claude diverges instead of mutating the parent.
    func fork(_ id: String) -> Session? {
        guard let source = sessions[id] else { return nil }
        let now = Date()
        var session = Session(
            id: UUID().uuidString,
            title: "Fork of \(source.title)",
            directory: source.directory,
            claudeSessionID: source.claudeSessionID,
            model: source.model,
            effort: source.effort,
            createdAt: now, updatedAt: now,
            messages: source.messages,
            lastCostUSD: source.lastCostUSD, lastTokens: source.lastTokens,
            pendingFork: source.claudeSessionID != nil ? true : nil,
            chapters: ChapterBook.forked(source.chapters, title: "Fork of \(source.title)"),
            chaptersRevision: source.chaptersRevision)
        session.agent = source.agent
        session.agentName = source.agentName
        session.agentForkOf = source.agent == nil ? nil : source.agentSessionID
        sessions[session.id] = session
        order.insert(session.id, at: 0)
        persistNow()
        return session
    }

    func rename(_ id: String, title: String) -> Bool {
        guard sessions[id] != nil else { return false }
        storeTitle(id, title, by: .person, custom: true, synchronously: true)
        writeNameBack(id, title)
        return true
    }

    @discardableResult
    private func storeTitle(
        _ id: String, _ title: String, by namer: Chapter.Namer,
        autoTitled: Bool = false, agentTitled: Bool = false, custom: Bool = false,
        titledAtTurn: Int? = nil, synchronously: Bool = false
    ) -> Bool {
        guard var session = sessions[id] else { return false }
        let prior = session.title
        session.title = title
        if autoTitled { session.autoTitled = true }
        if agentTitled { session.agentTitled = true }
        if custom { session.customTitle = true }
        if let titledAtTurn { session.titledAtTurn = max(session.titledAtTurn ?? 0, titledAtTurn) }
        let rechaptered = ChapterBook.renamed(&session, to: title, by: namer, priorTitle: prior)
        sessions[id] = session
        if synchronously { persistNow() } else { persist() }
        if rechaptered { publishChapters(id) }
        if prior != title { toCard { await $0.retitle(sessionID: id, title: title) } }
        return rechaptered
    }

    /// Writes the name a person gave a hosted agent's conversation where the agent keeps its
    /// own, for an agent that names its conversations (``AgentTitler``). The name here stands
    /// whatever the agent answers, so it is asked once and not waited on; asked while a turn
    /// runs it would race the agent's own naming of the conversation, so it waits for the turn.
    private func writeNameBack(_ id: String, _ title: String) {
        guard let agent = sessions.peek(id)?.agent, let theirs = sessions.peek(id)?.agentSessionID else { return }
        guard openTurns[id] == nil else {
            namesOwed[id] = title
            return
        }
        namesOwed[id] = nil
        Task { [weak self] in
            guard let titler = await self?.rewinder(for: agent) as? any AgentTitler else { return }
            try? await titler.retitle(theirs, to: title)
        }
    }

    /// A turn ended: a name given while it ran is written back now.
    private func writeOwedName(_ id: String) {
        guard let title = namesOwed[id] else { return }
        writeNameBack(id, title)
    }

    /// The agent's own session a hosted agent's conversation goes on in and whether its turn
    /// runs, for reading what the agent started under it. Nil for Claude Code's own.
    func agentSession(of id: String) -> (session: String, running: Bool)? {
        guard let session = sessions[id], session.agent != nil, let theirs = session.agentSessionID
        else { return nil }
        return (theirs, openTurns[id] != nil)
    }

    /// Every conversation with a turn this bridge is holding a slot for, running or queued.
    func sessionsInFlight() -> Set<String> { inFlight }

    /// Every conversation the journal says had a turn open when this process last stopped.
    func journaledSessions() -> Set<String> { Set(journal.turns.keys) }

    /// Deletes a conversation and settles a turn it still had open, after the conversation is
    /// gone so nothing is saved, titled or continued for it: the process is dropped before its
    /// exit can close that turn, so the turn used to stay open for good, and the machine read as
    /// busy, keeping a waiting update from ever restarting it.
    func delete(_ id: String) {
        if let peerGone { Task { await peerGone(id) } }
        pendingPrompts[id] = nil
        if let conversation = floors.removeValue(forKey: id)?.conversation { guestIn[conversation] = nil }
        handovers[id] = nil
        ownTitleSeen[id] = nil
        discardQueue(id)
        namesOwed[id] = nil
        sessions[id] = nil
        closeTurn(id, fallback: nil)
        inFlight.remove(id)
        removeAttachments(of: id)
        order.removeAll { $0 == id }
        broadcasters[id] = nil
        dropProcess(id)
        dropAgentConnection(id)
        agentWindows[id] = nil
        persistNow()
        forgetMarks(id)
    }

    /// A deleted conversation's uploads go with it: they were kept beyond the conversation, and
    /// served to anyone asking for the old path, for as long as the machine lived.
    private func removeAttachments(of id: String) {
        let dir = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(Self.safeFileComponent(id), isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// A deleted conversation takes its queue, and the files kept for it, with it.
    private func discardQueue(_ id: String) {
        for held in sharedQueues.removeValue(forKey: id) ?? [] { removeFiles(of: held) }
        pausedQueues.remove(id)
        startedQueueIDs[id] = nil
        guard journal.queues.removeValue(forKey: id) != nil else { return }
        journal.write(to: journalURL)
    }

    /// A deleted conversation takes its marks with it, the bookmark file included.
    private func forgetMarks(_ id: String) {
        let bookmarked = marks.savedIDs
        guard marks.remove(id) else { return }
        persistMarks(bookmarkedBefore: bookmarked)
    }

    /// Every transcript id a session has owned — its current and prior Claude
    /// ids, plus its own id when that is itself a transcript. Deleting a session
    /// hides all of them so a rotated or compacted transcript can't resurface as
    /// a "discovered" card once its owner is gone.
    func ownedTranscriptIDs(_ id: String) -> Set<String> {
        var ids: Set<String> = [id]
        if let session = sessions[id] {
            if let claude = session.claudeSessionID { ids.insert(claude) }
            if let priors = session.priorClaudeSessionIDs { ids.formUnion(priors) }
        }
        return ids
    }

    /// Resets a session to a fresh Claude conversation (drops history and the resumable id).
    func clear(_ id: String) {
        guard var session = sessions[id] else { return }
        dropProcess(id)
        dropAgentConnection(id)
        ownTitleSeen[id] = nil
        session.agentSessionID = nil
        session.revert = nil
        session.messages = []
        session.claudeSessionID = nil
        session.priorClaudeSessionIDs = nil
        session.autoTitled = nil
        session.titledAtTurn = nil
        let hadChapters = session.chapters != nil
        session.chapters = nil
        session.updatedAt = Date()
        sessions[id] = session
        persistNow()
        if hadChapters { publishChapters(id) }
    }

    /// The store session whose conversation lives in the given CLI transcript, if any — the id
    /// clients address; a discovered transcript is addressed by its own id.
    func sessionID(forClaudeID claudeID: String) -> String? {
        if sessions.contains(claudeID) { return claudeID }
        for session in sessions.records {
            let id = session.id
            if session.claudeSessionID == claudeID { return id }
            if session.priorClaudeSessionIDs?.contains(claudeID) == true { return id }
        }
        return nil
    }

    /// Wires every per-session broadcaster (existing and future) into the bridge-wide hub.
    func installHubTap(_ tap: @escaping @Sendable (String, BridgeEvent) -> Void) {
        hubTap = tap
        for (id, caster) in broadcasters {
            caster.tap = { event in tap(id, event) }
        }
    }

    /// The transcript's account of a session's messages, wearing the names this bridge published
    /// for them.
    ///
    /// The sweep and the tail exist to surface a turn run somewhere else — an interactive `claude`
    /// in a terminal — and they read it off disk, where every message wears the CLI's own name.
    /// A turn this bridge ran is on that same disk, and the moment its suppression lapses the
    /// sweep hands the client the answer it has just finished watching arrive, under a name the
    /// client has never seen: a second copy of the same words, standing until the next transcript
    /// read replaces the lot. Named as published, the same event is an update of the message that
    /// is already there.
    func namedAsPublished(_ folded: [Message], in sessionID: String) -> [Message] {
        guard let stored = sessions[sessionID]?.messages, !stored.isEmpty else { return folded }
        return Self.named(folded, asPublishedIn: stored)
    }

    func broadcaster(for id: String) -> Broadcaster {
        if let existing = broadcasters[id] { return existing }
        let created = Broadcaster()
        if let hubTap {
            created.tap = { event in hubTap(id, event) }
        }
        broadcasters[id] = created
        return created
    }

    /// Runs a Claude turn for a prompt typed now, or, when a turn is already running, queues it
    /// for every client to see. A message that starts a turn is recorded and broadcast at once; a
    /// queued one is not part of the conversation until it starts, so a client shows it in the
    /// queue and nowhere else. Both outcomes are accepted (202): a client treats any non-2xx as
    /// message-lost and hands the text back to the composer.
    @discardableResult
    func send(_ id: String, request: SendRequest, features: [String]? = nil) -> SendOutcome {
        autoContinues[id] = 0
        cooldowns[id] = nil
        guard sessions.contains(id) else { return .unknownSession }
        speakUp(id)
        takeOver(id)
        if let features, sessions.peek(id)?.claudeSessionID == nil, sessions.peek(id)?.clientFeatures == nil {
            sessions.edit(id) { $0.clientFeatures = features }
        }
        if let features {
            if features.contains(Self.clientFeaturePermissions) {
                showsPermissionCards.insert(id)
            } else {
                showsPermissionCards.remove(id)
            }
        }
        chooseMode(id, request)
        var request = request
        handovers[id] = nil
        var guests: [String] = []
        if let peers = request.peers, !peers.isEmpty {
            guests = guestHandles(peers)
            if guests.isEmpty {
                request.text = adoptPeers(id, peers, text: request.text)
            } else {
                keepRoster(id, peers)
            }
        }
        if let peerSent { Task { await peerSent(id) } }
        if case .some(let style) = ReplyStyle.stored(request.replyStyle) {
            sessions.edit(id) { $0.replyStyle = style }
        }
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        guard holdsMessages(id) else {
            let upload = storeAttachments(for: request, sessionID: id)
            guard guests.isEmpty else {
                return openFloor(id, to: guests, display: request.text, prompt: upload.prompt, files: upload.files)
                    ? .started : .unknownSession
            }
            return accept(
                id, display: request.text, runnerPrompt: upload.prompt, files: upload.files,
                model: request.model, effort: request.effort)
        }
        let stored = keepAttachments(request.attachments ?? [], sessionID: id)
        var waiting = Self.held(
            id: UUID().uuidString, text: request.text,
            kind: request.text.hasPrefix("/") ? QueuedItem.commandKind : QueuedItem.promptKind,
            model: request.model, effort: request.effort, stored: stored)
        waiting.item.to = guests.isEmpty ? nil : guests
        sharedQueues[id, default: []].append(waiting)
        publishQueue(id)
        return .queued(position: (pendingPrompts[id]?.count ?? 0) + (sharedQueues[id]?.count ?? 0))
    }

    /// The way of working a message asks an agent's conversation to go on in. It is the
    /// conversation's from then on, for this message and every one after it, queued ones too.
    private func chooseMode(_ id: String, _ request: SendRequest) {
        guard let mode = request.mode, !mode.isEmpty, sessions.peek(id)?.mode != mode else { return }
        let withAgent = sessions.peek(id)?.agent != nil || request.model.flatMap(Self.agentID(inModel:)) != nil
        guard withAgent else { return }
        sessions.edit(id) { $0.mode = mode }
        persist()
    }

    /// One prompt, in the two forms a turn needs it: what the person sees in their own transcript,
    /// and what the CLI is actually handed. They diverge whenever the bridge has to say something
    /// to the model that nobody typed — attachment paths, and the briefing that picks an
    /// interrupted turn back up — and conflating them puts machine-written prose in the
    /// conversation under someone else's name.
    @discardableResult
    private func accept(
        _ id: String, display: String, runnerPrompt: String, files: [FileRef],
        model: String?, effort: String?
    ) -> SendOutcome {
        guard recordUserMessage(id, display: display, files: files) else {
            return .unknownSession
        }
        let queued = QueuedPrompt(
            prompt: runnerPrompt, displayPrompt: display, model: model, effort: effort)
        guard !inFlight.contains(id) else {
            pendingPrompts[id, default: []].append(queued)
            journal.turns[id]?.queued.append(queued.record)
            journal.write(to: journalURL)
            return .queued(position: pendingPrompts[id]?.count ?? 1)
        }
        inFlight.insert(id)
        startTurn(id, queued)
        return .started
    }

    /// Puts the user's words in the conversation and on the wire. A client drops its optimistic
    /// echo by user-message count, so the message exists the moment its turn is accepted or, for
    /// a queued one, the moment it starts.
    private func recordUserMessage(
        _ id: String, display: String, files: [FileRef], addressed: [Speaker]? = nil
    ) -> Bool {
        stoppedAt[id] = nil
        commitRevert(id)
        guard var session = sessions[id] else { return false }
        let userMessage = Message(
            id: UUID().uuidString, role: .user,
            parts: files.map { Part.file($0) } + [.text(display)], createdAt: Date(), addressed: addressed)
        session.messages.append(userMessage)
        let prior = session.title
        if session.title == "New chat"
            || (session.customTitle != true && session.messages.count <= 1)
        {
            session.title = Self.deriveTitle(display, fallback: session.title)
        }
        let rechaptered = ChapterBook.recorded(&session, message: userMessage, priorTitle: prior)
        session.updatedAt = Date()
        sessions[id] = session
        moveToFront(id)
        persist()
        broadcaster(for: id).send(.messageUpserted(userMessage))
        if rechaptered { publishChapters(id) }
        return true
    }

    /// Launches one `claude -p` for a prompt whose turn slot this session already holds.
    private func startTurn(_ id: String, _ queued: QueuedPrompt) {
        guard var session = sessions[id] else {
            inFlight.remove(id)
            return
        }
        reportedWork[id] = nil
        if let model = queued.model, session.agent == nil || Self.agentID(inModel: model) != nil {
            session.model = model
        }
        if let effort = queued.effort { session.effort = effort }
        if !queued.fromHarness {
            let asked = session.effort.isEmpty ? defaults.effort() : session.effort
            session.ultracode = Self.runsUltracode(effort: asked, prompt: queued.prompt)
        }
        sessions[id] = session

        if let agent = session.agent ?? Self.agentID(inModel: session.model) {
            startAgentTurn(id, agent: agent, queued: queued)
            return
        }

        let resume = session.claudeSessionID
        let model = session.model.isEmpty ? defaults.model() : session.model
        let requestedEffort = session.effort.isEmpty ? defaults.effort() : session.effort
        let text = ReplyStyle.attach(queued.prompt, session.replyStyle)
        let ultracode = Self.runsUltracode(effort: requestedEffort, prompt: queued.prompt)
        let effort =
            requestedEffort == Self.ultracodeEffort ? Self.ultracodeRunsAs : requestedEffort
        let fork = session.pendingFork == true
        let directory = session.directory

        let turnClaudeID = resume ?? id
        retainRunnerTurn(turnClaudeID)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: resume,
            prompt: text, displayPrompt: queued.displayPrompt, model: model, effort: effort,
            fork: fork, directory: directory, startedAt: Date(), pid: nil,
            queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let launch = ClaudeLaunch(
            resume: resume, fork: fork, directory: directory ?? runner.workdir,
            ultracode: ultracode, mediaByPath: Self.showsMediaByPath(session),
            modelsByPath: Self.showsModelsByPath(session),
            readOnly: session.peerReadOnly == true)
        // The turn is open from here, before anything is awaited: the row is live and the empty
        // answer is on the wire before the CLI has said a word, exactly as the one-process-per-
        // turn runner did — and a line the process writes in the meantime finds a turn to land
        // in rather than opening one of its own beside this one.
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID, workdir: session.directory), startedAt: Date(),
            turnClaudeID: turnClaudeID, resume: resume, reportedSessionID: resume)
        toCard { await $0.noteTurn(sessionID: id, ultracode: ultracode) }
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        Task {
            await self.launchTurn(
                id, prompt: text, launch: launch, model: model, effort: effort)
        }
    }

    /// Hands the prompt to the conversation's process — the one already there when it can take
    /// the turn, a fresh one otherwise. A process that was replaced or reaped between being
    /// picked and being written to is not the one that will close this turn, so the prompt goes
    /// again on a fresh one, once; a process that merely died keeps the turn until its exit
    /// closes it, because lines may still be arriving.
    private func launchTurn(
        _ id: String, prompt: String, launch: ClaudeLaunch, model: String, effort: String,
        retrying: Bool = false
    ) async {
        guard openTurns[id] != nil else { return }
        let launch = await withPeerTools(await withBrief(launch, for: id), for: id)
        let process: ClaudeProcess
        do {
            process = try await self.process(for: id, launch: launch, model: model, effort: effort)
        } catch {
            publish(id, .error("Failed to launch Claude: \(error.localizedDescription)"))
            closeTurn(id, fallback: hasClaude ? "⚠️ Could not start Claude." : ClaudeProgram.missing)
            return
        }
        let pid = await process.pid
        processPIDs[id] = (ObjectIdentifier(process), pid)
        guard !stoppedTurns.contains(id) else {
            closeTurn(id, fallback: nil)
            return
        }
        registerTurnProcess(id, pid: pid)
        let prompt = await withPeerResults(id, briefed(id, prompt))
        do {
            try await process.send(prompt)
        } catch {
            guard processes[id] === process else {
                guard !retrying else {
                    closeTurn(id, fallback: "⚠️ Could not start Claude.")
                    return
                }
                await launchTurn(
                    id, prompt: prompt, launch: launch, model: model, effort: effort,
                    retrying: true)
                return
            }
            if await process.isRunning { await process.terminate() }
        }
    }

    /// The conversation's process, kept when it can take this turn and replaced when it cannot.
    /// A model is changed in place and an effort level too; a process that refuses either, or
    /// that is on a different transcript or directory, or has exited, is let go for a new one.
    ///
    /// Whatever the outgoing process was carrying goes with it. Its own last word — the `nil` its
    /// exit sends — arrives after the map has moved on and is refused as a line from nobody, and
    /// the process taking its place reports only what changes from an empty set, so a count left
    /// standing here is a count nothing can ever take down.
    /// Whether the app that began a conversation shows the files its replies name.
    static func showsMediaByPath(_ session: Session) -> Bool {
        session.clientFeatures?.contains(clientFeatureMediaByPath) == true
    }

    static func showsModelsByPath(_ session: Session) -> Bool {
        session.clientFeatures?.contains(clientFeatureModelsByPath) == true
    }

    static let clientFeatureMediaByPath = "media-by-path"
    static let clientFeatureModelsByPath = "models-by-path"
    /// What an app says when it draws a card for an agent asking leave to run a tool and can
    /// answer it. A turn sent by an app that does not is given that leave by the bridge, as
    /// every turn was before there were cards.
    static let clientFeaturePermissions = "permissions"

    private func process(
        for id: String, launch: ClaudeLaunch, model: String, effort: String
    ) async throws -> ClaudeProcess {
        if let existing = processes[id] {
            if await existing.serves(launch) {
                var kept = true
                if await existing.model != model { kept = await existing.setModel(model) }
                if kept, await existing.effort != effort { kept = await existing.setEffort(effort) }
                if kept { return existing }
            }
            if processes[id] === existing {
                processes[id] = nil
                setBackgroundWork(id, nil)
            }
            await existing.close()
        }
        if let registered = processes[id] { return registered }
        let process = ClaudeProcess(
            claudePath: runner.claudePath,
            permissionMode: sessions.peek(id)?.peerPermission ?? runner.permissionMode,
            clientNote: runner.appendsClientNote, launch: launch, model: model, effort: effort,
            workLabel: id,
            sink: { [weak self] process, line in await self?.ingest(id, from: process, line: line) },
            onExit: { [weak self] process in await self?.processExited(id, process) },
            onTasksChanged: { [weak self] process, work in
                await self?.noteBackgroundWork(id, from: process, work)
            })
        // Registered before it starts: a fast process speaks before `start()` returns, and a line
        // from a process the store does not know is a line from nobody.
        processes[id] = process
        do {
            try await process.start()
        } catch {
            if processes[id] === process { processes[id] = nil }
            throw error
        }
        return process
    }

    /// Hands one change to the conversation's Live Activity behind every change already handed
    /// over, so a card always hears a turn end before it hears the next one begin.
    private func toCard(_ step: @escaping @Sendable (LiveActivityPusher) async -> Void) {
        let pusher = self.pusher
        cardFeed.send { await step(pusher) }
    }

    /// One event of a turn, on the wire and in the mirror. What the runner's emit closure used to
    /// do from a detached task, done in order on the actor — so the mirror can never see a turn's
    /// final message after the turn has settled.
    private func publish(_ id: String, _ event: BridgeEvent) {
        if case .error(let message) = event {
            failedTurns.insert(id)
            failedMessages[id] = message
            if journal.turns[id] != nil {
                journal.turns[id]?.failed = true
                journal.write(to: journalURL)
            }
        }
        if case .retry(let wait) = event { retryWaits[id] = wait }
        broadcaster(for: id).send(event)
        mirrorLiveTurn(id, event)
        if let conversation = guestIn[id] { relayGuest(conversation, event) }
        let now = Date()
        let title: String? = if case .status("running") = event { sessions.peek(id)?.title } else { nil }
        toCard { await $0.noteEvent(event, sessionID: id, now: now, title: title) }
    }

    /// Every line the conversation's process writes, folded into whatever turn is open. A line
    /// that arrives with no turn open is the CLI starting one on its own — background work it was
    /// carrying between turns ended and it is dealing with the report, as the TUI would — and it
    /// is given a turn to land in rather than being dropped.
    private func ingest(_ id: String, from process: ClaudeProcess, line: String) {
        guard processes[id] === process,
            let data = line.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        fold(id, object)
    }

    /// One stream-json object folded into whatever turn is open — a Claude line, or an agent's
    /// update already translated into one.
    private func fold(_ id: String, _ object: [String: Any]) {
        if let reading = RateLimitReading(event: object, now: Date()) {
            Task { await RateLimitLedger.shared.note(reading) }
        }
        if let wake = Self.workReport(object) { reportedWork[id] = wake }
        if openTurns[id] == nil {
            guard Self.opensTurn(object) else { return }
            let unwanted = followsAStop(id)
            beginUnsolicitedTurn(id, unwanted: unwanted)
            if unwanted { _ = abortTurn(id, keepingPeers: true) }
        }
        guard var turn = openTurns[id] else { return }
        turn.assembler.ingest(
            object, emit: { self.publish(id, $0) },
            report: { toolID, outcome in self.seatBackgroundOutcome(id, toolID: toolID, outcome: outcome) })
        if let sid = turn.assembler.sessionID, sid != turn.reportedSessionID {
            turn.reportedSessionID = sid
            linkClaudeSession(id, claudeSessionID: sid)
        }
        openTurns[id] = turn
        if object["type"] as? String == "result", object[ClaudeProcess.carriedKey] as? Bool != true {
            if let wakeID = turn.wakeID, let chat = HarnessWake.chat(origin: object["origin"]) {
                recordWake(id, chat, as: wakeID)
            }
            closeTurn(id, fallback: nil)
        }
    }

    /// A level asked for while a conversation runs: its turn takes it in at the next step, or
    /// its next turn does when none is under way. The conversation's recorded level is left as
    /// the last message set it, because a message is what changes it; ultracode is a way of
    /// running a process rather than a level, so it waits for the message that asks for it.
    func relevel(_ id: String, effort: String) async -> RelevelOutcome {
        guard let session = sessions.peek(id) else { return .unknownSession }
        let level = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !level.isEmpty else { return .invalid("An effort level is needed.") }
        guard session.agent == nil, level != Self.ultracodeEffort, let process = processes[id] else {
            return .applied(.nextTurn)
        }
        switch await process.relevel(level, duringTurn: openTurns[id] != nil) {
        case .refused: return .refused("Claude Code on this machine did not take the level.")
        case let applied: return .applied(applied)
        }
    }

    /// Which lines are a turn beginning when none is open. The CLI's own bookkeeping — a task
    /// ending, a rate-limit notice — is not; the model speaking, a tool answering, or a turn
    /// closing is.
    /// A `result` on its own is not — a slash command's zero-turn answer that outran its
    /// swallow, say — because a turn opened for it would close at once as an empty message.
    /// Nor is anything a subagent says: the CLI streams a background agent's lines, tagged with
    /// the `parent_tool_use_id` of the call that launched it, long after the parent's turn has
    /// closed, and a turn opened for them would hold the conversation busy with no `result` to
    /// close it until that agent finished.
    static func opensTurn(_ object: [String: Any]) -> Bool {
        if object["parent_tool_use_id"] is String { return false }
        switch object["type"] as? String {
        case "assistant", "stream_event":
            return true
        case "system":
            return object["subtype"] as? String == "init"
        default:
            return false
        }
    }

    /// The harness's report that background work ended, or nil for every other line.
    static func workReport(_ object: [String: Any]) -> HarnessWake? {
        guard object["type"] as? String == "system", object["subtype"] as? String == "task_notification"
        else { return nil }
        return HarnessWake.work(
            summary: object["summary"] as? String, outcome: Assembler.ending(object["status"]))
    }

    /// Puts what started a turn nobody asked for in front of its answer, or says it again under the
    /// same name once the harness has told which chat it was.
    private func recordWake(_ id: String, _ wake: HarnessWake, as messageID: String) {
        guard var session = sessions[id] else { return }
        let held = session.messages.lastIndex { $0.id == messageID }
        let answer = openTurns[id].flatMap { turn in
            session.messages.firstIndex { $0.id == turn.assembler.messageID }
        }
        let line = wake.message(id: messageID, at: (held ?? answer).map { session.messages[$0].createdAt } ?? Date())
        if let held {
            session.messages[held] = line
        } else {
            session.messages.insert(line, at: answer ?? session.messages.endIndex)
        }
        sessions[id] = session
        broadcaster(for: id).send(.messageUpserted(line))
        persist()
    }

    static let unsolicitedDisplayPrompt = "Background work finished."

    /// Whether a turn the CLI starts by itself now is still the work a person just stopped. The
    /// interrupt frees the CLI to take up whatever was waiting behind the turn, a message from
    /// another session or the report of a finished command, and a conversation somebody had stopped
    /// went straight back to work. What was waiting stays in the transcript, where the next turn
    /// reads it.
    private func followsAStop(_ id: String) -> Bool {
        guard processes[id] != nil, let stopped = stoppedAt[id] else { return false }
        return Date().timeIntervalSince(stopped) < Self.stopHolds
    }

    /// How long a stop keeps the CLI from starting again by itself. The turns seen to follow one
    /// began between forty milliseconds and three seconds after it.
    static let stopHolds: TimeInterval = 10

    /// A turn the CLI started by itself. The slot is taken, the row goes live and the journal
    /// records it like any other turn; what differs is only that nothing was typed to start it.
    /// An `unwanted` one is about to be stopped and is announced to nobody: a chat that had just
    /// been stopped would flash as working.
    private func beginUnsolicitedTurn(_ id: String, unwanted: Bool = false) {
        guard let session = sessions[id] else { return }
        inFlight.insert(id)
        if let process = processes[id], let known = processPIDs[id],
            known.process == ObjectIdentifier(process)
        {
            turnProcessIDs[id] = known.pid
        }
        let turnClaudeID = session.claudeSessionID ?? id
        retainRunnerTurn(turnClaudeID)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: session.claudeSessionID,
            prompt: "", displayPrompt: Self.unsolicitedDisplayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: turnProcessIDs[id], queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID, workdir: session.directory), startedAt: Date(),
            turnClaudeID: turnClaudeID, resume: session.claudeSessionID,
            reportedSessionID: session.claudeSessionID, unwanted: unwanted)
        let wake = reportedWork.removeValue(forKey: id)
        guard !unwanted else { return }
        publish(id, .status("running"))
        let wakeID = UUID().uuidString
        openTurns[id]?.wakeID = wakeID
        if wake != nil || !Progress.goesOn(after: session.messages) {
            recordWake(id, wake ?? Progress.line(about: carriedWork[id]), as: wakeID)
        }
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
    }

    /// The turn is over — the CLI closed it, or the process went. What was assembled is the
    /// answer, whole or cut short, and the store settles it the way it always has.
    private func closeTurn(_ id: String, fallback: String?) {
        guard var turn = openTurns.removeValue(forKey: id) else { return }
        if retryWaits[id] != nil { publish(id, .retry(nil)) }
        turn.assembler.closeOpenCompaction(
            stopped: stoppedTurns.contains(id), emit: { self.publish(id, $0) })
        var messages = turn.settled ?? turn.assembler.finalMessages()
        if let fallback, messages.count == 1, messages[0].isBlank {
            messages[0] = Message(
                id: messages[0].id, role: .assistant, parts: [.text(fallback)],
                createdAt: messages[0].createdAt)
        }
        if turn.unwanted { messages.removeAll(where: \.isBlank) }
        for message in recordingFailure(id, in: messages) { publish(id, .messageUpserted(message)) }
        finishTurn(
            id,
            outcome: ClaudeRunner.Outcome(
                messages: messages, claudeSessionID: turn.assembler.sessionID ?? turn.resume,
                costUSD: turn.assembler.costUSD, tokens: turn.assembler.tokens,
                didCompact: turn.assembler.didCompact),
            turnClaudeID: turn.turnClaudeID, startedAt: turn.startedAt)
    }

    /// A failed agent turn's messages with the failure kept on its last answer, so the chat still
    /// says why the work stopped once the event that announced it is gone. An answer that was only
    /// the failure's own words gives them up to it, or a client would say them twice. A turn with
    /// Claude is left as it is: its transcript is the CLI's, which writes the failure itself.
    private func recordingFailure(_ id: String, in messages: [Message]) -> [Message] {
        guard sessions.peek(id)?.agent != nil, !stoppedTurns.contains(id),
            let failure = failedMessages[id], !failure.isEmpty,
            let last = messages.lastIndex(where: { $0.role == .assistant })
        else { return messages }
        var recorded = messages
        recorded[last].error = failure
        if recorded[last].parts == [.text(failure)] { recorded[last].parts = [] }
        return recorded
    }

    /// The conversation's process ended. A turn it had open is closed with what it had produced;
    /// the next prompt starts a fresh process on the same transcript.
    private func processExited(_ id: String, _ process: ClaudeProcess) {
        // A process that was replaced, reaped or dropped is not the one the open turn is on; its
        // exit is its own business and must not close a turn that has just started elsewhere.
        guard processes[id] === process else { return }
        processes[id] = nil
        setBackgroundWork(id, nil)
        guard openTurns[id] != nil else { return }
        closeTurn(id, fallback: nil)
    }

    /// Background work the conversation's process is carrying, as last reported — mirrored here
    /// so a listing, which cannot wait on every process, reads it off the store, and so a change
    /// goes out on the stream the moment the CLI says so rather than on the next sweep.
    private var carriedWork: [String: BackgroundWork] = [:]

    /// When the last of the work a process carried on each transcript ended, by Claude session id.
    private var lastWorkEnd: [String: Date] = [:]

    func backgroundWork(for id: String) -> BackgroundWork? { carriedWork[id] }

    func lastEnding(_ id: String) -> LastTurnEnding? { lastEndings[id] }

    func retryWait(for id: String) -> RetryWait? { retryWaits[id] }

    /// What fills a conversation's window, asked of its CLI: the process already holding the
    /// conversation, or one started on its transcript to answer, which stays for the next turn as
    /// any process does until the reaper lets it go. A conversation with an agent other than Claude,
    /// or with no transcript yet, has nothing a CLI could measure.
    func contextUsage(_ id: String) async -> ContextUsageReport? {
        guard let session = sessions[id] else { return nil }
        guard session.agent == nil else { return agentContextUsage(id, session) }
        let process: ClaudeProcess
        if let live = processes[id], await live.isRunning {
            process = live
        } else {
            guard let resume = session.claudeSessionID else { return nil }
            let model = session.model.isEmpty ? defaults.model() : session.model
            let requested = session.effort.isEmpty ? defaults.effort() : session.effort
            let effort = requested == Self.ultracodeEffort ? Self.ultracodeRunsAs : requested
            let launch = await withBrief(
                ClaudeLaunch(
                    resume: resume, fork: false, directory: session.directory ?? runner.workdir,
                    ultracode: requested == Self.ultracodeEffort,
                    mediaByPath: Self.showsMediaByPath(session), modelsByPath: Self.showsModelsByPath(session)),
                for: id)
            guard let started = try? await self.process(for: id, launch: launch, model: model, effort: effort)
            else { return nil }
            process = started
        }
        guard let data = await process.contextUsage() else { return nil }
        return ContextUsageReport.read(data)
    }

    /// An agent's window as the agent last counted it: how much is used and how much is free.
    /// An agent says nothing of what the used part is made of.
    private func agentContextUsage(_ id: String, _ session: Session) -> ContextUsageReport? {
        guard let window = agentWindows[id], window.size > 0 else { return nil }
        return ContextUsageReport(
            model: Self.agentModel(inModel: session.model), totalTokens: window.used,
            maxTokens: window.size, autoCompactAt: nil,
            categories: [
                .init(id: "conversation", name: "Conversation", tokens: window.used, kind: "used"),
                .init(id: "free", name: "Free space", tokens: max(0, window.size - window.used), kind: "free"),
            ],
            messages: nil, memoryFiles: [], measuredAt: window.measuredAt)
    }

    private func noteBackgroundWork(_ id: String, from process: ClaudeProcess, _ work: BackgroundWork?) {
        guard processes[id] === process else { return }
        setBackgroundWork(id, work)
    }

    /// An Oh My Pi conversation's background jobs as they stand with the process it has now.
    private func ompJobs(for id: String) -> [AgentBackgroundJob] {
        standing(ompRecord(for: id), for: id)
    }

    /// Jobs read from an agent's own record, held against the process the conversation has: one
    /// from before it is over, and a conversation with no process has none running.
    private func standing(_ jobs: [AgentBackgroundJob], for id: String) -> [AgentBackgroundJob] {
        let birth = agentConnections[id]?.bornAt
        return jobs.map { $0.standing(in: birth) }
    }

    /// The background jobs an Oh My Pi conversation's own transcript holds, read again only when
    /// the file has changed. Empty for any other agent, and for a conversation whose transcript has
    /// not been written yet.
    private func ompRecord(for id: String) -> [AgentBackgroundJob] {
        guard let session = sessions.peek(id), session.agent == AgentRecipes.ohMyPi,
            let sid = session.agentSessionID, !sid.isEmpty
        else { return [] }
        var path = ompTranscriptPaths[id]
        if path == nil || !FileManager.default.fileExists(atPath: path!) {
            path = OmpTranscript.transcriptPath(sessionID: sid, inRoot: ompSessionsRoot)
            ompTranscriptPaths[id] = path
        }
        guard let path else { return [] }
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attributes?[.modificationDate] as? Date
        if let held = ompJobReadings[id], held.path == path, held.size == size,
            held.modified == modified
        {
            return held.jobs
        }
        let jobs = OmpBackground.read(atPath: path)
        ompJobReadings[id] = OmpJobReading(path: path, size: size, modified: modified, jobs: jobs)
        return jobs
    }

    /// Mirrors the running background jobs of an Oh My Pi conversation into the work its listing
    /// and stream report, and picks the work back up when a job a closed turn left running ends.
    private func mirrorAgentBackground(_ id: String) {
        guard let session = sessions.peek(id), session.agent == AgentRecipes.ohMyPi else { return }
        reflectAgentBackground(id, jobs: ompJobs(for: id))
    }

    /// The one place carried background work is mirrored onto a conversation and a finished job
    /// picks the work back up, whichever harness the jobs came from.
    private func reflectAgentBackground(_ id: String, jobs: [AgentBackgroundJob]) {
        let live = jobs.filter(\.isLive)
        let work: BackgroundWork? =
            live.isEmpty
            ? nil
            : BackgroundWork(
                tasks: live.count,
                task: live.count == 1 ? live[0].label ?? live[0].id : nil,
                since: live.compactMap(\.startedAt).min(),
                stalled: nil)
        if carriedWork[id] != work { setBackgroundWork(id, work) }
        guard let awaited = awaitedAgentJobs[id], !awaited.isEmpty else { return }
        let finished = jobs.filter { awaited.contains($0.id) && !$0.isLive }
        guard !finished.isEmpty else { return }
        guard isFreeForFollowUp(id) else { return }
        let remaining = awaited.subtracting(finished.map(\.id))
        awaitedAgentJobs[id] = remaining.isEmpty ? nil : remaining
        let reportable = finished.filter(\.hasResult)
        guard !reportable.isEmpty else { return }
        wakeForAgentBackground(id, jobs: reportable)
    }

    /// The background jobs an opencode conversation's own message store holds, or nil when that
    /// store could not be asked.
    private func opencodeJobs(for id: String) async -> [AgentBackgroundJob]? {
        guard let session = sessions.peek(id), session.agent == AgentRecipes.opencode,
            let sid = session.agentSessionID, !sid.isEmpty,
            let watch = await agentService?.backgroundWatch(for: AgentRecipes.opencode)
        else { return nil }
        return await watch.backgroundJobs(in: sid).map { standing($0, for: id) }
    }

    private func noteOpencodeBackgroundAfterTurn(_ id: String) async {
        guard let jobs = await opencodeJobs(for: id) else { return }
        guard let session = sessions.peek(id), session.agent == AgentRecipes.opencode else { return }
        awaitAfterTurn(
            id, jobs: jobs,
            lastSaid: session.messages.last(where: { $0.role == .assistant })?.createdAt)
        reflectAgentBackground(id, jobs: jobs)
    }

    private func refreshOpencodeBackground(_ id: String) async {
        guard !opencodeRefreshing.contains(id) else { return }
        opencodeRefreshing.insert(id)
        defer { opencodeRefreshing.remove(id) }
        guard let jobs = await opencodeJobs(for: id) else { return }
        guard sessions.peek(id)?.agent == AgentRecipes.opencode else { return }
        reflectAgentBackground(id, jobs: jobs)
    }

    /// Which jobs a closed turn still owes the person: every live one, plus any whose result
    /// notice landed after the turn's last answer and so was never in its context.
    private func awaitAfterTurn(_ id: String, jobs: [AgentBackgroundJob], lastSaid: Date?) {
        let cutoff = lastSaid ?? .distantPast
        let awaited = Set(
            jobs.filter { job in
                guard let finished = job.finishedAt else { return true }
                return job.hasResult && finished > cutoff
            }.map(\.id))
        awaitedAgentJobs[id] = awaited.isEmpty ? nil : awaited
    }

    /// Whether nothing else will carry a conversation forward: a turn already open has a finished
    /// job's notice in its context and a queued prompt goes next on its own, so only a free
    /// conversation needs the bridge to start the turn that follows up.
    private func isFreeForFollowUp(_ id: String) -> Bool {
        openTurns[id] == nil && !inFlight.contains(id) && (pendingPrompts[id]?.isEmpty ?? true)
            && (sharedQueues[id] ?? []).isEmpty && !pausedQueues.contains(id)
    }

    /// What makes an unattended Oh My Pi turn actually unattended: when the result notice of a
    /// job the turn left running lands in the agent's transcript, the bridge hands the agent a
    /// prompt to pick the work back up. An ACP session records that notice without starting a
    /// turn, so without this the work waits for the person to type anything.
    private func wakeForAgentBackground(_ id: String, jobs: [AgentBackgroundJob]) {
        guard sessions.contains(id), isFreeForFollowUp(id), sessions.peek(id)?.interruption == nil
        else { return }
        let attempts = autoContinues[id] ?? 0
        guard attempts < AutoContinue.limit else { return }
        autoContinues[id] = attempts + 1
        inFlight.insert(id)
        note(id, AgentBackgroundWords.wakeNotice(for: jobs))
        startTurn(
            id,
            QueuedPrompt(
                prompt: AgentBackgroundWords.wakePrompt(for: jobs),
                displayPrompt: AgentBackgroundWords.wakeDisplay(for: jobs),
                model: nil, effort: nil, fromHarness: true))
    }

    /// A turn just closed: the jobs it left running become the work the conversation carries and
    /// each is watched for its result notice. A job that already ended before the turn's last
    /// answer was in the turn's own context and is not picked back up a second time; one whose
    /// notice landed after the answer was written was never seen by the model, so it stays
    /// watched and is picked up straight away.
    private func noteAgentBackgroundAfterTurn(_ id: String) {
        guard let session = sessions.peek(id), let agent = session.agent else { return }
        if agent == AgentRecipes.ohMyPi {
            awaitAfterTurn(
                id, jobs: ompJobs(for: id),
                lastSaid: session.messages.last(where: { $0.role == .assistant })?.createdAt)
            mirrorAgentBackground(id)
        } else if agent == AgentRecipes.opencode {
            Task { [weak self] in await self?.noteOpencodeBackgroundAfterTurn(id) }
        }
    }

    /// Called on every pulse: reads the conversations that still carry background work or await a
    /// result notice, and acts only when one has changed. Oh My Pi is read from its transcript
    /// every pulse; opencode's message store is asked through its API a few seconds apart.
    private func pollAgentBackground() {
        let ids = Set(carriedWork.keys).union(awaitedAgentJobs.keys)
        let now = Date()
        for id in ids {
            guard let agent = sessions.peek(id)?.agent else { continue }
            if agent == AgentRecipes.ohMyPi {
                mirrorAgentBackground(id)
            } else if agent == AgentRecipes.opencode {
                if let last = opencodeLastPoll[id],
                    now.timeIntervalSince(last) < Self.opencodeBackgroundPoll
                {
                    continue
                }
                opencodeLastPoll[id] = now
                Task { [weak self] in await self?.refreshOpencodeBackground(id) }
            }
        }
    }

    private func setBackgroundWork(_ id: String, _ carried: BackgroundWork?) {
        guard carriedWork[id] != carried else { return }
        if carried == nil, carriedWork[id] != nil {
            lastWorkEnd[sessions.peek(id)?.claudeSessionID ?? id] = Date()
        }
        carriedWork[id] = carried
        publish(id, .background(carried))
        guard carried == nil, work.spans[id]?.ending != nil else { return }
        work.workStopped(id, at: Date())
        scheduleSettleCheck(id)
    }

    /// Whether anything for the conversation is still going: a turn open or held, a prompt
    /// waiting to start one, background work the process carries, or a wait for quota that ends
    /// in another turn. A question or an approval is not work going on; it is waiting on someone.
    func isWorking(_ id: String) -> Bool {
        openTurns[id] != nil || inFlight.contains(id) || !(pendingPrompts[id]?.isEmpty ?? true)
            || (!pausedQueues.contains(id) && !(sharedQueues[id]?.isEmpty ?? true))
            || carriedWork[id] != nil || cooldowns[id].map { $0 > Date() } == true
            || sessions.peek(id)?.interruption?.pending?.picksUp == true
    }

    /// Whether a notice held since `moment` while its person was at a desk is still worth sending:
    /// nobody read the conversation since, it is not working again (its next ending will speak for
    /// itself), and a question is still the last thing it said.
    func stillNews(_ id: String, kind: NoticePush.Kind, since moment: Date) -> Bool {
        if let readAt = marks.entries[id]?.readAt, readAt >= SessionMarks.wholeSeconds(moment) {
            return false
        }
        if isWorking(id) { return false }
        guard kind == .question else { return true }
        guard let ending = lastEndings[id]?.ending else { return false }
        return ending == .question || ending == .approval
    }

    /// What a wait held for settled work is told about this conversation right now. A turn closed
    /// outside any stretch — a scheduled run that said nothing new, one adopted from a CLI that
    /// outlived a restart — is not answered with an older stretch's ending: the wait then reads
    /// that turn's own.
    func settleReading(_ id: String, now: Date = Date()) -> SettleReading {
        let reading = work.reading(id, working: isWorking(id), now: now)
        guard case .settled(let done?) = reading, let last = lastEndings[id],
            last.endedAt > done.endedAt
        else { return reading }
        return .settled(nil)
    }

    /// Looks again once the grace has run from the moment the work went quiet. A newer check
    /// replaces an older one, and one that finds the work going again does nothing: whatever stops
    /// that work schedules the next.
    private func scheduleSettleCheck(_ id: String) {
        guard let due = work.due(id) else { return }
        let generation = (settleChecks[id] ?? 0) + 1
        settleChecks[id] = generation
        let delay = max(0, due.timeIntervalSinceNow) + 0.05
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.settleCheck(id, generation: generation)
        }
    }

    private func settleCheck(_ id: String, generation: Int) {
        guard settleChecks[id] == generation else { return }
        settle(id, now: Date())
    }

    /// Closes a stretch of work that is over and pushes it to the devices that wait for that
    /// rather than for every turn: how long the whole stretch took, every tool it ran, and the
    /// last turn's own words.
    private func settle(_ id: String, now: Date) {
        guard let (done, ending) = work.settle(id, working: isWorking(id), now: now) else { return }
        settleChecks[id] = nil
        if ending.notice.kind == .done, answeredAnotherChat(id) { return }
        toCard {
            await $0.workSettled(sessionID: id, failed: done.failed, length: done.length, now: now)
        }
        var notice = ending.notice
        notice.notice["seconds"] = max(0, Int(done.length.rounded()))
        notice.notice["tools"] = done.tools
        let index = self.index
        let messages = sessions.peek(id)?.messages ?? []
        let began = done.endedAt.addingTimeInterval(-done.length)
        Task {
            let goal = await index?.goal(for: ending.claudeID)
            await devicePusher.pushTurnEnd(
                sessionID: id, title: done.title, toolCount: done.tools, failed: done.failed,
                duration: done.length, goal: goal, notice: notice, occasion: .workSettled,
                work: FinishedWork(title: done.title, messages: messages, since: began))
        }
    }

    /// Settles whatever went quiet without telling anything: a queue somebody emptied, a check
    /// lost with a sleeping task. Run with the reaper.
    private func settleQuietWork(now: Date) {
        for id in work.waiting { settle(id, now: now) }
    }

    /// Ends turns whose process has stopped speaking, so a wedge cannot hold a row live forever.
    ///
    /// Only three things close a turn otherwise: the CLI's own `result`, the process exiting, and
    /// somebody pressing stop. A CLI that is alive and silent satisfies none of them, and an open
    /// turn is load-bearing twice over — the session reports itself running, and the reaper skips
    /// the conversation entirely, because a process with a turn on it is not idle by definition.
    /// One wedged launch therefore leaves a row live and a whole CLI resident until the bridge is
    /// restarted, which is exactly the shape of hang this exists to end.
    ///
    /// Silence is measured from the last line the process wrote *or* the last prompt written to
    /// it, so a turn's clock starts when the turn does. A process that has never spoken at all is
    /// held to a much shorter limit: it has not begun the turn, so there is no long tool call to
    /// be patient about.
    private func endWedgedTurns(now: Date = Date()) async {
        for id in Array(openTurns.keys) {
            guard let process = processes[id], await process.isRunning else { continue }
            let limit = await process.hasSpoken ? turnSilenceTTL : launchTimeout
            guard await process.quietFor(limit, now: now) else { continue }
            guard openTurns[id] != nil, processes[id] === process else { continue }
            publish(id, .error("Claude stopped responding; the turn was ended."))
            closeTurn(id, fallback: "⚠️ Claude stopped responding — the turn was ended.")
            dropProcess(id)
        }
    }

    /// Ends idle processes that have outlived their keep. A process with background work still
    /// running is not idle whatever its stdin has heard lately.
    ///
    /// Every reading here is taken across an await, and a turn can open on a process between the
    /// reading and the decision — so the decision is checked again on the same actor step it is
    /// carried out, and a process a turn has since claimed is left exactly where it is.
    func reapIdleProcesses(now: Date = Date()) async {
        shelveIdleConversations()
        settleQuietWork(now: now)
        await reapIdleAgents(now: now)
        await endWedgedTurns(now: now)
        var idle: [(id: String, process: ClaudeProcess, lastActivityAt: Date)] = []
        for (id, process) in processes where openTurns[id] == nil {
            guard await process.isRunning else {
                if processes[id] === process, openTurns[id] == nil {
                    processes[id] = nil
                    setBackgroundWork(id, nil)
                }
                continue
            }
            await endStalledShells(id, on: process, now: now)
            if await process.retireVanishedShellTasks(now: now) {
                noteBackgroundWork(id, from: process, await process.backgroundWork)
            }
            guard await process.liveTasks.isEmpty else { continue }
            idle.append((id, process, await process.lastActivityAt))
        }
        idle.sort { $0.lastActivityAt < $1.lastActivityAt }
        for (index, entry) in idle.enumerated() {
            let overKeep = now.timeIntervalSince(entry.lastActivityAt) > processTTL
            let overPool = idle.count - index > processPool
            guard overKeep || overPool else { continue }
            guard openTurns[entry.id] == nil, processes[entry.id] === entry.process else { continue }
            processes[entry.id] = nil
            await entry.process.close()
        }
    }

    /// Reads the process's shells against the machine, ends the ones found stuck, and says so
    /// in the chat — the row settles, the CLI is free to be reaped, and the person learns what
    /// was ended and why rather than watching a badge vanish.
    private func endStalledShells(_ id: String, on process: ClaudeProcess, now: Date) async {
        let stalled = await process.assessStalls(now: now, window: max(stallWindow, 1))
        if stallWindow > 0, !stalled.isEmpty {
            var ended: [ClaudeProcess.StalledShell] = []
            for shell in stalled where await process.end([shell], reason: Self.stallReason(shell)) > 0 {
                ended.append(shell)
            }
            if !ended.isEmpty { note(id, Self.stallNotice(ended)) }
        }
        noteBackgroundWork(id, from: process, await process.backgroundWork)
    }

    /// Ends every piece of background work the conversation's process is carrying, at a person's
    /// request — a shell, an agent, a workflow alike, because the CLI ends its own work by name
    /// and only a task it will not answer for has to be hunted in the process table. Refused,
    /// with the reason, when there is nothing this can end: a turn is open and its stop is the
    /// other button, no process is resident, nothing is running, or the CLI would not end it.
    func stopBackgroundWork(_ id: String) async -> (ended: Int, refusal: String?) {
        guard openTurns[id] == nil else {
            return (0, "A turn is running — stop the turn instead.")
        }
        if sessions.peek(id)?.agent != nil { return await stopAgentBackground(id) }
        guard let process = processes[id], await process.isRunning else {
            if let phantom = letGoOfPhantomWork(id) { return (phantom, nil) }
            return (0, "Nothing is running for this chat on the bridge.")
        }
        guard await process.backgroundWork != nil else {
            return (0, "Nothing is running in the background.")
        }
        let stopped = await process.stopAllTasks(reason: Self.stopReason)
        noteBackgroundWork(id, from: process, await process.backgroundWork)
        guard !stopped.isEmpty else {
            return (0, "Claude did not answer the stop; this chat's background work is still running.")
        }
        note(id, Self.stopNotice(stopped))
        return (stopped.count, nil)
    }

    /// Ends the jobs a hosted agent left running between turns. Such an agent has no word for
    /// ending one from outside, and its jobs live in its own process, so the process goes and
    /// everything it started with it; the next message starts a fresh one on the same
    /// conversation, and its model is told that the work was stopped rather than lost. An agent
    /// whose record cannot be read is taken at what the chat last said it carries.
    private func stopAgentBackground(_ id: String) async -> (ended: Int, refusal: String?) {
        let jobs = await agentJobs(for: id)?.filter(\.isLive) ?? carriedJobs(id)
        guard openTurns[id] == nil, !inFlight.contains(id) else {
            return (0, "A turn is running — stop the turn instead.")
        }
        guard !jobs.isEmpty, let connection = agentConnections[id] else {
            if let phantom = letGoOfPhantomWork(id) { return (phantom, nil) }
            return (0, "Nothing is running in the background.")
        }
        let now = Date()
        let stopped = jobs.map { job in
            ClaudeProcess.StoppedTask(
                taskID: job.id, description: job.label, kind: nil,
                ranFor: job.startedAt.map { now.timeIntervalSince($0) } ?? 0)
        }
        _ = letGoOfAgent(id)
        await connection.uproot()
        reliefBriefs[id] = AgentBackgroundWords.stoppedBrief(for: jobs)
        note(id, Self.stopNotice(stopped))
        return (stopped.count, nil)
    }

    /// A hosted agent's background jobs as they stand now, whichever record the agent keeps. Nil
    /// when that record could not be read, which is not the same as no jobs.
    private func agentJobs(for id: String) async -> [AgentBackgroundJob]? {
        switch sessions.peek(id)?.agent {
        case AgentRecipes.ohMyPi: return ompJobs(for: id)
        case AgentRecipes.opencode: return await opencodeJobs(for: id)
        default: return []
        }
    }

    /// What a conversation was last said to carry, as the one job there are words for.
    private func carriedJobs(_ id: String) -> [AgentBackgroundJob] {
        carriedWork[id].map { [AgentBackgroundJob(id: "left running", label: $0.task, startedAt: $0.since)] } ?? []
    }

    /// Takes work off a conversation that nothing is running any more, answering how much it said
    /// it carried. Whatever left it there, a stop that was pressed never leaves the chat looking
    /// busy.
    private func letGoOfPhantomWork(_ id: String) -> Int? {
        awaitedAgentJobs[id] = nil
        guard let carried = carriedWork[id] else { return nil }
        setBackgroundWork(id, nil)
        return carried.tasks
    }

    /// A line of the bridge's own in the conversation, in the voice the wedged-turn notice
    /// already uses. The person reads it in the chat; the model does not — what the model reads
    /// is written into the task's output file, which is where the harness sends it.
    private func note(_ id: String, _ text: String) {
        guard sessions.contains(id) else { return }
        let message = Message(
            id: UUID().uuidString, role: .assistant, parts: [.text(text)], createdAt: Date())
        sessions[id]?.messages.append(message)
        sessions.edit(id) { $0.updatedAt = Date() }
        broadcaster(for: id).send(.messageUpserted(message))
        persist()
    }

    static func stallReason(_ shell: ClaudeProcess.StalledShell) -> String {
        switch shell.cause {
        case .silent:
            return "[\(ServerIdentity.program)] Ended this command: it ran \(Self.clock(shell.ranFor)) — past the "
                + "\(Self.clock(shell.budget)) it was given — and spent no CPU time and wrote no output "
                + "for \(Self.clock(shell.silentFor)), so it was blocked (most often on stdin, when a "
                + "command that reads input is run with no file). Do not run it again as it was; if "
                + "it must not read input, add `< /dev/null`."
        case .chasesItself(let pattern):
            return "[\(ServerIdentity.program)] Ended this command after \(Self.clock(shell.ranFor)): it waits "
                + "on `pgrep -f '\(pattern)'`, and the only processes that pattern matches are this "
                + "command's own shell, whose command line carries the pattern, so the wait could "
                + "never end. Do not run it again as it was: write the pattern so it cannot match its "
                + "own text (`pgrep -f '\(SelfChase.bracketed(pattern))'`), or wait on the PID you "
                + "started (`tail --pid=\"$pid\" -f /dev/null`)."
        }
    }

    static let stopReason =
        "[\(ServerIdentity.program)] Ended this command: a person stopped the chat's background work from the app."

    static func stallNotice(_ shells: [ClaudeProcess.StalledShell]) -> String {
        let lines = shells.map { shell -> String in
            let name = shell.description ?? shell.command
            switch shell.cause {
            case .silent:
                return "⏹ Ended a stuck shell after \(Self.clock(shell.ranFor)) — no output and no CPU time "
                    + "for \(Self.clock(shell.silentFor)) past its \(Self.clock(shell.budget)) budget: "
                    + "`\(Self.oneLine(name))`"
            case .chasesItself:
                return "⏹ Ended a wait that could never finish after \(Self.clock(shell.ranFor)) — its "
                    + "`pgrep -f` only ever found its own shell: `\(Self.oneLine(name))`"
            }
        }
        return lines.joined(separator: "\n")
    }

    static func stopNotice(_ tasks: [ClaudeProcess.StoppedTask]) -> String {
        let lines = tasks.map { task -> String in
            let name = task.description.map { "`\(Self.oneLine($0))`" } ?? "a background task"
            return "⏹ Stopped background work after \(Self.clock(task.ranFor)): \(name)"
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        let first = text.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init) ?? text
        return first.count > 120 ? String(first.prefix(117)) + "…" : first
    }

    /// `2m`, `1h 19m`, `3d 2h` — the coarse clock a person reads a duration at.
    static func clock(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        let days = hours / 24
        return hours % 24 == 0 ? "\(days)d" : "\(days)d \(hours % 24)h"
    }

    /// How many conversations have a live process right now.
    func liveProcessCount() async -> Int {
        var count = 0
        for (_, process) in processes where await process.isRunning { count += 1 }
        return count
    }

    func startReaper() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.reapIdleProcesses()
            }
        }
    }

    /// How long a conversation's messages stay in memory after the last time anything asked for
    /// them.
    static let shelfIdle: Duration = .seconds(600)

    /// Puts back on the shelf the messages of every conversation nothing has asked for lately and
    /// nothing is working in, once the copy on disk is the one held here, and hands what that
    /// freed back to the system.
    func shelveIdleConversations(idle: Duration = SessionStore.shelfIdle) {
        var shelvedAny = false
        for id in sessions.idle(for: idle) where !isHoldingConversation(id) {
            guard let session = sessions.peek(id), !Self.staysInMemory(session),
                writer.release(id, holding: session.messages)
            else { continue }
            sessions.shelve(id)
            shelvedAny = true
        }
        if shelvedAny { MemoryRelief.returnFreedPages() }
    }

    /// A conversation with an ACP agent is never shelved. Its only transcript is this store, so
    /// every search and every work ledger reads all of them, and they are few and small beside
    /// the Claude Code conversations, whose own transcripts answer those questions.
    private static func staysInMemory(_ session: Session) -> Bool { session.agent != nil }

    /// Something is working in the conversation or about to: a turn, a process, an agent, a
    /// rewind, a title being written, prompts waiting.
    private func isHoldingConversation(_ id: String) -> Bool {
        holdsMessages(id) || openTurns[id] != nil || processes[id] != nil
            || agentConnections[id] != nil || titlingInFlight.contains(id)
            || pendingPrompts[id]?.isEmpty == false || sharedQueues[id]?.isEmpty == false
    }

    /// Every process, ended gently. The way out at shutdown: a bridge that leaves its children
    /// behind leaves conversations nothing can reach.
    func shutdownProcesses() async {
        let running = processes
        processes = [:]
        for (_, process) in running { await process.close() }
        let agents = agentConnections
        agentConnections = [:]
        for (_, connection) in agents { await connection.close() }
    }

    /// Forgets every process without ending one. What ends them next is not a turn finishing, so
    /// none may be closed as finished by its process going: the journal keeps each open turn for
    /// the next start to call interrupted.
    func letGoOfProcesses() {
        processes = [:]
        agentConnections = [:]
    }

    private var pulses: UInt64 = 0

    /// Answered by crossing the actor, which is the whole of what it says: the store is running.
    /// It counts in the actor's own state because an optimized build drops the crossing to a
    /// method that touches none, and then a store that never runs again still answers.
    @discardableResult
    func pulse() -> UInt64 {
        pulses &+= 1
        pollAgentBackground()
        return pulses
    }

    /// Takes the actor and never gives it back (``Rehearsal``). Never inlined, so the stacks the
    /// watchdog saves name it in an optimized build too.
    @inline(never)
    func holdForGood() {
        while true { Thread.sleep(forTimeInterval: 3600) }
    }

    /// What the model is told at the head of its next message, by conversation, after the server
    /// ended that conversation's work.
    private var reliefBriefs: [String: String] = [:]

    /// The server, or the kernel at the work's limit, ended a conversation's processes to keep the
    /// machine answering. A turn that was open is set aside as it closes (``finishTurn``), which
    /// may be before this is heard; work the conversation was only carrying is set aside here. One
    /// that had nothing under way is told what was ended, and its model at its next message.
    func workEnded(_ event: ReliefEvent) async {
        guard event.kind == "ended" || event.kind == "out-of-memory", let label = event.label,
            let id = sessions.contains(label) ? label : sessions.ids.first(where: { WorkGroups.leafName($0) == label })
        else { return }
        let slack = event.at.addingTimeInterval(-Self.endingSlack)
        let carried = carriedWork[id] != nil
            || (lastWorkEnd[sessions.peek(id)?.claudeSessionID ?? id] ?? .distantPast) >= slack
        for _ in 0..<25 where openTurns[id] != nil {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard (sessions.peek(id)?.interruption?.detectedAt ?? .distantPast) < slack || !isPending(id) else { return }
        ReliefMarks.shared.unmark(label)
        guard carried, openTurns[id] == nil, stoppedAt[id] == nil, let session = sessions[id],
            let asked = session.messages.last(where: \.isPrompt)
        else {
            reliefBriefs[id] = Warden.brief(event)
            note(id, Warden.notice(event, .nothingLost))
            return
        }
        setAside(
            id,
            CutTurn(turnID: UUID().uuidString, prompt: Self.plainText(asked), startedAt: asked.createdAt),
            for: event)
    }

    /// How long word of an ending may take to get here: the kernel's own endings are only seen on
    /// the next look at the groups.
    private static let endingSlack: TimeInterval = 5

    /// What is known of a turn whose processes were ended under it.
    private struct CutTurn {
        var turnID: String
        var prompt: String
        var startedAt: Date
    }

    /// Whether the conversation was ended to free memory and nobody has gone on with it yet.
    func isPending(_ id: String) -> Bool { sessions.peek(id)?.interruption?.pending != nil }

    /// Files a conversation whose work was ended to free memory as one that goes on by itself
    /// (``runPickUps``). One that was ended every time it went on is pinned and left to the person
    /// instead, who is told.
    private func setAside(_ id: String, _ turn: CutTurn, for event: ReliefEvent) {
        guard var session = sessions[id] else { return }
        let now = Date()
        let endings =
            (session.memoryEndings ?? []).filter { now.timeIntervalSince($0) < PickUpJudge.remembered } + [now]
        let picksUp = picksUpPending && endings.count <= PickUpJudge.attempts
        let interruption = Interruption(
            turnID: turn.turnID, prompt: turn.prompt, startedAt: turn.startedAt, detectedAt: now,
            claudeSessionID: session.claudeSessionID, progress: TurnRecovery.progress(in: session.messages),
            queued: (pendingPrompts[id] ?? []).map(\.displayPrompt), resumedAt: nil, cause: PendingWork.memory,
            bytes: event.bytes, picksUp: picksUp, brief: Warden.brief(event))
        session.interruption = interruption
        session.memoryEndings = endings
        session.updatedAt = now
        sessions[id] = session
        pendingPrompts[id] = nil
        inFlight.remove(id)
        clearJournal(id)
        persist()
        note(id, Warden.notice(event, picksUp ? .picksUp : .waits))
        let caster = broadcaster(for: id)
        caster.send(.interrupted(interruption))
        caster.send(.status("idle"))
        guard !picksUp else { return }
        applyMarks(id, MarkChange(pinned: true), updatedAt: nil)
        tellInterrupted(id, interruption, session: session)
    }

    /// The conversations waiting for memory that the server goes on with by itself.
    func waitingForMemory(now: Date = Date()) -> [WaitingWork] {
        order.compactMap { id in
            guard let session = sessions.peek(id), let pending = session.interruption?.pending, pending.picksUp,
                !inFlight.contains(id)
            else { return nil }
            return WaitingWork(
                id: id, waited: now.timeIntervalSince(pending.since), bytes: pending.bytes ?? 0,
                endings: session.memoryEndings?.count ?? 1)
        }
    }

    /// Goes on with a conversation that waited for memory, unless somebody already carried it on in a
    /// terminal, where two of it would write to one transcript.
    func pickUp(_ id: String) async {
        guard let interruption = sessions.peek(id)?.interruption, interruption.pending?.picksUp == true else { return }
        if let claudeID = interruption.claudeSessionID, let path = await index?.path(for: claudeID),
            let asked = TranscriptParser.messages(at: URL(fileURLWithPath: path)).last(where: \.isPrompt),
            asked.createdAt > interruption.detectedAt
        {
            dismissInterruption(id)
            return
        }
        guard isPending(id) else { return }
        resumeInterrupted(id)
    }

    /// The person speaks in a conversation that was waiting for memory: it is theirs again, and its
    /// model hears of the ending ahead of their words.
    private func takeOver(_ id: String) {
        guard let session = sessions.peek(id) else { return }
        if session.memoryEndings != nil { sessions.edit(id) { $0.memoryEndings = nil } }
        guard let interruption = session.interruption, interruption.pending != nil else { return }
        reliefBriefs[id] = ResumeBrief.takenOver(interruption)
        sessions.edit(id) { $0.interruption = nil }
        persist()
        broadcaster(for: id).send(.interrupted(nil))
    }

    /// `prompt` with what the server owes the model about this conversation ahead of it, once.
    private func briefed(_ id: String, _ prompt: String) -> String {
        guard let brief = reliefBriefs.removeValue(forKey: id) else { return prompt }
        return "\(brief)\n\n\(prompt)"
    }

    private func dropProcess(_ id: String) {
        guard let process = processes.removeValue(forKey: id) else { return }
        setBackgroundWork(id, nil)
        Task { await process.close() }
    }

    private func retainRunnerTurn(_ claudeSessionID: String) {
        runnerTurnClaudeIDs[claudeSessionID, default: 0] += 1
    }

    private func releaseRunnerTurn(_ claudeSessionID: String) {
        guard let count = runnerTurnClaudeIDs[claudeSessionID] else { return }
        if count <= 1 {
            runnerTurnClaudeIDs[claudeSessionID] = nil
        } else {
            runnerTurnClaudeIDs[claudeSessionID] = count - 1
        }
    }

    /// Writes uploaded attachments to disk and appends their paths to the
    /// prompt so headless Claude reads them with the Read tool (which renders
    /// images natively — real vision input without touching the CLI's input
    /// format). The stored user message keeps the clean original text plus a
    /// file part per attachment, so a client can render what it sent — and can
    /// still render it after a reload, on another device, from the bytes the
    /// bridge kept. Only the runner sees the augmented prompt.
    private func storeAttachments(
        for request: SendRequest, sessionID: String
    ) -> (prompt: String, files: [FileRef]) {
        let files = keepAttachments(request.attachments ?? [], sessionID: sessionID).map(\.file)
        return (Self.prompt(request.text, files: files), files)
    }

    /// An attachment the bridge wrote to disk, and how many bytes it holds.
    private struct StoredAttachment {
        let file: FileRef
        let size: Int
    }

    /// Writes uploaded attachments under the session's attachments directory. A file somebody
    /// queued is protected from pruning for as long as its item waits.
    private func keepAttachments(
        _ attachments: [SendAttachment], sessionID: String
    ) -> [StoredAttachment] {
        guard !attachments.isEmpty else { return [] }
        let session = Self.safeFileComponent(sessionID)
        let dir = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var stored: [StoredAttachment] = []
        for attachment in attachments {
            let name = "\(UUID().uuidString.prefix(8))-\(Self.attachmentName(attachment))"
            let url = dir.appendingPathComponent(name)
            guard let size = keep(attachment, at: url) else { continue }
            stored.append(
                StoredAttachment(
                    file: FileRef(
                        path: url.path, mime: attachment.mime,
                        filename: attachment.filename ?? name,
                        url: "/attachments/\(session)/\(name)"),
                    size: size))
        }
        let waiting = Set((sharedQueues[sessionID] ?? []).flatMap { $0.files.map(\.path) })
        Self.pruneAttachments(in: dir, keeping: waiting.union(stored.map(\.file.path)))
        return stored
    }

    /// Puts one attachment at `url`, out of the message or off the shelf it was sent to, and says how
    /// many bytes it holds.
    private func keep(_ attachment: SendAttachment, at url: URL) -> Int? {
        if let upload = attachment.upload {
            return uploads?.take(upload, to: url, words: attachment.words)?.size
        }
        guard let data = Data(base64Encoded: attachment.dataBase64), !data.isEmpty,
            (try? data.write(to: url)) != nil
        else { return nil }
        return data.count
    }

    /// The large files of every conversation, and the ones among them a queued message still waits
    /// to send, which nothing may take away.
    func pruneSentClips(now: Date = Date()) {
        let root = storeURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true)
        let waiting = Set(sharedQueues.values.flatMap { $0.flatMap { $0.files.map(\.path) } })
        Task.detached(priority: .background) { SentClipKeep(root: root).prune(now: now, keeping: waiting) }
    }

    /// The prompt the CLI is handed: the words, then where each attached file is so the Read tool
    /// can open it. A video comes as the pictures it was read into.
    private static func prompt(_ text: String, files: [FileRef]) -> String {
        guard !files.isEmpty else { return text }
        let references = files.map { file -> String in
            if UploadShelf.isVideo(file.mime, name: file.path) { return ClipReading.attached(file.path).note }
            let kind = file.mime.hasPrefix("image/") ? "image" : "file"
            return "Attached \(kind) (use the Read tool to view it): \(file.path)"
        }
        return text + "\n\n" + references.joined(separator: "\n")
    }

    /// Absolute path of a stored attachment, or nil if the name escapes the
    /// session's own directory — the only paths this bridge will hand back.
    nonisolated func attachmentURL(session: String, name: String) -> URL? {
        let root = storeURL.deletingLastPathComponent()
            .appendingPathComponent("attachments", isDirectory: true)
            .resolvingSymlinksInPath()
        let file = root
            .appendingPathComponent(Self.safeFileComponent(session), isDirectory: true)
            .appendingPathComponent(Self.safeFileComponent(name))
            .resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        return file
    }

    private static func attachmentName(_ attachment: SendAttachment) -> String {
        if let filename = attachment.filename {
            let base = safeFileComponent((filename as NSString).lastPathComponent)
            if !base.isEmpty { return String(base.suffix(64)) }
        }
        let ext = extensionForMime[attachment.mime] ?? "bin"
        return "attachment.\(ext)"
    }

    private static let extensionForMime: [String: String] = [
        "image/jpeg": "jpg", "image/png": "png", "image/heic": "heic", "image/gif": "gif",
        "image/webp": "webp", "application/pdf": "pdf", "text/plain": "txt",
        "video/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm",
    ]

    static func safeFileComponent(_ raw: String) -> String {
        String(
            raw.map {
                $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_"
            })
    }

    /// Keeps a session's attachment directory bounded: oldest files beyond the
    /// cap are deleted (they were only needed for the turn that referenced them).
    private static func pruneAttachments(in dir: URL, cap: Int = 32, keeping: Set<String> = []) {
        guard
            let everything = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let files = everything.filter { !ClipReading.isFolder($0) }
        guard files.count > cap else { return }
        let dated = files.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast)
        }
        let expendable = dated.filter { !keeping.contains($0.0.path) }
        for (url, _) in expendable.sorted(by: { $0.1 < $1.1 }).prefix(files.count - cap) {
            SentClipKeep.remove(url)
        }
    }

    /// Every message of the in-flight turn so far, in stream order and under the ids the event
    /// stream uses: each assistant chunk and each compaction seam between them. A fetch mid-turn
    /// sees the whole turn, deltas still land on the chunk they address, and a client that missed
    /// a compaction finishing on the stream finds its seam in the next read instead of holding
    /// "compacting" until the turn ends.
    private var liveTurns: [String: [Message]] = [:]
    /// Turns already settled by ``finishTurn``. Mirroring runs in a detached task, so the final
    /// `messageUpserted` can arrive after the turn was persisted — without this it would re-open a
    /// live turn nothing will ever close, and every later fetch would serve the last assistant
    /// message twice.
    private var settledTurnMessageIDs: [String: String] = [:]

    /// Sessions whose open turn is a scheduled run allowed to stay quiet.
    private var quietTurns: Set<String> = []

    /// The words a quiet run is told to answer with when nothing changed, and the line the
    /// conversation keeps in their place.
    static let nothingNewWord = "NOTHING NEW"
    static let nothingNewLine = "Nothing new since the last check."

    static func saysNothingNew(_ answer: String) -> Bool {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!*_`\"'"))
        return trimmed.count <= nothingNewWord.count + 12
            && trimmed.uppercased().hasPrefix(nothingNewWord)
    }

    /// A scheduled run that had nothing to say: its answer becomes one plain line, the
    /// conversation is marked read on this machine's clock, and nothing is pushed.
    private func settleQuietly(_ id: String, messages: [Message]) {
        guard var session = sessions[id],
            let last = messages.last(where: { $0.role == .assistant }),
            let index = session.messages.firstIndex(where: { $0.id == last.id })
        else { return }
        let quietMessage = Message(
            id: last.id, role: .assistant, parts: [.text(Self.nothingNewLine)],
            createdAt: last.createdAt)
        session.messages[index] = quietMessage
        sessions[id] = session
        persist()
        publish(id, .messageUpserted(quietMessage))
        let now = Date()
        _ = applyMarks(id, MarkChange(read: .seen, at: now), updatedAt: session.updatedAt, now: now)
    }

    /// Sends a scheduled run's prompt. The words the person wrote are what the conversation
    /// keeps; a note to the model — stay quiet when nothing changed — rides only in what the
    /// agent is handed, the way attachment paths do.
    func sendScheduled(_ id: String, text: String, model: String?, effort: String?, quiet: Bool)
        -> SendOutcome
    {
        guard sessions.contains(id) else { return .unknownSession }
        autoContinues[id] = 0
        takeOver(id)
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        let runner = quiet ? text + Self.quietNote : text
        if quiet { quietTurns.insert(id) }
        return accept(id, display: text, runnerPrompt: runner, files: [], model: model, effort: effort)
    }

    static let quietNote = """


        (This message was sent by a schedule. If nothing worth telling has changed since your last \
        answer in this conversation, reply with exactly NOTHING NEW and nothing else.)
        """

    /// Makes a conversation for a schedule, titled by it and marked as its own — and, for a watch
    /// an expert keeps, as that expert's, so its runs start with the expert's brief.
    func createScheduled(
        title: String, directory: String?, model: String?, effort: String?, scheduleID: String,
        expertID: String? = nil
    ) -> Session {
        var session = create(
            CreateRequest(title: title, directory: directory, model: model, effort: effort))
        session.scheduleID = scheduleID
        session.expertID = expertID
        session.customTitle = true
        sessions[session.id] = session
        persistNow()
        return session
    }

    // MARK: - Expert tasks

    func attach(briefs: @escaping @Sendable (String, String) async -> String?) {
        briefProvider = briefs
    }

    private var peerTools: (@Sendable (String) async -> PeersMCP.Launch?)?
    private var peerSent: (@Sendable (String) async -> Void)?
    private var peerCarry: (@Sendable (String) async -> String?)?
    private var peerStopped: (@Sendable (String) async -> Void)?
    private var peerGone: (@Sendable (String) async -> Void)?
    private var peerMachine = "this machine"

    /// How a conversation's agent is handed the peer tools, and who hears that the person sent.
    func attach(
        peerTools: @escaping @Sendable (String) async -> PeersMCP.Launch?, machine: String,
        sent: @escaping @Sendable (String) async -> Void,
        carry: @escaping @Sendable (String) async -> String?,
        stopped: @escaping @Sendable (String) async -> Void,
        gone: @escaping @Sendable (String) async -> Void,
        speak: (@Sendable (String, String, GuestPrompt) async -> Void)? = nil,
        hush: (@Sendable (String, String) async -> Void)? = nil
    ) {
        guestSpeak = speak
        guestHush = hush
        peerCarry = carry
        peerStopped = stopped
        peerGone = gone
        self.peerTools = peerTools
        peerMachine = machine
        peerSent = sent
    }

    /// The peer tools for a conversation that leads peers; nil for one that never named any, so
    /// it carries nothing it does not use.
    private func peerToolLaunch(_ id: String) async -> PeersMCP.Launch? {
        let offers = PeersMCP.Offer.of(sessions.peek(id)?.peers ?? [])
        guard !offers.isEmpty, let peerTools else { return nil }
        var launch = await peerTools(id)
        launch?.offers = offers
        return launch
    }

    /// The prompt with the peer results no turn has been handed yet set before it, for a
    /// conversation that leads peers.
    private func withPeerResults(_ id: String, _ prompt: String) async -> String {
        let prompt = withFloor(id, prompt)
        guard sessions.peek(id)?.peers?.isEmpty == false, let peerCarry, let results = await peerCarry(id) else {
            return prompt
        }
        return "\(results)\n\n\(prompt)"
    }

    /// Who has the floor while it is not the conversation's own model: the guest, what it has said
    /// so far, and who speaks after it.
    private struct OpenFloor {
        var speaker: Speaker
        var startedAt: Date
        var waiting: [String]
        var words: String
        /// The answer as it is drawn from the first moment, before the guest's own first message.
        var placeholder: String
        /// The guest's first message, which is drawn as the placeholder.
        var first: String?
        var conversation: String?
    }

    private var floors: [String: OpenFloor] = [:]
    /// How often the floor has passed between models since the person last spoke, in a conversation
    /// where they spoke to a guest. Absent anywhere else, where nobody hands anything over.
    private var handovers: [String: Int] = [:]
    /// The conversation each speaking guest's own conversation is heard in.
    private var guestIn: [String: String] = [:]
    private var guestSpeak: (@Sendable (String, String, GuestPrompt) async -> Void)?
    private var guestHush: (@Sendable (String, String) async -> Void)?

    /// The models a message is spoken to, by handle, in the order they were named.
    private func guestHandles(_ peers: [PeerEntry]) -> [String] {
        guard guestSpeak != nil else { return [] }
        var seen: Set<String> = []
        return peers.filter { $0.speaks == true && $0.chat == nil }.map { PeerRoster.handle($0.handle) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func guest(_ handle: String, in session: Session) -> Speaker? {
        guard let entry = session.peers?.first(where: { $0.handle == handle && $0.chat == nil }) else { return nil }
        return Speaker(
            handle: handle, name: entry.name, model: entry.model, level: entry.level,
            machine: entry.server.address == nil ? peerMachine : entry.server.name, server: entry.server.id,
            local: entry.local)
    }

    private static func guestHandles(in session: Session) -> [String] {
        (session.peers ?? []).filter { $0.chat == nil }.map(\.handle)
    }

    /// The prompt with what the conversation's own model has not heard set before it: the person's
    /// words to a guest and what the guest said. A command is left as it is, since it is read by its
    /// first letter, and the turn after it catches up instead.
    private func withFloor(_ id: String, _ prompt: String) -> String {
        guard !prompt.hasPrefix("/"), !prompt.contains("<\(Floor.tag) floor="), let session = sessions[id],
            session.messages.contains(where: Floor.isAside),
            let heard = Floor.unheard(
                by: nil, in: session.messages,
                own: ownHandle(session))
        else { return prompt }
        return Floor.caughtUp(heard) + "\n\n" + prompt
    }

    /// Puts the person's words to one or more guests in the conversation and gives the first of them
    /// the floor. The conversation's own model takes no turn.
    private func openFloor(
        _ id: String, to handles: [String], display: String, prompt: String, files: [FileRef]
    ) -> Bool {
        guard let session = sessions.peek(id) else { return false }
        let spokenTo = handles.compactMap { guest($0, in: session) }
        guard let first = spokenTo.first,
            recordUserMessage(id, display: display, files: files, addressed: spokenTo)
        else { return false }
        inFlight.insert(id)
        handovers[id] = 0
        giveFloor(id, to: first.handle, waiting: spokenTo.dropFirst().map(\.handle), words: prompt)
        return true
    }

    /// Gives a guest the floor. `words` are what it is to answer: the person's, or nothing when
    /// another model handed over and what it said is in the conversation.
    private func giveFloor(_ id: String, to handle: String, waiting: [String] = [], words: String, from: String? = nil) {
        guard let session = sessions[id], let speaker = guest(handle, in: session), let guestSpeak else {
            advanceQueue(id)
            return
        }
        let own = ownHandle(session)
        var before = session.messages
        if from == nil, let asked = before.lastIndex(where: \.isPrompt) { before.remove(at: asked) }
        let heard = Floor.unheard(by: handle, in: before, own: own)
        let mayChange = session.peers?.first { $0.handle == handle }.map { $0.role == .work && $0.server.address == nil }
        let ask = from.map { Floor.handover(from: $0, heard: nil, to: handle) } ?? words
        let opening = Floor.welcome(
            guest: handle, own: own, others: Self.guestHandles(in: session), chat: session.title, machine: peerMachine,
            folder: mayChange == true ? session.directory : nil, changes: mayChange == true,
            heard: Floor.brief(before, own: own))
        let continuing = from.map { Floor.handover(from: $0, heard: heard, to: handle) }
            ?? (heard.map { Floor.caughtUpGuest($0, handle: handle) + "\n\n" } ?? "") + words
        let placeholder = UUID().uuidString
        floors[id] = OpenFloor(
            speaker: speaker, startedAt: Date(), waiting: waiting, words: words, placeholder: placeholder)
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        toCard { await $0.noteTurn(sessionID: id, ultracode: false) }
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(
                    id: placeholder, role: .assistant, parts: [.text("")], createdAt: Date(), model: speaker.model,
                    speaker: speaker)))
        Task { await guestSpeak(id, handle, GuestPrompt(opening: opening + "\n\n" + ask, continuing: continuing)) }
    }

    /// The floor of a guest that was speaking when the bridge stopped, held for it again.
    func resumeFloor(_ id: String, handle: String) {
        guard floors[id] == nil, !inFlight.contains(id), let session = sessions[id], let speaker = guest(handle, in: session)
        else { return }
        inFlight.insert(id)
        handovers[id] = 0
        floors[id] = OpenFloor(
            speaker: speaker, startedAt: Date(), waiting: [], words: "", placeholder: UUID().uuidString)
        publish(id, .status("running"))
    }

    /// The guest's run has begun. One on this machine is heard as it writes, from the conversation it
    /// writes in; what it wrote before anybody listened is taken over in the same step.
    func guestSpeaks(_ id: String, handle: String, run: String, conversation: String?) {
        guard floors[id]?.speaker.handle == handle else { return }
        floors[id]?.speaker.run = run
        guard let conversation else { return }
        floors[id]?.conversation = conversation
        guestIn[conversation] = id
        for message in liveTurns[conversation] ?? [] { relayGuest(id, .messageUpserted(message)) }
    }

    /// One event of a guest's own conversation, told in the conversation it speaks in.
    private func relayGuest(_ id: String, _ event: BridgeEvent) {
        switch event {
        case .messageUpserted(let message):
            guard message.role == .assistant, let heard = asGuest(id, message) else { return }
            publish(id, .messageUpserted(heard))
        case .partTextDelta(let messageID, let delta):
            guard let name = guestMessageID(id, messageID) else { return }
            publish(id, .partTextDelta(messageID: name, delta: delta))
        case .toolUpserted(let messageID, let tool):
            guard let name = guestMessageID(id, messageID) else { return }
            publish(id, .toolUpserted(messageID: name, tool))
        default:
            return
        }
    }

    /// The name a guest's message has in the conversation: its first is the answer already drawn.
    private func guestMessageID(_ id: String, _ messageID: String) -> String? {
        guard let floor = floors[id] else { return nil }
        guard let first = floor.first else {
            floors[id]?.first = messageID
            return floor.placeholder
        }
        return first == messageID ? floor.placeholder : messageID
    }

    private func asGuest(_ id: String, _ message: Message) -> Message? {
        guard let name = guestMessageID(id, message.id), let speaker = floors[id]?.speaker else { return nil }
        var heard = message
        heard.id = name
        heard.speaker = speaker
        if heard.model == nil { heard.model = speaker.model }
        return heard
    }

    /// The answer a guest is giving, out of its whole conversation: everything it said after the last
    /// words put to it.
    private static func guestAnswer(in messages: [Message]) -> [Message] {
        let asked = messages.lastIndex { $0.isPrompt }
        return (asked.map { Array(messages[($0 + 1)...]) } ?? messages).filter { $0.role == .assistant }
    }

    /// What a guest on another machine has said so far.
    func guestSaid(_ id: String, handle: String, messages: [Message]) {
        guard floors[id]?.speaker.handle == handle else { return }
        for message in Self.guestAnswer(in: messages) {
            guard let heard = asGuest(id, message), liveTurns[id]?.first(where: { $0.id == heard.id }) != heard else { continue }
            publish(id, .messageUpserted(heard))
        }
    }

    /// A guest is done. What it said is kept as the conversation's, and the floor goes to whoever was
    /// also spoken to, to the model it put something to, or back to the person.
    func guestFinished(
        _ id: String, handle: String, messages: [Message], failure: String?, stopped: Bool, unlessGoneOn: Bool = false
    ) {
        guard let floor = floors[id], floor.speaker.handle == handle, !unlessGoneOn || stoppedTurns.contains(id) else { return }
        var said = Self.guestAnswer(in: messages).compactMap { asGuest(id, $0) }
        if said.isEmpty { said = (liveTurns[id] ?? []).filter { $0.speaker != nil } }
        floors[id] = nil
        if let conversation = floor.conversation { guestIn[conversation] = nil }
        let wasStopped = stoppedTurns.remove(id) != nil || stopped
        failedTurns.remove(id)
        liveTurns[id] = nil
        if said.isEmpty {
            said = [
                Message(
                    id: floor.placeholder, role: .assistant, parts: [.text("")], createdAt: floor.startedAt,
                    model: floor.speaker.model, speaker: floor.speaker)
            ]
        }
        if let failure { said[said.count - 1].error = failure }
        settledTurnMessageIDs[id] = said.last?.id
        guard var session = sessions[id] else {
            inFlight.remove(id)
            return
        }
        for message in said {
            if let index = session.messages.firstIndex(where: { $0.id == message.id }) {
                session.messages[index] = message
            } else {
                session.messages.append(message)
            }
        }
        session.updatedAt = Date()
        sessions[id] = session
        moveToFront(id)
        persist()
        for message in said { broadcaster(for: id).send(.messageUpserted(message)) }
        let answer = said.map(Self.plainText).joined(separator: "\n\n")
        if !wasStopped, let next = floor.waiting.first {
            giveFloor(id, to: next, waiting: Array(floor.waiting.dropFirst()), words: floor.words)
            return
        }
        if failure == nil, !wasStopped, let next = nextToSpeak(id, after: handle, answer: answer) {
            passFloor(id, from: floor.speaker, to: next)
            return
        }
        handovers[id] = nil
        tellOfEnding(
            id, session: session, messages: said, answer: answer, startedAt: floor.startedAt,
            settled: CardDetail.settled(ending: Self.ending(of: said), stopped: wasStopped, failed: failure != nil),
            failure: failure, quiet: false)
        advanceQueue(id)
    }

    /// Who an answer hands the floor to: nil for nobody, for a person's message already waiting,
    /// which goes first, and once the models have had their turns.
    private func nextToSpeak(_ id: String, after handle: String?, answer: String) -> String? {
        guard let passed = handovers[id], passed < Floor.handoverLimit, let session = sessions.peek(id),
            pendingPrompts[id]?.isEmpty ?? true, sharedQueues[id]?.isEmpty ?? true
        else { return nil }
        let own = ownHandle(session)
        return Floor.handedTo(answer, among: ([own] + Self.guestHandles(in: session)).filter { $0 != (handle ?? own) })
    }

    /// Marks where the floor passed and gives it to `handle`, a guest's or the conversation's own.
    private func passFloor(_ id: String, from speaker: Speaker, to handle: String) {
        guard let session = sessions[id] else { return }
        handovers[id, default: 0] += 1
        let message = Message(
            id: UUID().uuidString, role: .user, parts: [.text("\(speaker.name) answered")], createdAt: Date(),
            notice: Notice(work: .agent, outcome: .completed, title: speaker.name), speaker: speaker)
        sessions[id]?.messages.append(message)
        broadcaster(for: id).send(.messageUpserted(message))
        persist()
        let own = ownHandle(session)
        guard handle == own else {
            giveFloor(id, to: handle, words: "", from: speaker.handle)
            return
        }
        let prompt = Floor.handover(
            from: speaker.handle, heard: Floor.unheard(by: nil, in: session.messages, own: own), to: own)
        startTurn(
            id,
            QueuedPrompt(
                prompt: prompt, displayPrompt: "\(speaker.name) answered", model: nil, effort: nil, fromHarness: true))
    }

    /// The conversation's own model as one who hands the floor over.
    private func ownSpeaker(_ session: Session) -> Speaker {
        let handle = ownHandle(session)
        return Speaker(
            handle: handle, name: handle.capitalized, model: ownModel(session), machine: peerMachine, server: "")
    }

    private func ownModel(_ session: Session) -> String {
        session.model.isEmpty ? defaults.model() : session.model
    }

    private func ownHandle(_ session: Session) -> String {
        Floor.ownHandle(model: ownModel(session), guests: Self.guestHandles(in: session))
    }

    private func withPeerTools(_ launch: ClaudeLaunch, for id: String) async -> ClaudeLaunch {
        var withTools = launch
        withTools.peerTools = await peerToolLaunch(id)
        return withTools
    }

    /// Keeps the peers a message names on the conversation and writes the roster after the
    /// person's words. A conversation is never on its own roster.
    private func adoptPeers(_ id: String, _ peers: [PeerEntry], text: String) -> String {
        guard let session = sessions.peek(id) else { return text }
        let roster = PeerRoster.named(peers, in: keepRoster(id, peers))
        guard !roster.isEmpty else { return text }
        var folders: [String: String] = [:]
        for entry in PeerRoster.expanded(roster) where entry.server.address == nil {
            folders[entry.handle] = entry.chat.map { sessions.peek($0.sessionID)?.directory } ?? session.directory
        }
        let block = PeerRoster.block(
            lead: PeerDesk.modelWords(session.model), machine: peerMachine, entries: roster, folders: folders)
        return text + "\n\n" + block
    }

    /// Keeps the models and chats a message names on the conversation, and answers all it has.
    @discardableResult
    private func keepRoster(_ id: String, _ peers: [PeerEntry]) -> [PeerEntry] {
        guard let session = sessions.peek(id) else { return [] }
        let roster = PeerRoster.merged(session.peers ?? [], with: peers.filter { $0.chat?.sessionID != id })
        guard !roster.isEmpty else { return [] }
        sessions.edit(id) { $0.peers = roster }
        persist()
        return roster
    }

    func peerRoster(_ id: String) -> [PeerEntry] { sessions.peek(id)?.peers ?? [] }

    /// The peers the person's message names, each copy its own: their newest one, or the one that
    /// opened `turn`. What a model said and what the harness wrote never name anybody.
    func peersNamed(_ id: String, turn: Int? = nil) -> [PeerEntry] {
        guard let session = sessions[id], let roster = session.peers?.filter({ $0.chat == nil }), !roster.isEmpty else { return [] }
        let prompts = session.messages.filter(\.isPrompt)
        let message = turn.map { prompts.indices.contains($0 - 1) ? prompts[$0 - 1] : nil } ?? prompts.last
        return message.map { PeerRoster.named(by: Self.plainText($0), in: roster) } ?? []
    }

    /// How many times the person has spoken in a conversation, which numbers its turns for Stop.
    func userTurnCount(_ id: String) -> Int {
        sessions.peek(id)?.messages.filter { $0.role == .user && $0.notice == nil }.count ?? 0
    }

    /// The permission mode a peer run started from here carries to its host.
    func peerPermissionMode() -> String { runner.permissionMode }

    /// Every folder a conversation here has worked in, newest first, for finding a project's copy.
    func knownDirectories() -> [String] {
        var seen: Set<String> = []
        return order.compactMap { sessions.peek($0)?.directory }.filter { seen.insert($0).inserted }
    }

    /// Opens the conversation a peer run happens in.
    func createPeerSession(
        title: String, directory: String, model: String, effort: String?, askedBy: AskedBy, readOnly: Bool,
        permissionMode: String?
    ) -> String {
        var session = create(CreateRequest(title: title, directory: directory, model: model, effort: effort))
        session.agent = Self.agentID(inModel: model)
        session.askedBy = askedBy
        session.customTitle = true
        session.peerReadOnly = readOnly ? true : nil
        session.peerPermission = Self.narrower(permissionMode, than: runner.permissionMode)
        sessions[session.id] = session
        persist()
        return session.id
    }

    /// The narrower of two permission modes: a peer never runs with more leave than its lead's
    /// machine gives or than this one does.
    static func narrower(_ asked: String?, than own: String) -> String? {
        guard let asked, asked != own else { return nil }
        let rank = ["plan": 0, "default": 1, "acceptEdits": 2, "bypassPermissions": 3]
        return (rank[asked] ?? 1) < (rank[own] ?? 1) ? asked : nil
    }

    /// Starts the lead's own turn with the results its peers handed back, while the conversation is
    /// idle. False when it is not, so the results wait for the next turn instead.
    func wakeForPeers(_ id: String, prompt: String, notice: String, title: String) -> Bool {
        guard sessions.contains(id), openTurns[id] == nil, !inFlight.contains(id),
            pendingPrompts[id]?.isEmpty ?? true,
            (sharedQueues[id] ?? []).isEmpty, !pausedQueues.contains(id),
            sessions.peek(id)?.interruption == nil
        else { return false }
        inFlight.insert(id)
        let message = Message(
            id: UUID().uuidString, role: .user, parts: [.text(notice)], createdAt: Date(),
            notice: Notice(work: .agent, outcome: .completed, title: title))
        sessions[id]?.messages.append(message)
        sessions.edit(id) { $0.updatedAt = Date() }
        broadcaster(for: id).send(.messageUpserted(message))
        persist()
        startTurn(id, QueuedPrompt(prompt: prompt, displayPrompt: notice, model: nil, effort: nil, fromHarness: true))
        return true
    }

    /// The launch with the expert's brief added, for a conversation that is an expert's task.
    private func withBrief(_ launch: ClaudeLaunch, for id: String) async -> ClaudeLaunch {
        guard launch.appendix == nil, let expert = sessions.peek(id)?.expertID, let provider = briefProvider else {
            return launch
        }
        var briefed = launch
        briefed.appendix = await provider(id, expert)
        return briefed
    }

    /// Makes the conversation an expert's task runs in. Titled by its first words like any chat,
    /// unless the person named it.
    func createExpertTask(expertID: String, title: String?, directory: String?, model: String?, effort: String?)
        -> Session
    {
        var session = create(CreateRequest(title: title, directory: directory, model: model, effort: effort))
        session.expertID = expertID
        if title != nil { session.customTitle = true }
        sessions[session.id] = session
        persistNow()
        return session
    }

    func sendExpertTask(_ id: String, text: String, model: String?, effort: String?) -> SendOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        return accept(id, display: text, runnerPrompt: text, files: [], model: model, effort: effort)
    }

    // MARK: - Horizon rounds

    /// Makes the conversation a horizon's round runs in and sends it its brief. The conversation
    /// shows which round it is; the brief rides only in what the agent is handed, and its endings
    /// are the horizon's to tell.
    func beginHorizonRound(_ horizon: Horizon, number: Int, display: String, prompt: String) async -> String? {
        var session = create(
            CreateRequest(
                title: "Round \(number) · \(horizon.name)", directory: horizon.directory, model: horizon.model,
                effort: horizon.effort))
        session.horizonID = horizon.id
        session.customTitle = true
        sessions[session.id] = session
        persistNow()
        await hushRound(session.id)
        let outcome = accept(
            session.id, display: display, runnerPrompt: prompt, files: [], model: horizon.model, effort: horizon.effort)
        if case .unknownSession = outcome { return nil }
        return session.id
    }

    func hushRound(_ id: String) async {
        await devicePusher.hush(id, true)
        toCard { await $0.hush(id, true) }
    }

    /// The person spoke in a round's conversation: from here on it is theirs, and tells of its
    /// endings like any other.
    private func speakUp(_ id: String) {
        guard sessions.peek(id)?.horizonID != nil else { return }
        let devices = devicePusher
        Task { await devices.hush(id, false) }
        toCard { await $0.hush(id, false) }
    }

    func lastWordsOfAgent(_ id: String) -> String? {
        NoticePush.lastAssistantText(in: sessions.messages(of: id))
    }

    func summary(_ id: String) -> SessionSummary? {
        guard sessions.contains(id) else { return nil }
        return list().first { $0.id == id }
    }

    /// Every conversation that is a task of `expertID`, newest first.
    func expertTasks(_ expertID: String) -> [ExpertTaskInfo] {
        sessions.records.filter { $0.expertID == expertID }
            .map { record in
                var session = record
                session.messages = sessions.messages(of: record.id)
                return taskInfo(session)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func expertTask(_ id: String) -> ExpertTaskInfo? {
        guard let session = sessions[id], session.expertID != nil else { return nil }
        return taskInfo(session)
    }

    /// What a draft is made from: any conversation this bridge holds, expert or not.
    func draftSource(_ id: String) -> ExpertTaskInfo? {
        guard let session = sessions[id] else { return nil }
        return taskInfo(session)
    }

    private func taskInfo(_ session: Session) -> ExpertTaskInfo {
        ExpertTaskInfo(
            sessionID: session.id, expertID: session.expertID ?? "", title: session.title,
            updatedAt: session.updatedAt, active: isWorking(session.id),
            claudeSessionID: session.claudeSessionID, directory: session.directory ?? runner.workdir,
            model: session.model, userTurns: session.messages.filter { $0.role == .user }.count)
    }

    /// The conversation whose process tree holds one of `pids`: the process the bridge started for
    /// it, or anything that process started.
    func sessionHolding(pids: [Int32]) async -> BenchHolder? {
        var owners: [Int32: String] = [:]
        for (id, process) in processes { owners[await process.pid] = id }
        for (id, pid) in turnProcessIDs { owners[pid] = id }
        guard !owners.isEmpty else { return nil }
        let table = ProcessTree.parents()
        for pid in pids {
            for ancestor in ProcessTree.ancestors(of: pid, in: table) {
                if let id = owners[ancestor] {
                    return BenchHolder(sessionID: id, title: sessions.peek(id)?.title, pid: pid)
                }
            }
        }
        return nil
    }

    // MARK: - Agent turns

    /// The agent a model names: the part before the first slash. Claude's own model names never
    /// carry one, so any model that does belongs to an ACP agent.
    static func agentID(inModel model: String) -> String? {
        guard let slash = model.firstIndex(of: "/"), slash != model.startIndex else { return nil }
        return String(model[..<slash])
    }

    /// A model a client named for this conversation, read in the conversation's own terms. A
    /// client queues a hosted agent's model by its bare id when it is older than CodingAgentKit
    /// 0.86.2, or sends one by it before it has read the machine's agent models:
    /// `opencode-go/deepseek-v4.1-flash` for opencode's, which names no agent this machine hosts
    /// and was refused as another agent's, failing the turn a queued message started. A model
    /// whose first part is an agent here, or that is the conversation's own agent's already,
    /// keeps its name, so a model of another agent is still refused as one.
    func agentModel(_ model: String?, in id: String) async -> String? {
        guard let model, let agent = sessions.peek(id)?.agent,
            let named = Self.agentID(inModel: model), named != agent
        else { return model }
        if await agentService?.isAgent(named) == true { return model }
        return "\(agent)/\(model)"
    }

    static func agentModel(inModel model: String) -> String? {
        guard let slash = model.firstIndex(of: "/") else { return nil }
        let rest = String(model[model.index(after: slash)...])
        return rest.isEmpty || rest == AgentService.defaultModelID ? nil : rest
    }

    /// Opens a turn with an agent: the same slot, journal, live row and empty answer a Claude turn
    /// gets, then the agent is reached in the background.
    private func startAgentTurn(_ id: String, agent: String, queued: QueuedPrompt) {
        guard var session = sessions[id] else {
            inFlight.remove(id)
            return
        }
        if session.agent == nil {
            guard session.claudeSessionID == nil else {
                refuseTurn(
                    id,
                    "This conversation is with Claude Code. Carry it to the agent to go on there.")
                return
            }
            session.agent = agent
            sessions[id] = session
            persist()
        } else if let named = Self.agentID(inModel: session.model), named != session.agent {
            refuseTurn(
                id,
                "This conversation is with \(session.agentName ?? session.agent ?? "another agent"). Carry it to go on with another.")
            return
        }
        retainRunnerTurn(id)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: nil,
            prompt: queued.prompt, displayPrompt: queued.displayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: nil, queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        stoppedTurns.remove(id)
        failedTurns.remove(id)
        failedMessages[id] = nil
        let began = Date()
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID, workdir: session.directory), startedAt: began,
            turnClaudeID: id, resume: nil, reportedSessionID: nil)
        let question = agentQuestions.removeValue(forKey: id)
        if let question {
            markAnswer(id, to: question.callID)
        } else {
            agentTranslators[id] = AcpTranslator()
            let ultracode = Self.runsUltracode(effort: session.effort, prompt: queued.prompt)
            toCard { await $0.noteTurn(sessionID: id, ultracode: ultracode) }
        }
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        let turn = AgentTurn(
            agent: agent, began: began, prompt: ReplyStyle.attach(queued.prompt, session.replyStyle),
            said: queued.displayPrompt,
            model: Self.agentModel(inModel: session.model),
            effort: session.effort.isEmpty ? nil : session.effort, mode: session.mode)
        Task { await self.runAgentTurn(id, turn, answering: question) }
    }

    /// One turn with an agent, as the task that runs it is handed it.
    private struct AgentTurn: Sendable {
        var agent: String
        var began: Date
        /// What the agent is handed, and what the person typed.
        var prompt: String
        var said: String
        var model: String?
        var effort: String?
        var mode: String?
    }

    private struct AgentWindow {
        var used: Int
        var size: Int
        var measuredAt: Date
    }

    /// What this bridge last set on a conversation's agent session, so a turn only sets what
    /// changed since.
    private struct AgentChoice {
        var model: String?
        var effort: String?
        var mode: String?
    }

    /// A turn refused before it began: said in the conversation, and the slot handed on.
    private func refuseTurn(_ id: String, _ reason: String) {
        let messageID = UUID().uuidString
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID), startedAt: Date(), turnClaudeID: id,
            resume: nil, reportedSessionID: nil)
        retainRunnerTurn(id)
        publish(id, .status("running"))
        fold(id, ["type": "result", "is_error": true, "result": reason])
    }

    private func runAgentTurn(_ id: String, _ turn: AgentTurn, answering question: HeldQuestion?) async {
        guard openTurns[id] != nil else { return }
        if let question, await answerAgentQuestion(id, question, turn: turn) { return }
        guard openTurns[id]?.startedAt == turn.began else { return }
        let agent = turn.agent
        let model = turn.model
        let effort = turn.effort
        let prompt = turn.prompt
        var running: AcpConnection?
        do {
            if question == nil { lacksPeerTools(id) }
            let connection = try await agentConnection(for: id, agent: agent)
            running = connection
            guard var facts = agentSessionFacts[id] else { throw AcpFailure.notRunning }
            var choice = agentChoices[id] ?? AgentChoice()
            if let model, model != (choice.model ?? facts.currentModel), !facts.models.isEmpty {
                if let changed = try? await connection.setModel(model, facts: facts) {
                    facts = changed
                    choice.effort = nil
                }
                choice.model = model
            }
            if let effort,
                let level = AcpSessionFacts.nearestEffort(effort, in: facts.efforts.map(\.id)),
                level != (choice.effort ?? facts.currentEffort)
            {
                if let changed = try? await connection.setEffort(level, facts: facts) { facts = changed }
                choice.effort = level
            }
            if let mode = turn.mode, mode != (choice.mode ?? facts.currentMode) {
                if facts.modes.contains(where: { $0.id == mode }) {
                    if let changed = try? await connection.setMode(mode, facts: facts) { facts = changed }
                    choice.mode = mode
                } else {
                    forgetUnknownMode(id, mode, staysIn: choice.mode ?? facts.currentMode)
                }
            }
            agentChoices[id] = choice
            if agentConnections[id] === connection { agentSessionFacts[id] = facts }
            let text = agentPrompt(id, await withPeerResults(id, briefed(id, prompt)))
            agentPromptTurns[id] = turn.began
            let stop = try await connection.prompt(text)
            agentPromptEnded(id, connection, stopReason: stop, failure: nil)
        } catch {
            let connection = agentConnections[id]
            var words = (error as? AcpFailure)?.description ?? String(describing: error)
            if (error as? AcpFailure)?.isProviderSignIn == true {
                let name = sessions.peek(id)?.agentName ?? agent
                words = Self.providerSignedOutWords(name, model: (sessions.peek(id)?.model).flatMap(Self.agentModel(inModel:)))
            } else if (error as? AcpFailure)?.isAuthRequired == true {
                let name = sessions.peek(id)?.agentName ?? agent
                await agentService?.noteSignedOut(agent, failure: words)
                words = Self.signedOutWords(name)
            } else if let running {
                if await followsAgentRun(id, turn, on: running, failure: words) { return }
                let fed = agentPromptTurns[id]
                if let recorded = await recordedFailure(id, agent: agent, since: turn.began) { words = recorded }
                guard agentPromptTurns[id] == fed else { return }
            }
            agentPromptEnded(id, connection, stopReason: "end_turn", failure: words)
        }
    }

    /// Whether a prompt that failed left its run going, in which case the turn stays open and the
    /// run is followed to its end. opencode fails a prompt whose ACP process lost its own feed of
    /// the run (its event stream timing out across a long tool call, a catalog reload) while the
    /// run goes on to its answer in the process beside it; the turn used to end there as failed,
    /// the chat left the working ones, and the answer that came later was never shown. Only an
    /// agent that keeps its own record of every run is followed, and only while the process that
    /// carries the run is still there.
    private func followsAgentRun(
        _ id: String, _ turn: AgentTurn, on connection: AcpConnection, failure: String
    ) async -> Bool {
        guard agentQuestions[id] == nil, agentPromptWaiters[id] == nil,
            agentPromptTurns[id] == turn.began, openTurns[id]?.startedAt == turn.began,
            let agentSessionID = sessions.peek(id)?.agentSessionID, await connection.isRunning,
            let watch = await runWatch(for: turn.agent),
            await watch.run(in: agentSessionID) == .going,
            agentPromptTurns[id] == turn.began, openTurns[id]?.startedAt == turn.began
        else { return false }
        agentPromptTurns[id] = nil
        Task {
            await self.followAgentRun(
                id, began: turn.began, agentSessionID: agentSessionID, watch: watch,
                connection: connection, failure: failure)
        }
        return true
    }

    /// Why the agent's own record says its run failed. What a prompt fails with over ACP is often
    /// only that the provider returned an error, while the record keeps what the provider said.
    private func recordedFailure(_ id: String, agent: String, since began: Date) async -> String? {
        guard !stoppedTurns.contains(id), let agentSessionID = sessions.peek(id)?.agentSessionID,
            let watch = await runWatch(for: agent)
        else { return nil }
        return await watch.failure(in: agentSessionID, since: began)
    }

    private func runWatch(for agent: String) async -> (any AgentRunWatch)? {
        if let runWatches { return await runWatches(agent) }
        return await agentService?.runWatch(for: agent)
    }

    /// Reads the agent's record until the run is over, then closes the turn with the agent's own
    /// copy of its answer. A run that ended badly, a process that went away, a record that stops
    /// answering or a day gone by closes it with the failure the prompt reported. A turn stopped
    /// or closed meanwhile is left to whatever closed it.
    private func followAgentRun(
        _ id: String, began: Date, agentSessionID: String, watch: any AgentRunWatch,
        connection: AcpConnection, failure: String
    ) async {
        let deadline = began.addingTimeInterval(Self.agentFollowLimit)
        var unanswered = 0
        var words = failure
        following: while true {
            try? await Task.sleep(for: .seconds(agentFollowInterval))
            guard openTurns[id]?.startedAt == began else { return }
            guard await connection.isRunning, Date() < deadline else { break following }
            let run = await watch.run(in: agentSessionID)
            guard openTurns[id]?.startedAt == began else { return }
            switch run {
            case .going?:
                unanswered = 0
            case .over(succeeded: true)?:
                await settleFollowedRun(id, began: began, agentSessionID: agentSessionID)
                return
            case .over(succeeded: false)?:
                if let recorded = await watch.failure(in: agentSessionID, since: began) { words = recorded }
                guard openTurns[id]?.startedAt == began else { return }
                break following
            case nil:
                unanswered += 1
                if unanswered >= Self.agentFollowPatience { break following }
            }
        }
        finishAgentTurn(id, nil, stopReason: "end_turn", failure: words)
    }

    /// Closes a followed turn with the agent's own copy of its answer, read from where the agent
    /// keeps the conversation. When the copy cannot be read the turn closes with what its stream
    /// carried, still as the success the agent's record says it was.
    private func settleFollowedRun(_ id: String, began: Date, agentSessionID: String) async {
        let read = await agentHistory?(agentSessionID)
        guard openTurns[id]?.startedAt == began else { return }
        if let read, let held = sessions[id]?.messages,
            let answer = AgentHistoryMerge.answer(after: held, in: read),
            let streamed = openTurns[id]?.assembler.finalMessages(), streamed.count == 1
        {
            openTurns[id]?.settled = [
                Message(
                    id: streamed[0].id, role: .assistant, parts: answer.flatMap(\.parts),
                    createdAt: streamed[0].createdAt)
            ]
        }
        finishAgentTurn(id, nil, stopReason: "end_turn", failure: nil)
    }

    /// A way of working the agent does not offer was asked for: the conversation stays in the
    /// one it is in, and says so.
    private func forgetUnknownMode(_ id: String, _ mode: String, staysIn current: String?) {
        guard sessions.peek(id)?.mode == mode else { return }
        sessions.edit(id) { $0.mode = current }
        persist()
    }

    /// The agent's prompt is over. It closes the turn it was feeding: the one that sent it, or,
    /// when the agent asked the person something on the way, the turn their answer started. A
    /// turn waiting to send a prompt of its own is let through, and one it was not feeding is
    /// left alone.
    private func agentPromptEnded(
        _ id: String, _ connection: AcpConnection?, stopReason: String, failure: String?
    ) {
        let fed = agentPromptTurns.removeValue(forKey: id)
        let waiter = agentPromptWaiters.removeValue(forKey: id)
        defer { waiter?.resume() }
        if let question = agentQuestions[id], question.connection === connection {
            agentQuestions[id] = nil
            sayWhatFollowedUnanswered(id, question, stopReason: stopReason, failure: failure)
            return
        }
        guard waiter == nil, fed == nil || openTurns[id]?.startedAt == fed else { return }
        finishAgentTurn(id, connection, stopReason: stopReason, failure: failure)
    }

    /// What a turn says when the agent is signed in but the model's provider is not: only that
    /// model is out of reach, so the agent stays ready for every other one.
    static func providerSignedOutWords(_ name: String, model: String?) -> String {
        let provider = model.flatMap { $0.contains("/") ? $0.split(separator: "/").first.map(String.init) : nil }
        let whose = provider.map { "\($0), the provider of \(model ?? $0)," } ?? "this model's provider"
        return "\(name) is not signed in to \(whose) on this machine. Pick another model, or sign in to that provider there."
    }

    /// What a turn says when its agent turned out to be signed out, in place of the agent's own
    /// "Authentication required": where the sign-in is, and that the message was not answered.
    static func signedOutWords(_ name: String) -> String {
        "\(name) is signed out on this machine. Sign in to it from the machine's Agents list, then send this again."
    }

    /// Lets go of an agent whose session was opened before the conversation named the kind of peer
    /// it names now, between turns, so the next one opens it again with the tools for them.
    private func lacksPeerTools(_ id: String) {
        guard let connection = agentConnections[id],
            agentOffers[id] ?? [] != PeersMCP.Offer.of(sessions.peek(id)?.peers ?? [])
        else { return }
        agentConnections[id] = nil
        agentSessionFacts[id] = nil
        Task { await connection.close() }
    }

    /// The conversation's agent process, started and greeted, with its session open: picked back
    /// up when the agent can, otherwise begun again and handed a brief of what came before.
    private func agentConnection(for id: String, agent: String) async throws -> AcpConnection {
        if let existing = agentConnections[id] {
            if await existing.isRunning, await existing.sessionID != nil { return existing }
            if agentConnections[id] === existing {
                agentConnections[id] = nil
                agentSessionFacts[id] = nil
            }
            Task { await existing.close() }
        }
        guard let service = agentService else {
            throw AcpFailure.rpc(code: -32603, message: "This bridge runs no agents.", detail: nil)
        }
        guard let session = sessions[id] else { throw AcpFailure.notRunning }
        let directory = session.directory ?? runner.workdir
        guard let launch = await service.launch(for: agent, directory: directory) else {
            throw AcpFailure.rpc(
                code: -32603, message: "\(await service.displayName(agent)) is not on this machine any more.",
                detail: nil)
        }
        let name = await service.displayName(agent)
        if sessions.peek(id)?.agentName != name {
            sessions.edit(id) { $0.agentName = name }
            persist()
        }
        let connection = AcpConnection(
            launch: launch, workLabel: id,
            onUpdate: { [weak self] connection, data in
                await self?.agentUpdate(id, connection, data)
            },
            onExit: { [weak self] connection in await self?.agentExited(id, connection) },
            onAsk: { [weak self] connection, ask in
                guard let self else { return await connection.turnDown(ask) }
                await self.agentAsked(id, connection, ask)
            },
            onWithdrawn: { [weak self] connection, ask in
                await self?.agentWithdrew(id, connection, ask)
            })
        agentConnections[id] = connection
        agentOffers[id] = PeersMCP.Offer.of(sessions.peek(id)?.peers ?? [])
        agentChoices[id] = nil
        do {
            agentSessionFacts[id] = try await openAgentSession(
                id, on: connection, directory: directory,
                signingInWith: await service.unattendedSignIn(agent))
        } catch {
            if agentConnections[id] === connection { agentConnections[id] = nil }
            await connection.close()
            throw error
        }
        return connection
    }

    /// Starts the agent and opens the conversation's session on it: the one it had, picked back
    /// up, or a new one when the agent no longer has it, which then owes the agent a brief. An
    /// agent that asks to be signed in is refusing both, so that answer is passed on as it is
    /// rather than read as a lost conversation.
    private func openAgentSession(
        _ id: String, on connection: AcpConnection, directory: String, signingInWith method: String?
    ) async throws -> AcpSessionFacts {
        try await connection.start()
        _ = try await connection.initialize()
        if let prior = sessions.peek(id)?.agentSessionID {
            do {
                return try await connection.reopen(
                    sessionID: await agentSessionToResume(id, prior), directory: directory,
                    signingInWith: method, tools: await peerToolLaunch(id))
            } catch let failure as AcpFailure where failure.isAuthRequired {
                throw failure
            } catch {
                needsBrief.insert(id)
            }
        } else if let source = sessions.peek(id)?.agentForkOf {
            if let branch = await branchAgentSession(id, of: source, on: connection, directory: directory) {
                return branch
            }
            needsBrief.insert(id)
        }
        let note = sessions[id].flatMap {
            ClientNote.forAgent(enabled: runner.appendsClientNote, mediaByPath: Self.showsMediaByPath($0),
                modelsByPath: Self.showsModelsByPath($0))
        }
        let facts = try await connection.newSession(
            directory: directory, signingInWith: method, note: note, tools: await peerToolLaunch(id))
        ownTitleSeen[id] = nil
        sessions.edit(id) { $0.agentSessionID = facts.sessionID }
        persist()
        return facts
    }

    /// Branches the agent's own session for a fork made here, so the fork carries on with
    /// everything the agent remembers of the original. Nil when the agent cannot branch, which
    /// leaves the fork to begin a session of its own with a brief.
    private func branchAgentSession(
        _ id: String, of source: String, on connection: AcpConnection, directory: String
    ) async -> AcpSessionFacts? {
        guard await connection.facts.forksSessions,
            let branch = try? await connection.fork(
                sessionID: await agentSessionToResume(id, source), directory: directory,
                tools: await peerToolLaunch(id))
        else { return nil }
        sessions.edit(id) { $0.agentSessionID = branch.sessionID }
        sessions.edit(id) { $0.agentForkOf = nil }
        persist()
        return branch
    }

    /// Conversations whose agent could not pick its session back up, owed a brief on their next
    /// turn.
    private var needsBrief: Set<String> = []

    /// Answers the agent's own id for the session one of its conversations goes on in.
    private var agentSessionResolver: (@Sendable (_ id: String, _ agent: String) async -> String)?

    func resolveAgentSessions(with resolver: @escaping @Sendable (_ id: String, _ agent: String) async -> String) {
        agentSessionResolver = resolver
    }

    private func agentSessionToResume(_ id: String, _ agentSession: String) async -> String {
        guard let agent = sessions.peek(id)?.agent, let agentSessionResolver else { return agentSession }
        return await agentSessionResolver(agentSession, agent)
    }

    /// What the agent is handed for a turn: the prompt, preceded — once, when the agent lost the
    /// conversation — by a plain account of it from the bridge's own transcript.
    private func agentPrompt(_ id: String, _ prompt: String) -> String {
        guard needsBrief.remove(id) != nil, let session = sessions[id] else { return prompt }
        var lines: [String] = []
        for message in session.messages.dropLast() {
            let text = message.parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, message.role != .system else { continue }
            lines.append("\(message.role == .user ? "User" : "You"): \(text)")
        }
        guard !lines.isEmpty else { return prompt }
        var brief = lines.joined(separator: "\n\n")
        if brief.count > 24_000 { brief = "…" + String(brief.suffix(24_000)) }
        return """
            This conversation began before you were restarted. What was said so far:

            \(brief)

            Carry on from there. The new message:

            \(prompt)
            """
    }

    private func agentUpdate(_ id: String, _ connection: AcpConnection, _ data: Data) {
        guard agentConnections[id] === connection else { return }
        let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let params, noteSessionNews(id, params) { return }
        if openTurns[id] == nil, agentQuestions[id]?.connection === connection {
            if agentQuestions[id]?.missed.count ?? 0 < HeldQuestion.missedLimit {
                agentQuestions[id]?.missed.append(data)
            }
            return
        }
        guard openTurns[id] != nil, let params else { return }
        var translator = agentTranslators[id] ?? AcpTranslator()
        let outputs = translator.translate(params)
        agentTranslators[id] = translator
        for output in outputs {
            switch output {
            case .object(let object):
                fold(id, object)
            case .title(let title):
                applyAgentTitle(id, title: title)
            }
        }
    }

    private func applyAgentTitle(
        _ id: String, title: String, turn: Int? = nil, anchor: String? = nil
    ) {
        titlingInFlight.remove(id)
        guard let session = sessions[id], session.customTitle != true,
            anchor.map({ anchor in session.messages.contains { $0.id == anchor } }) ?? true
        else { return }
        if session.title == title, session.agentTitled == true { return }
        storeTitle(
            id, title, by: .agent, autoTitled: true, agentTitled: true, titledAtTurn: turn)
    }

    /// What an agent says about its session rather than in its answer, with or without a turn
    /// open: the commands it takes, and the way of working it moved to (a plan approved moves
    /// opencode from `plan` to `build`). True when the update was that and nothing else.
    private func noteSessionNews(_ id: String, _ params: [String: Any]) -> Bool {
        if let title = AcpTranslator.sessionTitle(in: params) {
            applyAgentTitle(id, title: title)
            return true
        }
        if let commands = AgentCommand.listed(in: params) {
            if let agent = sessions.peek(id)?.agent, let service = agentService {
                Task { await service.noteCommands(agent, commands) }
            }
            return true
        }
        if let usage = AcpTranslator.usage(in: params) {
            noteAgentUsage(id, used: usage.used, size: usage.size, costUSD: usage.costUSD)
            return true
        }
        guard let mode = AcpConnection.modeMoved(in: params) else { return false }
        agentSessionFacts[id]?.currentMode = mode
        agentChoices[id]?.mode = mode
        if sessions.peek(id)?.mode != mode {
            sessions.edit(id) { $0.mode = mode }
            persist()
        }
        return true
    }

    /// How full an agent's window is, by the agent's own count, and what its session has cost so
    /// far. Kept for the context reading and written on the conversation at once, since an
    /// agent may say it after its turn has closed.
    private func noteAgentUsage(_ id: String, used: Int, size: Int, costUSD: Double?) {
        agentWindows[id] = AgentWindow(used: used, size: size, measuredAt: Date())
        guard sessions.peek(id)?.lastTokens != used || (costUSD != nil && sessions.peek(id)?.lastCostUSD != costUSD)
        else { return }
        sessions.edit(id) { $0.lastTokens = used }
        if let costUSD, costUSD > 0 { sessions.edit(id) { $0.lastCostUSD = costUSD } }
        persist()
    }

    /// Settles the agent's turn. Folding its result closes it, and closing it starts the next
    /// queued message at once, so only the turn this was called for is closed again here, never
    /// the one that has just taken its place.
    private func finishAgentTurn(
        _ id: String, _ connection: AcpConnection?, stopReason: String, failure: String?
    ) {
        guard let started = openTurns[id]?.startedAt else { return }
        if let connection, agentConnections[id] !== connection, failure == nil { return }
        dropAgentPermissions(id)
        var translator = agentTranslators.removeValue(forKey: id) ?? AcpTranslator()
        if stopReason != "cancelled" {
            for case .object(let object) in translator.closeOpenCalls() { fold(id, object) }
        }
        fold(id, translator.result(stopReason: stopReason, failure: failure))
        if openTurns[id]?.startedAt == started { closeTurn(id, fallback: nil) }
        let now = Date()
        sessions.edit(id) { $0.agentSyncedAt = now }
        agentTurnClosedAt[id] = now
        writeOwedName(id)
        noteAgentBackgroundAfterTurn(id)
    }

    // MARK: - What an agent asks of the person

    /// A form an agent is waiting on, asked on a question card. The turn that asked it ended on
    /// that card, the way a Claude turn ends on a question, while the agent itself is still
    /// inside the same prompt; the person's next message is the answer and starts the turn that
    /// prompt goes on in.
    private struct HeldQuestion {
        static let missedLimit = 2_000

        var ask: AcpAsk.ID
        var connection: AcpConnection
        var form: AgentForm
        var callID: String
        /// What the agent sent while no turn was open to take it.
        var missed: [Data] = []
    }

    /// Leave an agent is waiting on, shown on a card while its turn stays open.
    private struct HeldPermission {
        var ask: AcpAsk.ID
        var connection: AcpConnection
        var card: PermissionAsk
        /// The agent's own option for each answer the card can give.
        var options: [String: String]
    }

    static let questionDismissed = "The question was dismissed."

    private func agentAsked(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        guard agentConnections[id] === connection, openTurns[id] != nil else {
            await connection.turnDown(ask)
            return
        }
        if ask.method == AcpAsk.form {
            await agentAskedQuestion(id, connection, ask)
        } else {
            await agentAskedPermission(id, connection, ask)
        }
    }

    /// Puts the agent's form on a question card and ends the turn on it. The answer is the
    /// person's next message, as it is for a question Claude asks, so the card, the notice and
    /// the Live Activity every client already has for a question are the ones this gets.
    private func agentAskedQuestion(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        let params = ask.params
        guard let form = AgentForm.read(params, raw: ask.raw) else {
            await connection.turnDown(ask)
            return
        }
        var translator = agentTranslators[id] ?? AcpTranslator()
        let card = translator.ask(form, toolCallID: params["toolCallId"] as? String)
        agentTranslators[id] = translator
        for case .object(let object) in card.outputs { fold(id, object) }
        agentQuestions[id] = HeldQuestion(
            ask: ask.id, connection: connection, form: card.form, callID: card.call)
        fold(id, ["type": "result", "is_error": false])
    }

    /// Names the person's newest message as the answer to a question card, so it is never taken
    /// for a prompt of its own when the conversation is compared with the agent's copy.
    private func markAnswer(_ id: String, to callID: String) {
        guard var session = sessions[id],
            let index = session.messages.lastIndex(where: \.isPrompt)
        else { return }
        session.messages[index].answers = callID
        sessions[id] = session
        persist()
    }

    /// Hands the agent the answer to what it asked, in the turn the answer started. True when
    /// the agent's open prompt now goes on in this turn. False when this turn owes the agent a
    /// prompt of its own: the agent is gone or has stopped asking, or the message was no answer,
    /// in which case the question is dismissed and its prompt waited out first.
    private func answerAgentQuestion(_ id: String, _ question: HeldQuestion, turn: AgentTurn) async -> Bool {
        let connection = question.connection
        guard agentConnections[id] === connection, await connection.isRunning,
            agentPromptTurns[id] != nil, openTurns[id]?.startedAt == turn.began
        else {
            agentTranslators[id] = AcpTranslator()
            return false
        }
        for update in question.missed { agentUpdate(id, connection, update) }
        guard let answer = question.form.answer(in: turn.said) else {
            seatAnswer(id, callID: question.callID, output: Self.questionDismissed, failed: true)
            await connection.respond(to: question.ask, result: ["action": "cancel"])
            if agentPromptTurns[id] != nil {
                await withCheckedContinuation { agentPromptWaiters[id] = $0 }
            }
            return false
        }
        seatAnswer(id, callID: question.callID, output: answer.recorded, failed: false)
        agentPromptTurns[id] = turn.began
        await connection.respond(to: question.ask, result: ["action": "accept", "content": answer.json])
        return true
    }

    /// Writes the answer onto the card that asked, in whichever stored message holds it, so the
    /// card reads as the decision it took and the agent's own later word on that call is not said
    /// again.
    private func seatAnswer(_ id: String, callID: String, output: String, failed: Bool) {
        agentTranslators[id]?.answered(callID)
        guard var session = sessions[id] else { return }
        for messageIndex in session.messages.indices.reversed() {
            guard
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .tool(let call) = part { return call.id == callID }
                    return false
                }), case .tool(var call) = session.messages[messageIndex].parts[partIndex]
            else { continue }
            call.output = output
            call.status = failed ? .error : .completed
            session.messages[messageIndex].parts[partIndex] = .tool(call)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(.toolUpserted(messageID: session.messages[messageIndex].id, call))
            return
        }
    }

    /// The agent's prompt ended while its question was still on the card: it stopped waiting and
    /// went on, or gave up. What it said meanwhile had no turn to land in, so it gets one now,
    /// a turn nobody typed, and the card stops asking.
    private func sayWhatFollowedUnanswered(
        _ id: String, _ question: HeldQuestion, stopReason: String, failure: String?
    ) {
        seatAnswer(id, callID: question.callID, output: Self.questionDismissed, failed: true)
        guard !question.missed.isEmpty, !inFlight.contains(id), let session = sessions[id] else {
            agentTranslators[id] = nil
            return
        }
        inFlight.insert(id)
        retainRunnerTurn(id)
        journal.turns[id] = TurnRecord(
            turnID: UUID().uuidString, sessionID: id, claudeSessionID: nil,
            prompt: "", displayPrompt: Self.unsolicitedDisplayPrompt, model: session.model,
            effort: session.effort, fork: false, directory: session.directory, startedAt: Date(),
            pid: nil, queued: (pendingPrompts[id] ?? []).map(\.record))
        journal.write(to: journalURL)
        let messageID = UUID().uuidString
        openTurns[id] = OpenTurn(
            assembler: Assembler(messageID: messageID, workdir: session.directory), startedAt: Date(),
            turnClaudeID: id, resume: nil, reportedSessionID: nil)
        publish(id, .status("running"))
        publish(
            id,
            .messageUpserted(
                Message(id: messageID, role: .assistant, parts: [.text("")], createdAt: Date())))
        for update in question.missed { agentUpdate(id, question.connection, update) }
        finishAgentTurn(id, question.connection, stopReason: stopReason, failure: failure)
    }

    /// Holds the agent's request for leave on a card, for a turn sent by an app that shows one
    /// and an agent whose asking the bridge passes on. Any other is given leave at once, which is
    /// how the bridge has always run its agents.
    private func agentAskedPermission(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk) async {
        let agent = sessions.peek(id)?.agent ?? ""
        let passesOn = await agentService?.passesOnPermissions(agent) ?? false
        let said = ask.params["toolCall"] as? [String: Any] ?? [:]
        guard passesOn, showsPermissionCards.contains(id), agentConnections[id] === connection,
            openTurns[id] != nil,
            let held = Self.heldPermission(ask, call: agentTranslators[id]?.call(said) ?? said, on: connection)
        else {
            await connection.allow(ask)
            return
        }
        agentPermissions[id, default: []].append(held)
        publishPermissions(id)
        let name = sessions.peek(id)?.agentName ?? agent
        let title = sessions.peek(id)?.title ?? ""
        let pusher = devicePusher
        Task { await pusher.pushPermission(sessionID: id, title: title, agent: name, ask: held.card) }
    }

    /// The card for a permission request, and the agent's option behind each answer it can give.
    private static func heldPermission(
        _ ask: AcpAsk, call: [String: Any], on connection: AcpConnection
    ) -> HeldPermission? {
        let offered = ask.params["options"] as? [[String: Any]] ?? []
        var options: [String: String] = [:]
        for (decision, kinds) in [("once", ["allow_once"]), ("always", ["allow_always"]), ("reject", ["reject_once", "reject_always"])] {
            let option = kinds.lazy.compactMap { kind in offered.first { $0["kind"] as? String == kind } }.first
            if let optionID = option?["optionId"] as? String { options[decision] = optionID }
        }
        guard !options.isEmpty else { return nil }
        let (tool, input) = AcpTranslator.named(call)
        let words = ["command", "file_path", "url", "query", "pattern", "description"].lazy
            .compactMap { input[$0] as? String }.first { !$0.isEmpty }
        let title = words ?? (call["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tool
        return HeldPermission(
            ask: ask.id, connection: connection,
            card: PermissionAsk(
                id: UUID().uuidString, title: String(title.prefix(2_000)), tool: tool,
                toolCallID: call["toolCallId"] as? String,
                offers: PermissionAsk.decisions.filter { options[$0] != nil }, askedAt: Date()),
            options: options)
    }

    func heldPermissions(_ id: String) -> [PermissionAsk] {
        (agentPermissions[id] ?? []).map(\.card)
    }

    /// The requests for leave a conversation holds, on the wire and on its Live Activity, which
    /// says the turn needs the person for as long as one is held.
    private func publishPermissions(_ id: String) {
        let asks = heldPermissions(id)
        broadcaster(for: id).send(.permissions(asks))
        let now = Date()
        toCard { await $0.noteEvent(.permissions(asks), sessionID: id, now: now) }
    }

    enum PermissionOutcome: Equatable {
        case answered
        case unknownSession
        case unknownAsk
        case unknownDecision
    }

    /// Gives a held request its answer: the agent's own option for it, or the nearest it offered
    /// (an agent with no standing yes takes `always` as this once).
    func answerPermission(_ id: String, ask askID: String, decision: String) async -> PermissionOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        guard PermissionAsk.decisions.contains(decision) else { return .unknownDecision }
        guard let index = agentPermissions[id]?.firstIndex(where: { $0.card.id == askID }),
            let held = agentPermissions[id]?.remove(at: index)
        else { return .unknownAsk }
        publishPermissions(id)
        let fallbacks = ["once": ["once", "always"], "always": ["always", "once"], "reject": ["reject"]]
        let option = (fallbacks[decision] ?? []).lazy.compactMap { held.options[$0] }.first
        if let option {
            await held.connection.respond(
                to: held.ask, result: ["outcome": ["outcome": "selected", "optionId": option]])
        } else {
            await held.connection.respond(to: held.ask, result: ["outcome": ["outcome": "cancelled"]])
        }
        return .answered
    }

    /// The agent took back something it had asked before anybody answered.
    private func agentWithdrew(_ id: String, _ connection: AcpConnection, _ ask: AcpAsk.ID) {
        guard let index = agentPermissions[id]?.firstIndex(where: { $0.ask == ask && $0.connection === connection })
        else { return }
        agentPermissions[id]?.remove(at: index)
        publishPermissions(id)
    }

    /// Nothing is asked once a turn is over: what was still on a card is taken off it.
    private func dropAgentPermissions(_ id: String) {
        guard agentPermissions.removeValue(forKey: id)?.isEmpty == false else { return }
        publishPermissions(id)
    }

    private func endAgentTurnIfStillStopping(
        _ id: String, _ connection: AcpConnection, turnStartedAt stopped: Date?
    ) async {
        guard let open = openTurns[id], open.startedAt == stopped, agentConnections[id] === connection
        else { return }
        agentConnections[id] = nil
        await connection.terminate()
        finishAgentTurn(id, nil, stopReason: "cancelled", failure: nil)
    }

    private func agentExited(_ id: String, _ connection: AcpConnection) async {
        guard agentConnections[id] === connection else { return }
        agentConnections[id] = nil
        agentSessionFacts[id] = nil
        agentQuestions[id] = nil
        guard openTurns[id] != nil else {
            awaitedAgentJobs[id] = nil
            setBackgroundWork(id, nil)
            return
        }
        let tail = await connection.stderrTail()
        finishAgentTurn(
            id, nil, stopReason: "end_turn",
            failure: tail.isEmpty ? "The agent exited in the middle of the turn." : tail)
    }

    private func dropAgentConnection(_ id: String) {
        guard let connection = letGoOfAgent(id) else { return }
        Task { await connection.close() }
    }

    /// Clears everything held for a conversation's agent process and hands the process over to be
    /// ended, so nothing it says from here on is heard.
    private func letGoOfAgent(_ id: String) -> AcpConnection? {
        agentSessionFacts[id] = nil
        agentTranslators[id] = nil
        agentChoices[id] = nil
        agentQuestions[id] = nil
        awaitedAgentJobs[id] = nil
        opencodeLastPoll[id] = nil
        setBackgroundWork(id, nil)
        dropAgentPermissions(id)
        return agentConnections.removeValue(forKey: id)
    }

    /// Ends agent processes nobody is waiting on: one that exited, one idle past its keep, and,
    /// among agents that can pick a conversation back up, the longest idle beyond the number of
    /// processes the machine keeps warm. An agent that cannot reopen a session keeps its process
    /// for the whole keep, since ending it costs the agent its memory of the conversation.
    private func reapIdleAgents(now: Date) async {
        var idle: [(id: String, connection: AcpConnection, lastActivityAt: Date, reopens: Bool)] = []
        for (id, connection) in agentConnections where openTurns[id] == nil && carriedWork[id] == nil {
            guard await connection.isRunning else {
                if openTurns[id] == nil, agentConnections[id] === connection { dropAgentConnection(id) }
                continue
            }
            let facts = await connection.facts
            idle.append(
                (id, connection, await connection.lastActivityAt, facts.resumeSession || facts.loadSession))
        }
        idle.sort { $0.lastActivityAt < $1.lastActivityAt }
        let spare = idle.count { $0.reopens } - processPool
        var ended = 0
        for entry in idle {
            let overKeep = now.timeIntervalSince(entry.lastActivityAt) > processTTL
            let overPool = entry.reopens && ended < spare && agentQuestions[entry.id] == nil
            guard overKeep || overPool else { continue }
            guard openTurns[entry.id] == nil, agentConnections[entry.id] === entry.connection else { continue }
            if entry.reopens { ended += 1 }
            dropAgentConnection(entry.id)
        }
    }

    func liveTurnMessage(_ id: String) -> Message? {
        liveTurns[id]?.last { $0.role == .assistant }
    }

    /// A conversation at one moment: what is settled in it, the turn being written, and when it last
    /// changed.
    ///
    /// Taken in one step. A prompt is written down before its turn begins, so whoever takes the settled
    /// messages and then the turn can miss the prompt and have its answer. A client that hears of the
    /// prompt afterwards puts it last, and the answer stands above the words it answers for good.
    struct Moment: Sendable {
        let settled: [Message]
        let turn: [Message]
        let updatedAt: Date

        /// The messages, those of the turn being written after the settled ones.
        var messages: [Message] {
            guard !turn.isEmpty else { return settled }
            let held = Set(settled.map(\.id))
            return settled + turn.filter { !held.contains($0.id) }
        }

        /// The conversation as a client is to read it: with the messages of this moment, or those of the
        /// CLI's own file where that has gone on without this bridge, as it does when a turn is typed into
        /// a terminal.
        /// - Parameters:
        ///   - session: everything about the conversation but its messages, which may be older than this.
        ///   - file: what the file says and when it last said it, read before the moment was taken. A
        ///     prompt accepted since is newer than the file, and stands under the name it was published by.
        func reading(of session: Session, file: (messages: [Message], said: Date)?, whole: Bool) -> Session {
            var reading = session
            reading.messages = messages
            reading.updatedAt = updatedAt
            guard let file, turn.isEmpty, file.said > updatedAt.addingTimeInterval(SessionStore.fileSlack)
            else { return reading }
            let asides = settled.contains(where: Floor.isAside)
            let read = session.agent == nil ? Progress.read(file.messages) : file.messages
            let stored = whole ? settled : Array(settled.suffix(file.messages.count))
            reading.messages = asides
                ? Floor.woven(
                    SessionStore.named(Floor.cleaned(read), asPublishedIn: stored.filter { !Floor.isAside($0) }), with: stored)
                : SessionStore.named(read, asPublishedIn: stored)
            reading.updatedAt = file.said
            return reading
        }
    }

    /// How far the CLI's own file may sit past the store's date before it counts as having said more.
    static let fileSlack: TimeInterval = 2

    func moment(of id: String) -> Moment? {
        guard let session = sessions[id] else { return nil }
        return Moment(settled: session.messages, turn: liveTurns[id] ?? [], updatedAt: session.updatedAt)
    }

    private func mirrorLiveTurn(_ id: String, _ event: BridgeEvent) {
        switch event {
        case .messageUpserted(let message) where message.role == .assistant:
            guard settledTurnMessageIDs[id] != message.id else { return }
            mirrorUpsert(id, message)
        case .messageUpserted(let message) where Self.isSeam(message) || message.notice != nil:
            guard liveTurns[id] != nil || inFlight.contains(id) else { return }
            mirrorUpsert(id, message)
        case .partTextDelta(let messageID, let delta):
            mirrorEdit(id, messageID) { message in
                if case .text(let existing) = message.parts.last {
                    message.parts[message.parts.count - 1] = .text(existing + delta)
                } else {
                    message.parts.append(.text(delta))
                }
            }
        case .toolUpserted(let messageID, let tool):
            mirrorEdit(id, messageID) { message in
                let index = message.parts.firstIndex { part in
                    if case .tool(let call) = part { return call.id == tool.id }
                    return false
                }
                if let index {
                    message.parts[index] = .tool(tool)
                } else {
                    message.parts.append(.tool(tool))
                }
            }
        default:
            break
        }
    }

    private func mirrorUpsert(_ id: String, _ message: Message) {
        var turn = liveTurns[id] ?? []
        if let index = turn.firstIndex(where: { $0.id == message.id }) {
            turn[index] = message
        } else {
            turn.append(message)
        }
        liveTurns[id] = turn
    }

    private func mirrorEdit(_ id: String, _ messageID: String, _ change: (inout Message) -> Void) {
        guard var turn = liveTurns[id], let index = turn.firstIndex(where: { $0.id == messageID })
        else { return }
        change(&turn[index])
        liveTurns[id] = turn
    }

    /// The end of background work, seated on the stored call that started it.
    ///
    /// The report arrives in the middle of some later turn, so the call it names is nearly always
    /// in a message this store persisted turns ago — which is why the runner cannot finish the job
    /// on its own and hands the outcome here. A report for a call this bridge never saw matches
    /// nothing and is dropped; the same report twice writes the same value twice.
    ///
    /// It goes back out as ``BridgeEvent/toolUpserted(messageID:_:)`` rather than a case of its
    /// own: by the time the message is found there *is* a message id and a whole call to send, and
    /// every client already knows how to seat one. A new case would say the same thing in a word
    /// no client speaks yet.
    private func seatBackgroundOutcome(
        _ id: String, toolID: String, outcome: BackgroundOutcome
    ) {
        guard var session = sessions[id] else { return }
        for messageIndex in session.messages.indices {
            guard
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .tool(let call) = part { return call.id == toolID }
                    return false
                }), case .tool(var call) = session.messages[messageIndex].parts[partIndex]
            else { continue }
            call.background = outcome
            session.messages[messageIndex].parts[partIndex] = .tool(call)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(
                .toolUpserted(messageID: session.messages[messageIndex].id, call))
            return
        }
    }

    private var turnProcessIDs: [String: Int32] = [:]
    /// The process id of each conversation's process, kept across its turns: a turn the CLI starts
    /// by itself is on that process from its first line, and Stop reads the turn's process id to
    /// know the prompt has reached it.
    private var processPIDs: [String: (process: ObjectIdentifier, pid: Int32)] = [:]

    private func registerTurnProcess(_ id: String, pid: Int32) {
        turnProcessIDs[id] = pid
        guard journal.turns[id] != nil else { return }
        journal.turns[id]?.pid = pid
        journal.write(to: journalURL)
    }

    /// Links the real Claude session id onto a stored session as soon as the runner reports it
    /// (the stream's `init` event), so the session's own live transcript counts as claimed for the
    /// whole first turn instead of surfacing as a second, effort-less "discovered" card alongside it.
    /// Handles mid-conversation id rotation (compaction/resume mints a fresh transcript id): the
    /// superseded id is retained via ``setClaudeSessionID(_:on:)`` so its transcript stays claimed.
    private func linkClaudeSession(_ id: String, claudeSessionID sid: String) {
        if journal.turns[id]?.claudeSessionID != sid, journal.turns[id] != nil {
            journal.turns[id]?.claudeSessionID = sid
            journal.write(to: journalURL)
        }
        guard var session = sessions[id], session.claudeSessionID != sid else { return }
        let supersededTurnID = session.claudeSessionID ?? id
        if let held = runnerTurnClaudeIDs.removeValue(forKey: supersededTurnID) {
            runnerTurnClaudeIDs[sid, default: 0] += held
        }
        setClaudeSessionID(sid, on: &session)
        sessions[id] = session
        persist()
    }

    /// Repoints a session at a new resumable Claude id, preserving any id it
    /// replaces so the superseded (rotated/compacted) transcript stays claimed
    /// and never resurfaces as a duplicate discovered session.
    private func setClaudeSessionID(_ new: String?, on session: inout Session) {
        if let old = session.claudeSessionID, old != new {
            var priors = session.priorClaudeSessionIDs ?? []
            if !priors.contains(old) { priors.append(old) }
            session.priorClaudeSessionIDs = priors
        }
        session.claudeSessionID = new
    }

    /// Stops a turn this bridge is running by terminating its claude process and pauses the queue
    /// behind it; the runner's stream ends and the partial turn is persisted normally. Stop means
    /// stop: leaving the queue to drain would start a fresh turn the moment the one the user just
    /// killed ended, but what people queued is theirs to cancel, so the items stay until a new
    /// message, an enqueue or a resume lets the queue run again.
    ///
    /// The turn is interrupted the way the TUI's Escape does it, which keeps the process and the
    /// background work it carries; a process that does not answer the interrupt is terminated. A
    /// stop that lands before the turn's prompt was handed to the CLI, while it is still starting,
    /// is not sent to it: the launch sees the stop before it hands the prompt over and closes the
    /// turn instead. The interrupt used to fail on a process not yet running, or reach the CLI
    /// ahead of the prompt, and the prompt then ran to its end.
    func abortTurn(_ id: String, keepingPeers: Bool = false) -> (stopped: Bool, discarded: Int, paused: Bool) {
        if !keepingPeers, let peerStopped, sessions.peek(id)?.peers?.isEmpty == false {
            Task { await peerStopped(id) }
        }
        let discarded = pendingPrompts.removeValue(forKey: id)?.count ?? 0
        let stopping = openTurns[id] != nil || isAdoptedTurn(id) || floors[id] != nil
        let paused = (stopping || !(sharedQueues[id] ?? []).isEmpty) && pauseQueue(id)
        if journal.turns[id] != nil {
            journal.turns[id]?.queued = []
            if stopping { journal.turns[id]?.stopped = true }
            journal.write(to: journalURL)
        }
        guard stopping else { return (false, discarded, paused) }
        let stoppedTurn = openTurns[id]?.startedAt
        stoppedTurns.insert(id)
        let now = Date()
        if !followsAStop(id) { stoppedAt[id] = now }
        toCard { await $0.noteStopped(sessionID: id, now: now) }
        if let floor = floors[id] {
            if let guestHush { Task { await guestHush(id, floor.speaker.handle) } }
            return (true, discarded, paused)
        }
        if let connection = agentConnections[id] {
            agentTranslators[id]?.stopping = true
            let grace = abortGrace
            Task { [weak self] in
                await connection.cancel()
                try? await Task.sleep(for: .seconds(grace))
                await self?.endAgentTurnIfStillStopping(id, connection, turnStartedAt: stoppedTurn)
            }
            return (true, discarded, paused)
        }
        guard let process = processes[id] else {
            guard let pid = turnProcessIDs[id] else { return (false, discarded, paused) }
            kill(pid, SIGTERM)
            return (true, discarded, paused)
        }
        guard turnProcessIDs[id] != nil else { return (true, discarded, paused) }
        let grace = abortGrace
        Task { [weak self] in
            guard await process.interrupt() else {
                await process.terminate()
                return
            }
            try? await Task.sleep(for: .seconds(grace))
            await self?.endIfStillStopping(id, process, turnStartedAt: stoppedTurn)
        }
        return (true, discarded, paused)
    }

    /// A turn a CLI kept running across a restart of the bridge, adopted rather than opened here:
    /// it has no open turn of its own, only the process id it runs as, which Stop ends.
    private func isAdoptedTurn(_ id: String) -> Bool {
        openTurns[id] == nil && inFlight.contains(id) && turnProcessIDs[id] != nil
    }

    /// An interrupt the CLI accepted and then never closed the turn for — a tool it could not
    /// kill — is finished the hard way, so a stop that was pressed is a stop that happens. Only the
    /// turn that was stopped: one the person sent after the stop closed it runs on the same process
    /// and was killed by this timer ten seconds in.
    private func endIfStillStopping(
        _ id: String, _ process: ClaudeProcess, turnStartedAt stopped: Date?
    ) async {
        guard let open = openTurns[id], open.startedAt == stopped, processes[id] === process
        else { return }
        await process.terminate()
    }

    /// What a client draws: the items waiting, in arrival order, and whether draining is held back.
    func queueSnapshot(_ id: String) -> QueueSnapshot {
        QueueSnapshot(queue: (sharedQueues[id] ?? []).map(\.item), paused: pausedQueues.contains(id))
    }

    /// The snapshot a new subscriber is greeted with, or `nil` when there is nothing to say.
    func queueGreeting(_ id: String) -> QueueSnapshot? {
        let snapshot = queueSnapshot(id)
        return snapshot.queue.isEmpty && !snapshot.paused ? nil : snapshot
    }

    /// Tells the subscribers of every queue that came back from the journal that it is there, and
    /// paused. Run once the hub is wired, so the bridge-wide stream hears it too.
    private func announceRestoredQueues() {
        let restored = restoredQueueIDs
        restoredQueueIDs = []
        for id in restored { broadcaster(for: id).send(.queue(queueSnapshot(id))) }
    }

    /// Writes the session's queue to the journal and tells every client what it now holds.
    private func publishQueue(_ id: String) {
        if let items = sharedQueues[id], !items.isEmpty {
            journal.queues[id] = PersistedQueue(items: items, paused: pausedQueues.contains(id))
        } else {
            journal.queues[id] = nil
        }
        journal.write(to: journalURL)
        broadcaster(for: id).send(.queue(queueSnapshot(id)))
    }

    /// Holds the queue back. True when this call is what paused it.
    private func pauseQueue(_ id: String) -> Bool {
        guard pausedQueues.insert(id).inserted else { return false }
        publishQueue(id)
        return true
    }

    private static let startedMemory = 64

    private func rememberStarted(_ id: String, _ itemID: String) {
        var recent = startedQueueIDs[id] ?? []
        recent.append(itemID)
        startedQueueIDs[id] = Array(recent.suffix(Self.startedMemory))
    }

    private static func held(
        id: String, text: String, kind: String, model: String?, effort: String?,
        stored: [StoredAttachment]
    ) -> HeldQueueItem {
        HeldQueueItem(
            item: QueuedItem(
                id: id, text: text, kind: kind, model: model, effort: effort,
                attachments: stored.map {
                    QueueAttachment(
                        mime: $0.file.mime, filename: $0.file.filename ?? "", size: $0.size)
                },
                createdAt: Date()),
            files: stored.map(\.file))
    }

    private func removeFiles(of held: HeldQueueItem) {
        for file in held.files { SentClipKeep.remove(URL(fileURLWithPath: file.path)) }
    }

    /// Takes the first item off the queue, if the queue has one.
    private func popQueueHead(_ id: String) -> HeldQueueItem? {
        guard var queue = sharedQueues[id], !queue.isEmpty else { return nil }
        let head = queue.removeFirst()
        sharedQueues[id] = queue.isEmpty ? nil : queue
        publishQueue(id)
        return head
    }

    /// Starts a turn for an item that has left the queue. This is the moment its user message
    /// exists: the transcript only ever holds what has been sent to the model.
    private func startQueued(_ id: String, _ held: HeldQueueItem) {
        rememberStarted(id, held.item.id)
        handovers[id] = nil
        if let guests = held.item.to, !guests.isEmpty {
            let prompt = Self.prompt(held.item.text, files: held.files).trimmingCharacters(in: .whitespacesAndNewlines)
            if !openFloor(id, to: guests, display: held.item.text, prompt: prompt, files: held.files) { inFlight.remove(id) }
            return
        }
        guard recordUserMessage(id, display: held.item.text, files: held.files) else {
            inFlight.remove(id)
            return
        }
        inFlight.insert(id)
        startTurn(
            id,
            QueuedPrompt(
                prompt: Self.prompt(held.item.text, files: held.files).trimmingCharacters(
                    in: .whitespacesAndNewlines),
                displayPrompt: held.item.text, model: held.item.model, effort: held.item.effort))
    }

    /// Starts the head of the queue when nothing is running and nothing holds the queue back.
    private func drainQueueIfIdle(_ id: String) {
        guard !holdsMessages(id), !pausedQueues.contains(id), !isPending(id), sessions.contains(id),
            let head = popQueueHead(id)
        else { return }
        startQueued(id, head)
    }

    /// Queues a message behind the running turn, or starts it at once when nothing is running.
    /// Idempotent on the client's id: an item already queued, or one that already started, is
    /// answered with the current snapshot and changes nothing.
    func enqueue(_ id: String, request: EnqueueRequest) -> EnqueueOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        let itemID = request.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !itemID.isEmpty else { return .invalid("An item needs an id.") }
        let kind = request.kind ?? QueuedItem.promptKind
        guard kind == QueuedItem.promptKind || kind == QueuedItem.commandKind else {
            return .invalid("kind is prompt or command.")
        }
        if (sharedQueues[id] ?? []).contains(where: { $0.item.id == itemID }) {
            return .accepted(started: false, snapshot: queueSnapshot(id))
        }
        if startedQueueIDs[id]?.contains(itemID) == true {
            return .accepted(started: true, snapshot: queueSnapshot(id))
        }
        let attachments = request.attachments ?? []
        guard !request.text.isEmpty || !attachments.isEmpty else {
            return .invalid("An item needs text or an attachment.")
        }
        autoContinues[id] = 0
        cooldowns[id] = nil
        takeOver(id)
        let held = Self.held(
            id: itemID, text: request.text, kind: kind, model: request.model,
            effort: request.effort, stored: keepAttachments(attachments, sessionID: id))
        let wasPaused = pausedQueues.remove(id) != nil
        if !holdsMessages(id), (sharedQueues[id] ?? []).isEmpty {
            if wasPaused { publishQueue(id) }
            startQueued(id, held)
            return .accepted(started: true, snapshot: queueSnapshot(id))
        }
        sharedQueues[id, default: []].append(held)
        publishQueue(id)
        drainQueueIfIdle(id)
        return .accepted(started: false, snapshot: queueSnapshot(id))
    }

    /// Whether an item was already taken in under this id, in the queue or in a turn since.
    func knowsQueued(_ id: String, itemID: String) -> Bool {
        (sharedQueues[id] ?? []).contains { $0.item.id == itemID }
            || startedQueueIDs[id]?.contains(itemID) == true
    }

    /// Changes a queued item's words, model or effort. An item that has started, or is gone, can
    /// no longer be changed.
    func editQueued(_ id: String, itemID: String, request: EditQueuedRequest) -> QueueChangeOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        guard var queue = sharedQueues[id], let index = queue.firstIndex(where: { $0.item.id == itemID })
        else { return .alreadyStarted }
        if let text = request.text {
            queue[index].item.text = text
            queue[index].item.to = Self.stillSpokenTo(queue[index].item.to, in: text)
        }
        if let model = request.model { queue[index].item.model = model.isEmpty ? nil : model }
        if let effort = request.effort { queue[index].item.effort = effort.isEmpty ? nil : effort }
        sharedQueues[id] = queue
        publishQueue(id)
        return .changed(queueSnapshot(id))
    }

    /// The models a waiting message goes to once its words were rewritten: whoever they still call by
    /// `@handle`. With nobody left it is the conversation's own model's.
    static func stillSpokenTo(_ handles: [String]?, in words: String) -> [String]? {
        let called = Set(words.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { piece -> String? in
            guard piece.first == "@" else { return nil }
            return PeerRoster.handle(piece.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: ".:;!?")))
        })
        let left = handles?.filter(called.contains) ?? []
        return left.isEmpty ? nil : left
    }

    /// Takes an item out of the queue. Cancelling what is already gone is fine, so a retry is
    /// safe; cancelling what has started is not.
    func cancelQueued(_ id: String, itemID: String) -> QueueChangeOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        guard var queue = sharedQueues[id], let index = queue.firstIndex(where: { $0.item.id == itemID })
        else {
            return startedQueueIDs[id]?.contains(itemID) == true
                ? .alreadyStarted : .changed(queueSnapshot(id))
        }
        removeFiles(of: queue.remove(at: index))
        sharedQueues[id] = queue.isEmpty ? nil : queue
        publishQueue(id)
        return .changed(queueSnapshot(id))
    }

    /// Lets a held queue run again, starting its head when the session is idle.
    func resumeQueue(_ id: String) -> QueueChangeOutcome {
        guard sessions.contains(id) else { return .unknownSession }
        takeOver(id)
        if pausedQueues.remove(id) != nil { publishQueue(id) }
        drainQueueIfIdle(id)
        return .changed(queueSnapshot(id))
    }

    /// True while this bridge holds a turn slot for the session — including a prompt still waiting
    /// in its queue, which is why `/clear` consults it rather than the process table.
    func hasQueuedOrRunningTurn(_ id: String) -> Bool {
        inFlight.contains(id)
    }

    /// How many conversations have work in flight on this machine, counting a turn this bridge is
    /// running and a transcript somebody is growing in a terminal as one thing each.
    ///
    /// The two facts have to be unioned rather than picked between: a bridge-run turn whose single
    /// tool has been quiet for four minutes is invisible on disk, and a `claude` somebody started at
    /// the desk is invisible in here. A restart ends both.
    ///
    /// Background work a process is still carrying between turns counts too: nothing is being
    /// answered, but a restart would kill it all the same.
    func turnsInFlight(activeClaudeIDs: Set<String>) async -> Int {
        var busy = Set<String>()
        for id in inFlight { busy.insert(sessions.peek(id)?.claudeSessionID ?? id) }
        for (id, process) in processes where await !process.liveTasks.isEmpty {
            busy.insert(sessions.peek(id)?.claudeSessionID ?? id)
        }
        for id in carriedWork.keys {
            busy.insert(sessions.peek(id)?.claudeSessionID ?? id)
        }
        return busy.union(activeClaudeIDs).count
    }

    func hasRunnerTurnInFlight(claudeSessionID: String) -> Bool {
        runnerTurnClaudeIDs[claudeSessionID] != nil
    }

    /// True while this bridge's own runner is (or was, within the window)
    /// writing the session's transcript — used to tell our own transcript
    /// residue apart from an external process working in the session.
    func recentRunnerActivity(claudeSessionID: String, within seconds: TimeInterval) -> Bool {
        if runnerTurnClaudeIDs[claudeSessionID] != nil { return true }
        guard let finished = lastRunnerFinish[claudeSessionID] else { return false }
        return Date().timeIntervalSince(finished) < seconds
    }

    /// Whether a process this bridge holds carries background work on the transcript, or let the
    /// last of it go within the window. The agents and workflows such work runs write the
    /// transcript's sidecars long after the turn that started them closed, and those writes are
    /// this bridge's own; the transcript itself stays quiet until the CLI takes up the work's
    /// report in a turn of its own.
    func carriesWork(claudeSessionID: String, within seconds: TimeInterval) -> Bool {
        let carrying = carriedWork.keys.contains { id in
            (sessions.peek(id)?.claudeSessionID ?? id) == claudeSessionID
        }
        if carrying { return true }
        guard let ended = lastWorkEnd[claudeSessionID] else { return false }
        return Date().timeIntervalSince(ended) < seconds
    }

    private var lastRunnerFinish: [String: Date] = [:]

    /// Backfills a compacted turn's seam with the summary from the transcript. The runner's seam
    /// carries the numbers the CLI streamed, so it renders the moment it happens; the summary is
    /// in the boundary record alone, which the CLI flushes around the time the turn ends.
    private func fillCompaction(
        _ id: String, messageID: String, claudeSessionID: String?
    ) async {
        guard let claudeSessionID, let index else { return }
        for attempt in 0..<Self.compactionFillAttempts {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(700)) }
            guard let path = await index.path(for: claudeSessionID),
                let compaction = Compaction.lastRecorded(atPath: path), compaction.summary != nil
            else { continue }
            guard var session = sessions[id],
                let messageIndex = session.messages.firstIndex(where: { $0.id == messageID }),
                let partIndex = session.messages[messageIndex].parts.firstIndex(where: { part in
                    if case .compaction = part { return true }
                    return false
                })
            else { return }
            session.messages[messageIndex].parts[partIndex] = .compaction(compaction)
            sessions[id] = session
            persist()
            broadcaster(for: id).send(.messageUpserted(session.messages[messageIndex]))
            return
        }
    }

    /// The boundary record lands in the transcript around the time the turn ends, not before it.
    private static let compactionFillAttempts = 6

    /// Gives the conversation to whoever is next in it: the model the answer hands to, or what waits
    /// in its queue.
    private func goOn(_ id: String, handsTo: String?) {
        if let handsTo, pendingPrompts[id]?.isEmpty ?? true, let session = sessions.peek(id) {
            passFloor(id, from: ownSpeaker(session), to: handsTo)
        } else {
            handovers[id] = nil
            advanceQueue(id)
        }
    }

    private func finishTurn(
        _ id: String, outcome: ClaudeRunner.Outcome, turnClaudeID: String, startedAt: Date
    ) {
        let turnDuration = Date().timeIntervalSince(startedAt)
        turnProcessIDs[id] = nil
        let freed = stoppedTurns.contains(id)
            ? nil : ReliefMarks.shared.claim(WorkGroups.leafName(id), since: startedAt)
        let record = journal.turns[id]
        let resumed = sessions.peek(id)?.interruption
        clearJournal(id)
        liveTurns[id] = nil
        settledTurnMessageIDs[id] = outcome.messages.last { $0.role == .assistant }?.id
            ?? outcome.messages.last?.id
        releaseRunnerTurn(turnClaudeID)
        lastRunnerFinish[turnClaudeID] = Date()
        if let newID = outcome.claudeSessionID, newID != turnClaudeID {
            releaseRunnerTurn(newID)
            lastRunnerFinish[newID] = Date()
        }
        let answer = outcome.messages.filter { $0.role == .assistant }.map(Self.plainText)
            .joined(separator: "\n")
        var handsTo: String?
        defer {
            if let freed {
                handovers[id] = nil
                setAside(
                    id,
                    CutTurn(
                        turnID: record?.turnID ?? UUID().uuidString, prompt: resumed?.prompt ?? record?.displayPrompt ?? "",
                        startedAt: startedAt),
                    for: freed)
            } else {
                queueBackgroundContinuation(id, answer: answer)
                goOn(id, handsTo: handsTo)
            }
        }
        guard var session = sessions[id] else { return }
        for message in recordingFailure(id, in: outcome.messages) {
            if let existing = session.messages.firstIndex(where: { $0.id == message.id }) {
                session.messages[existing] = message
            } else {
                session.messages.append(message)
            }
        }
        setClaudeSessionID(outcome.claudeSessionID, on: &session)
        session.pendingFork = nil
        // A resumed turn that reaches its end is the interruption over. Clearing it only here — and
        // never when the resume is merely sent — means a bridge that dies again mid-resume comes
        // back still knowing the work was cut off.
        if session.interruption?.isResumed == true {
            session.interruption = nil
            broadcaster(for: id).send(.interrupted(nil))
        }
        if let cost = outcome.costUSD { session.lastCostUSD = cost }
        if let tokens = outcome.tokens { session.lastTokens = tokens }
        if session.agent != nil, session.agentWorked != nil || Self.isFirstTurn(of: session) {
            session.agentWorked = ((session.agentWorked ?? 0) + turnDuration).rounded()
        }
        session.updatedAt = Date()
        sessions[id] = session
        moveToFront(id)
        persist()
        maybeAutoTitle(id)
        if outcome.didCompact, let seam = outcome.messages.last(where: Self.isSeam) {
            let claudeID = session.claudeSessionID
            Task { await self.fillCompaction(id, messageID: seam.id, claudeSessionID: claudeID) }
        }
        let ending = Self.ending(of: outcome.messages)
        let failureText = failedMessages.removeValue(forKey: id)
        let wasStopped = stoppedTurns.contains(id)
        let wasFailed = failedTurns.contains(id)
        let closed = CardDetail.settled(
            ending: ending, stopped: stoppedTurns.remove(id) != nil,
            failed: failedTurns.remove(id) != nil)
        let settled = freed == nil ? closed : .interrupted
        let quiet = quietTurns.remove(id) != nil && !wasFailed && !wasStopped
            && Self.saysNothingNew(answer)
        if let observer = turnEndObserver {
            let note = TurnEndNote(
                answer: answer, failure: wasFailed ? (failureText ?? "") : nil, stopped: wasStopped,
                quiet: quiet)
            Task { await observer(id, note) }
        }
        if !wasStopped, !wasFailed, freed == nil { handsTo = nextToSpeak(id, after: nil, answer: answer) }
        guard handsTo == nil else { return }
        tellOfEnding(
            id, session: session, messages: outcome.messages, answer: answer, startedAt: startedAt, settled: settled,
            failure: wasFailed ? (failureText ?? "") : nil, quiet: quiet, goesOn: freed != nil)
    }

    /// Says that a turn ended, wherever somebody waits to hear it: the devices, the Live Activity
    /// and the stretch of work the turn belongs to.
    private func tellOfEnding(
        _ id: String, session: Session, messages: [Message], answer: String, startedAt: Date,
        settled: CardDetail, failure: String?, quiet: Bool, goesOn: Bool = false
    ) {
        let now = Date()
        let turnDuration = now.timeIntervalSince(startedAt)
        let toolCount = messages.flatMap(\.parts).count { part in
            if case .tool = part { return true }
            return false
        }
        let title = session.title
        let claudeID = session.claudeSessionID ?? id
        let index = self.index
        let ending = Self.ending(of: messages)
        if quiet {
            settleQuietly(id, messages: messages)
            work.workStopped(id, at: now)
            scheduleSettleCheck(id)
            return
        }
        let waitEnding = TurnWaitEnding(settled: settled)
        let text = NoticePush.lastAssistantText(in: messages).map { String($0.prefix(FinishedWork.sentAnswer)) }
        let prompt = NoticePush.lastUserPrompt(in: session.messages)
        let asked = prompt.map { String($0.prefix(FinishedWork.sentPrompt)) }
        lastEndings[id] = LastTurnEnding(
            ending: waitEnding, title: title, toolCount: toolCount, duration: turnDuration,
            lastMessageID: messages.last?.id, endedAt: now, text: text, prompt: asked)
        guard !goesOn else {
            toCard {
                await $0.endTurn(sessionID: id, toolCount: toolCount, ending: .interrupted, title: title, now: now)
            }
            return
        }
        let notice = NoticePush.additions(
            sessionID: id, messages: messages, settled: settled,
            duration: turnDuration, toolCount: toolCount,
            prompt: prompt, server: NoticePush.serverName, errorText: failure)
        noteEnding(
            id, began: startedAt, tools: toolCount,
            ending: PendingEnding(
                title: title, claudeID: claudeID, failed: notice.kind == .failed,
                ending: waitEnding, endedAt: now, lastMessageID: messages.last?.id,
                notice: notice, text: text, prompt: asked))
        toCard {
            await $0.endTurn(
                sessionID: id, toolCount: toolCount, ending: ending, title: title, now: now)
        }
        if notice.kind == .done, answeredAnotherChat(id) { return }
        Task {
            let goal = await index?.goal(for: claudeID)
            await devicePusher.pushTurnEnd(
                sessionID: id, title: title, toolCount: toolCount, failed: failure != nil,
                duration: turnDuration, goal: goal, notice: notice, occasion: .turnClosed,
                work: FinishedWork(title: title, messages: session.messages, since: startedAt))
        }
    }

    /// Whether the conversation's latest turn answered another chat rather than the person, who
    /// hears of it from the chat that asked. A question to them, or a failure, is still said.
    private func answeredAnotherChat(_ id: String) -> Bool {
        guard let asked = sessions.peek(id)?.messages.last(where: { $0.role == .user && $0.notice == nil })
        else { return false }
        return PeerChatAsk.isFromAnotherChat(Self.plainText(asked))
    }

    /// Files a closed turn under the stretch of work it belongs to. A turn that stopped to ask
    /// the person something ends the stretch there, because the answer is theirs to give; any
    /// other ending waits for the work to settle before the devices that want that hear of it.
    private func noteEnding(_ id: String, began: Date, tools: Int, ending: PendingEnding) {
        guard ending.notice.kind != .question else {
            work.waitsOnPerson(id)
            settleChecks[id] = nil
            return
        }
        work.turnEnded(id, began: began, tools: tools, ending: ending)
        scheduleSettleCheck(id)
    }

    /// Queues one more turn when the one that just ended left background work running.
    ///
    /// A headless `claude -p` is one process per turn, so a workflow or a background command still
    /// going when the turn's answer lands is killed with the process. The harness records the
    /// orphans and picks them up on the next prompt — which, without this, has to be a person
    /// noticing a session that looks finished and typing something. Sending that prompt here is
    /// what makes an unattended run actually unattended. It queues rather than starts: the turn
    /// slot is still held at this point and ``advanceQueue`` runs immediately after.
    private func queueBackgroundContinuation(_ id: String, answer: String = "") {
        guard pendingPrompts[id]?.isEmpty ?? true else { return }
        guard pausedQueues.contains(id) || (sharedQueues[id] ?? []).isEmpty else { return }
        guard let session = sessions[id] else { return }
        guard session.interruption == nil else { return }
        let attempts = autoContinues[id] ?? 0
        guard attempts < AutoContinue.limit else { return }
        if let lifts = Cooldown.resetsAt(answer) {
            waitOutCooldown(id, until: lifts)
            return
        }
        // A process that is still there carries its own background work and will start a turn
        // for it when it ends; the orphans this scan finds are only orphans once nothing is
        // running them.
        guard processes[id] == nil else {
            autoContinues[id] = 0
            return
        }
        let pending = BackgroundScan.pending(
            claudeSessionID: session.claudeSessionID,
            directory: session.directory ?? runner.workdir, projects: projectsDir)
        let fresh = pending.workflows.filter { handledOrphans[id]?[$0.id] != $0.progress }
        guard !fresh.isEmpty else {
            autoContinues[id] = 0
            return
        }
        for run in fresh { handledOrphans[id, default: [:]][run.id] = run.progress }
        autoContinues[id] = attempts + 1
        let pendingFresh = PendingBackground(workflows: fresh)
        let message = Message(
            id: UUID().uuidString, role: .user,
            parts: [.text(pendingFresh.reason + " Picking it back up.")], createdAt: Date())
        sessions[id]?.messages.append(message)
        broadcaster(for: id).send(.messageUpserted(message))
        pendingPrompts[id, default: []].append(
            QueuedPrompt(
                prompt: AutoContinue.prompt, displayPrompt: pendingFresh.reason + " Picking it back up.",
                model: nil, effort: nil))
    }

    /// Sleeps until the account has quota again, then picks the work back up.
    ///
    /// A turn that ends on the session limit has not failed at anything except timing, and the
    /// refusal says when the limit lifts. Queueing a continuation immediately would spend the
    /// whole cap discovering the limit is still there, so the wait is the fix; a person sending
    /// anything in the meantime takes the session back and this lets go of it.
    private func waitOutCooldown(_ id: String, until moment: Date) {
        guard cooldowns[id] == nil else { return }
        let generation = (autoContinues[id] ?? 0)
        cooldowns[id] = moment
        let notice = Cooldown.notice(moment)
        let message = Message(
            id: UUID().uuidString, role: .user, parts: [.text(notice)], createdAt: Date())
        sessions[id]?.messages.append(message)
        broadcaster(for: id).send(.messageUpserted(message))
        Task { [weak self] in
            let delay = max(0, moment.timeIntervalSinceNow + Cooldown.margin)
            try? await Task.sleep(for: .seconds(delay))
            await self?.cooldownLifted(id, generation: generation)
        }
    }

    private func cooldownLifted(_ id: String, generation: Int) {
        guard cooldowns[id] != nil, (autoContinues[id] ?? 0) == generation else { return }
        cooldowns[id] = nil
        guard !inFlight.contains(id), sessions.contains(id) else { return }
        autoContinues[id] = generation + 1
        inFlight.insert(id)
        startTurn(
            id,
            QueuedPrompt(
                prompt: AutoContinue.prompt, displayPrompt: AutoContinue.prompt, model: nil,
                effort: nil))
    }

    /// Starts whatever queued behind the turn that just ended, or gives the session's turn slot
    /// back. The session goes idle here rather than in ``ClaudeRunner``: the runner only knows its
    /// own process ended, and announcing idle with a prompt still queued drains every client's
    /// local queue into turns nobody asked for.
    private func advanceQueue(_ id: String) {
        if var queue = pendingPrompts[id], !queue.isEmpty {
            let next = queue.removeFirst()
            pendingPrompts[id] = queue.isEmpty ? nil : queue
            startTurn(id, next)
            return
        }
        pendingPrompts[id] = nil
        if !pausedQueues.contains(id), let head = popQueueHead(id) {
            startQueued(id, head)
            return
        }
        inFlight.remove(id)
        clearJournal(id)
        broadcaster(for: id).send(.status("idle"))
    }

    private func clearJournal(_ id: String) {
        guard journal.turns.removeValue(forKey: id) != nil else { return }
        journal.write(to: journalURL)
    }

    /// What a resume did with the briefing it composed.
    ///
    /// "Already picked up" is its own answer rather than a shade of "nothing to pick up": a client
    /// whose card raced the resume — a second press, or a card drawn before the broadcast landed —
    /// is not out of luck, it is out of date, and the two want opposite things done about the card.
    enum ResumeOutcome: Sendable, Equatable {
        case started
        case queued(position: Int)
        case alreadyResumed(Interruption)
        case noInterruption
        case unknownSession
    }

    /// What letting an interruption go found to let go of.
    enum DismissOutcome: Sendable, Equatable {
        case dismissed
        case noInterruption
        case unknownSession
    }

    /// The first thing this bridge does on the way back up: decide what became of every turn it had
    /// open when it stopped.
    ///
    /// The transcript is the authority, not the journal and not the process table — a turn that
    /// closed on disk finished, whether or not anything was alive to watch it, and a turn that
    /// never closed did not. Three outcomes, and every one of them says something: the answer is
    /// taken back out of the transcript and the queue behind it drains; or the child outlived us
    /// and is still working, in which case it is watched to its end rather than declared lost; or
    /// the work was cut off, which is a state with a name, a record of how far it got, and an offer
    /// to continue. What there is no longer is a fourth outcome where a conversation simply sits
    /// there looking finished.
    func recoverJournaledTurns() async {
        announceRestoredQueues()
        guard !journal.turns.isEmpty else { return }
        let bootedAt = MachineUptime.bootedAt()
        let records = journal.turns.values.sorted { $0.startedAt < $1.startedAt }
        for record in records {
            guard sessions.contains(record.sessionID) else {
                clearJournal(record.sessionID)
                continue
            }
            let claudeID = record.claudeSessionID ?? record.sessionID
            let path = await index?.path(for: claudeID)
            switch TurnRecovery.verdict(
                for: record, transcriptPath: path, bootedAt: bootedAt)
            {
            case .completed:
                await settleFromTranscript(record)
            case .stillRunning(let pid):
                adoptRunningTurn(record, pid: pid)
            case .interrupted:
                markInterrupted(record, transcriptPath: path)
            }
        }
    }

    /// Takes a finished turn back out of the transcript the CLI wrote while nothing was listening,
    /// then drains whatever was queued behind it. Those prompts were accepted and never started —
    /// nothing about them is half-done — so running them is what the session was already promised.
    /// Takes down a card whose resumed turn ended somewhere other than ``finishTurn``.
    ///
    /// A turn picked back up can finish while this bridge is not the thing watching it — the
    /// process outlived a restart, or the transcript closed and recovery read the answer off disk.
    /// Those paths clear the journal and the turn slot but used to leave the resumed record
    /// standing, so the card came back after the work it described was already over and every
    /// press of it was refused. The record is the promise that a decision is still owed; once the
    /// decision has been carried out, however the turn ended, the promise is kept.
    private func settleResumedInterruption(_ id: String) {
        guard sessions.peek(id)?.interruption?.isResumed == true else { return }
        sessions.edit(id) { $0.interruption = nil }
        persist()
        broadcaster(for: id).send(.interrupted(nil))
    }

    private func settleFromTranscript(_ record: TurnRecord) async {
        let id = record.sessionID
        let claudeID = record.claudeSessionID ?? id
        if let fresh = await index?.session(claudeID), !fresh.messages.isEmpty,
            var session = sessions[id]
        {
            let read = session.agent == nil ? Progress.read(fresh.messages) : fresh.messages
            let stored = session.messages
            session.messages = Floor.woven(
                Self.named(Floor.cleaned(read), asPublishedIn: stored.filter { !Floor.isAside($0) }), with: stored)
            if session.claudeSessionID == nil { session.claudeSessionID = claudeID }
            session.pendingFork = nil
            session.updatedAt = Date()
            sessions[id] = session
            moveToFront(id)
            persist()
            if let last = session.messages.last(where: { $0.role == .assistant }) {
                broadcaster(for: id).send(.messageUpserted(last))
            }
        }
        turnProcessIDs[id] = nil
        liveTurns[id] = nil
        clearJournal(id)
        settleResumedInterruption(id)
        if let session = sessions[id] {
            let answer = Array(session.messages.reversed().prefix { $0.role != .user }.reversed())
            let ending = Self.ending(of: answer)
            let title = session.title
            let now = Date()
            let toolCount = answer.flatMap(\.parts).count { part in
                if case .tool = part { return true }
                return false
            }
            let waitEnding = TurnWaitEnding(
                settled: CardDetail.settled(
                    ending: ending, stopped: record.stopped ?? false, failed: record.failed ?? false))
            lastEndings[id] = LastTurnEnding(
                ending: waitEnding, title: title, toolCount: toolCount,
                duration: now.timeIntervalSince(record.startedAt), lastMessageID: answer.last?.id,
                endedAt: now)
            let last = record.queued.isEmpty && (sharedQueues[id]?.isEmpty ?? true)
            toCard {
                await $0.endTurn(
                    sessionID: id, toolCount: nil, ending: ending, title: title, last: last, now: now)
            }
        }
        let owed = record.queued.map(QueuedPrompt.init)
        guard let first = owed.first else {
            inFlight.remove(id)
            drainQueueIfIdle(id)
            if !inFlight.contains(id) { broadcaster(for: id).send(.status("idle")) }
            return
        }
        inFlight.insert(id)
        pendingPrompts[id] = Array(owed.dropFirst())
        startTurn(id, first)
    }

    /// A claude that outlived the bridge. Its stdout died with us — the events of this turn are
    /// gone — but the work is not, and killing it to tidy up would throw away minutes of somebody's
    /// machine. The session says it is running, and the transcript is watched until the turn closes
    /// or the process goes.
    private func adoptRunningTurn(_ record: TurnRecord, pid: Int32) {
        let id = record.sessionID
        let claudeID = record.claudeSessionID ?? id
        inFlight.insert(id)
        turnProcessIDs[id] = pid
        retainRunnerTurn(claudeID)
        broadcaster(for: id).send(.status("running"))
        Task { await self.watchAdopted(record, pid: pid, claudeID: claudeID) }
    }

    /// How long an adopted turn is given before it is called interrupted regardless. Generous: a
    /// single overnight run is a real thing people do, and the process check ends the wait the
    /// moment it is actually over.
    private static let adoptedTurnDeadline: TimeInterval = 12 * 3_600

    private func watchAdopted(_ record: TurnRecord, pid: Int32, claudeID: String) async {
        let deadline = Date().addingTimeInterval(Self.adoptedTurnDeadline)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(5))
            let path = await index?.path(for: claudeID)
            if let path, TranscriptParser.isTurnClosed(atPath: path) {
                releaseRunnerTurn(claudeID)
                lastRunnerFinish[claudeID] = Date()
                await settleFromTranscript(record)
                return
            }
            guard ProcessProbe.isLiveClaude(pid) else {
                releaseRunnerTurn(claudeID)
                lastRunnerFinish[claudeID] = Date()
                let settled = await index?.path(for: claudeID)
                if let settled, TranscriptParser.isTurnClosed(atPath: settled) {
                    await settleFromTranscript(record)
                } else {
                    markInterrupted(record, transcriptPath: settled)
                }
                return
            }
        }
        releaseRunnerTurn(claudeID)
        markInterrupted(record, transcriptPath: await index?.path(for: claudeID))
    }

    private func markInterrupted(_ record: TurnRecord, transcriptPath: String?) {
        let id = record.sessionID
        let interruption = Interruption(
            turnID: record.turnID, prompt: record.displayPrompt, startedAt: record.startedAt,
            detectedAt: Date(), claudeSessionID: record.claudeSessionID,
            progress: TurnRecovery.progress(
                transcriptPath: transcriptPath, since: record.startedAt),
            queued: record.queued.map(\.displayPrompt), resumedAt: nil)
        turnProcessIDs[id] = nil
        liveTurns[id] = nil
        inFlight.remove(id)
        pendingPrompts[id] = nil
        clearJournal(id)
        guard var session = sessions[id] else { return }
        session.interruption = interruption
        session.updatedAt = Date()
        sessions[id] = session
        persist()
        let caster = broadcaster(for: id)
        caster.send(.interrupted(interruption))
        caster.send(.status("idle"))
        drainQueueIfIdle(id)
        tellInterrupted(id, interruption, session: session)
        guard session.autoResume ?? autoResumeDefault else { return }
        resumeInterrupted(id)
    }

    /// Says that a turn was cut off and waits for the person, wherever somebody waits to hear it.
    private func tellInterrupted(_ id: String, _ interruption: Interruption, session: Session) {
        let title = session.title
        let tools = interruption.progress.toolCount
        let duration = interruption.detectedAt.timeIntervalSince(interruption.startedAt)
        let now = Date()
        lastEndings[id] = LastTurnEnding(
            ending: .interrupted, title: title, toolCount: tools, duration: duration,
            lastMessageID: nil, endedAt: now)
        let notice = NoticePush.additions(
            sessionID: id, messages: [], settled: .interrupted, duration: duration,
            toolCount: tools, prompt: interruption.prompt,
            server: NoticePush.serverName)
        noteEnding(
            id, began: interruption.startedAt, tools: tools,
            ending: PendingEnding(
                title: title, claudeID: interruption.claudeSessionID ?? id, failed: true,
                ending: .interrupted, endedAt: now, lastMessageID: nil, notice: notice))
        toCard {
            await $0.endTurn(
                sessionID: id, toolCount: tools, ending: .interrupted, title: title, now: now)
        }
        Task {
            await devicePusher.pushTurnEnd(
                sessionID: id, title: title, toolCount: tools, failed: true,
                duration: duration, goal: nil, notice: notice, occasion: .turnClosed)
        }
    }

    func interruption(_ id: String) -> Interruption? { sessions.peek(id)?.interruption }

    /// Picks an interrupted turn back up.
    ///
    /// The prompt that goes out is a briefing, not the original words: the conversation is resumed
    /// so the model still has its own context, but what it does *not* have is any idea that it was
    /// cut off, or which of the things it started actually landed on disk. Re-sending the original
    /// would be a blind retry of work that may be half-done — the one outcome worth engineering
    /// against. What the person sees in their transcript is one line, because nobody typed the rest.
    @discardableResult
    func resumeInterrupted(_ id: String) -> ResumeOutcome {
        guard var session = sessions[id] else { return .unknownSession }
        guard var interruption = session.interruption else { return .noInterruption }
        guard !interruption.isResumed else { return .alreadyResumed(interruption) }
        interruption.resumedAt = Date()
        session.interruption = interruption
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.interrupted(interruption))
        let outcome = accept(
            id, display: Self.resumeDisplayText,
            runnerPrompt: ResumeBrief.compose(interruption), files: [],
            model: nil, effort: nil)
        switch outcome {
        case .started: return .started
        case .queued(let position): return .queued(position: position)
        case .unknownSession: return .unknownSession
        }
    }

    static let resumeDisplayText = "Continue the turn that was interrupted."

    /// Lets go of an interruption without continuing it — the work is no longer wanted, or was
    /// done by hand. The record goes; the transcript keeps whatever actually happened.
    @discardableResult
    func dismissInterruption(_ id: String) -> DismissOutcome {
        guard var session = sessions[id] else { return .unknownSession }
        guard let interruption = session.interruption else { return .noInterruption }
        session.interruption = nil
        session.memoryEndings = nil
        sessions[id] = session
        persist()
        broadcaster(for: id).send(.interrupted(nil))
        if interruption.pending != nil {
            reliefBriefs[id] = ResumeBrief.takenOver(interruption)
            drainQueueIfIdle(id)
        }
        return .dismissed
    }

    @discardableResult
    func setAutoResume(_ id: String, enabled: Bool) -> Bool {
        guard var session = sessions[id] else { return false }
        session.autoResume = enabled
        sessions[id] = session
        persist()
        return true
    }

    /// After the first completed turn (and after /clear), replace the prompt-derived title with a
    /// short model-written one, then every few messages look again at whether the topic has moved,
    /// renaming the chat and opening a chapter where it did. A person's rename pins the title but
    /// not the chapters: the topic can still move under a name the person chose, so the looks go
    /// on and only the chapters follow them. A schedule's conversation and one its agent names
    /// itself are never looked at. One look per conversation is out at a time.
    private func maybeAutoTitle(_ id: String) {
        guard let session = sessions[id], session.scheduleID == nil, session.horizonID == nil,
            !titlingInFlight.contains(id),
            let user = session.messages.last(where: \.isPrompt)
                .map(Self.plainText), !user.isEmpty,
            let assistant = session.messages.last(where: { $0.role == .assistant })
                .map(Self.plainText), !assistant.isEmpty
        else { return }
        let turn = session.messages.count(where: \.isPrompt)
        let binary = runner.claudePath
        let projects = projectsDir
        let opening = ChapterBook.opening(of: session)
        let first = opening?.user ?? user
        let firstAnswer = opening?.answer ?? assistant
        let anchor = opening?.id ?? session.messages.last(where: \.isPrompt)?.id
        if let agent = session.agent, let service = agentService,
            service.titlesItself(agent), let theirs = session.agentSessionID,
            session.customTitle != true
        {
            let hadTitle = session.agentTitled == true
            let seen = ownTitleSeen[id]
            titlingInFlight.insert(id)
            Task.detached { [weak self] in
                for attempt in 0..<Self.ownTitleAttempts {
                    if let snapshot = service.ownTitle(of: agent, sessionID: theirs),
                        seen == nil || snapshot.eventSeq > seen!
                    {
                        await self?.applyOwnAgentTitle(
                            id, title: snapshot.title, revision: snapshot.eventSeq,
                            turn: turn, anchor: anchor)
                        return
                    }
                    if attempt + 1 < Self.ownTitleAttempts {
                        try? await Task.sleep(for: .milliseconds(1_000))
                    }
                }
                if hadTitle {
                    await self?.clearTitling(id)
                    return
                }
                let title = await Titler.title(
                    binary: binary, projectsDir: projects, user: first, assistant: firstAnswer)
                await self?.applyAutoTitle(id, title: title, turn: turn, anchor: anchor)
            }
            return
        }
        guard session.agentTitled != true else { return }
        if session.customTitle != true, session.autoTitled != true {
            titlingInFlight.insert(id)
            Task.detached { [weak self] in
                let title = await Titler.title(
                    binary: binary, projectsDir: projects, user: first, assistant: firstAnswer)
                await self?.applyAutoTitle(id, title: title, turn: turn, anchor: anchor)
            }
        } else if Self.retitleDue(turn: turn, titledAt: session.titledAtTurn) {
            let current = session.chapters?.last?.title ?? session.title
            let shown = ChapterBook.recent(
                session.messages, since: session.titledAtTurn, through: turn)
            guard !shown.isEmpty else { return }
            let texts = shown.map { ChapterBook.text(of: $0.message) }
            let ids = shown.map(\.message.id)
            titlingInFlight.insert(id)
            Task.detached { [weak self] in
                let verdict = await Titler.revised(
                    binary: binary, projectsDir: projects, current: current,
                    prompts: texts, assistant: assistant)
                await self?.applyRevision(id, verdict: verdict, shown: ids, turn: turn)
            }
        }
    }

    static let retitleEvery = 3
    private static let ownTitleAttempts = 65

    private func applyOwnAgentTitle(
        _ id: String, title: String, revision: Int, turn: Int?, anchor: String?
    ) {
        ownTitleSeen[id] = revision
        applyAgentTitle(id, title: title, turn: turn, anchor: anchor)
    }

    private func clearTitling(_ id: String) {
        titlingInFlight.remove(id)
    }

    /// Whether enough of the person's messages have gone by since the title was last written or
    /// confirmed to ask again. A title the bridge wrote before it counted turns is asked about at
    /// the next turn that makes it due.
    static func retitleDue(turn: Int, titledAt: Int?) -> Bool {
        turn - (titledAt ?? 0) >= retitleEvery
    }

    /// Lands the first model title, unless the conversation it was written for is gone — cleared
    /// while the call ran — or someone else named it meanwhile.
    private func applyAutoTitle(_ id: String, title: String?, turn: Int, anchor: String?) {
        titlingInFlight.remove(id)
        guard let title, let session = sessions[id], session.customTitle != true,
            session.agentTitled != true,
            anchor.map({ anchor in session.messages.contains { $0.id == anchor } }) ?? true
        else { return }
        storeTitle(id, title, by: .model, autoTitled: true, titledAtTurn: turn)
    }

    /// Lands a look at the title. A failed look stamps nothing, so the next turn asks again; a KEEP
    /// stamps when the title was last looked at; a rename renames the current chapter, never one
    /// the person named; a move opens a chapter at the message the look named and sums up the one
    /// it closed. Under a title the person pinned only the chapters change. A look whose messages
    /// a clear took away, or that an older look overtook, is dropped.
    private func applyRevision(_ id: String, verdict: Titler.Verdict, shown: [String], turn: Int) {
        titlingInFlight.remove(id)
        guard var session = sessions[id], session.scheduleID == nil, session.agentTitled != true,
            let newest = shown.last, session.messages.contains(where: { $0.id == newest }),
            turn >= (session.titledAtTurn ?? 0)
        else { return }
        let pinned = session.customTitle == true
        switch verdict {
        case .failed:
            return
        case .kept:
            session.titledAtTurn = turn
            sessions[id] = session
            persist()
        case .renamed(let title):
            session.titledAtTurn = turn
            guard session.chapters?.last?.namedBy != .person else {
                sessions[id] = session
                persist()
                return
            }
            let prior = session.chapters?.last?.title ?? session.title
            let retitled = !pinned && session.title != title
            if !pinned { session.title = title }
            let rechaptered = ChapterBook.renamed(&session, to: title, by: .model, priorTitle: prior)
            sessions[id] = session
            persist()
            if rechaptered { publishChapters(id) }
            if retitled {
                toCard { await $0.retitle(sessionID: id, title: title) }
            }
        case .moved(let title, let start):
            session.titledAtTurn = turn
            guard shown.indices.contains(start - 1),
                let boundary = session.messages.first(where: { $0.id == shown[start - 1] })
            else {
                sessions[id] = session
                persist()
                return
            }
            let prior = session.chapters?.last?.title ?? session.title
            let retitled = !pinned && session.title != title
            if !pinned { session.title = title }
            let closed = ChapterBook.opened(&session, title: title, at: boundary, priorTitle: prior)
            if closed == nil, session.chapters?.last?.namedBy != .person {
                ChapterBook.renamed(&session, to: title, by: .model, priorTitle: prior)
            }
            sessions[id] = session
            publishChapters(id)
            if retitled {
                toCard { await $0.retitle(sessionID: id, title: title) }
            }
            if let closed { sumUp(id, closed: closed) }
        }
    }

    /// Writes the closed chapter's one-sentence gist in the background and puts it on the chapter
    /// it was written for. A failed call leaves the chapter without one; nothing retries.
    private func sumUp(_ id: String, closed index: Int) {
        guard let session = sessions[id], let chapter = session.chapters?[index],
            let input = ChapterBook.gistInput(session, closed: index)
        else { return }
        let binary = runner.claudePath
        let projects = projectsDir
        Task.detached { [weak self] in
            guard let gist = await Titler.gist(
                binary: binary, projectsDir: projects, title: chapter.title,
                prompts: input.prompts, answer: input.answer)
            else { return }
            await self?.applyGist(id, chapter: chapter, gist: gist)
        }
    }

    private func applyGist(_ id: String, chapter: Chapter, gist: String) {
        guard var session = sessions[id], ChapterBook.summed(&session, chapter: chapter, gist: gist)
        else { return }
        sessions[id] = session
        publishChapters(id)
    }

    /// Splits a conversation older than chapters into them, once, the first time it is read with
    /// enough history: the person's messages go to the titler, the chapters come back with what
    /// each closed one came to, and every client watching is handed them. A conversation that
    /// gains chapters of its own meanwhile keeps those.
    func backfillChaptersIfNeeded(_ id: String) {
        guard !backfillTried.contains(id), !titlingInFlight.contains(id),
            let session = sessions[id], session.chapters?.isEmpty ?? true,
            session.scheduleID == nil, session.horizonID == nil
        else { return }
        let shown = ChapterBook.backfillPrompts(session.messages)
        guard shown.count >= ChapterBook.backfillFloor else { return }
        backfillTried.insert(id)
        titlingInFlight.insert(id)
        let binary = runner.claudePath
        let projects = projectsDir
        let current = session.title
        let texts = shown.map { ChapterBook.text(of: $0.message) }
        Task.detached { [weak self] in
            let segments = await Titler.segments(
                binary: binary, projectsDir: projects, current: current, prompts: texts)
            await self?.applyBackfill(id, segments: segments, shown: shown)
        }
    }

    private func applyBackfill(
        _ id: String, segments: [Titler.Segment]?, shown: [(turn: Int, message: Message)]
    ) {
        titlingInFlight.remove(id)
        guard let segments, var session = sessions[id],
            let chapters = ChapterBook.backfilled(session, segments: segments, shown: shown)
        else { return }
        session.chapters = chapters
        sessions[id] = session
        publishChapters(id)
    }

    /// The conversation's chapters changed: the change is counted, written down at once, and every
    /// client watching is handed the whole list with its count.
    private func publishChapters(_ id: String) {
        guard var session = sessions[id] else { return }
        let revision = (session.chaptersRevision ?? 0) + 1
        session.chaptersRevision = revision
        sessions[id] = session
        persistNow()
        broadcaster(for: id).send(.chapters(session.chapters ?? [], revision: revision))
    }

    /// How a turn's own messages say it ended: on a question it is still waiting to have answered
    /// — the newest `AskUserQuestion` call has no result, which is exactly how the app reads a
    /// question out of a transcript — with nothing at all, or simply finished.
    static func ending(of messages: [Message]) -> TurnEnding {
        let answers = messages.filter { $0.role == .assistant }
        for message in answers.reversed() {
            for part in message.parts.reversed() {
                guard case .tool(let call) = part,
                    call.name.caseInsensitiveCompare("AskUserQuestion") == .orderedSame
                else { continue }
                if call.status == .running { return .question }
                return .finished
            }
        }
        return !answers.isEmpty && answers.allSatisfy(\.isBlank) ? .answerless : .finished
    }

    static func plainText(_ message: Message) -> String {
        message.parts.compactMap { part in
            if case .text(let value) = part { return value }
            return nil
        }.joined(separator: "\n")
    }

    private func moveToFront(_ id: String) {
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
    }

    /// Whether a turn runs at ultracode, which is what its Live Activity wears the rainbow for: the
    /// level asked for, or the word in the prompt. The word is the whole of it for a hosted agent,
    /// whose own plugin answers it and whose level is one of its model's, so a turn with opencode
    /// or Oh My Pi is read by exactly the rule a Claude Code turn is.
    static func runsUltracode(effort: String, prompt: String) -> Bool {
        effort == ultracodeEffort || invokesUltracode(prompt)
    }

    /// The CLI's own "ultracode" prompt keyword never fires in print mode — it only trusts
    /// interactive human input — so the bridge honours it instead: a prompt that says the word
    /// opts that one turn into workflow orchestration, exactly as it would in a terminal.
    static func invokesUltracode(_ prompt: String) -> Bool {
        guard spellsUltracode(prompt) else { return false }
        return prompt.range(of: #"(?i)\bultracode\b"#, options: .regularExpression) != nil
    }

    /// Whether the word's letters are in the prompt at all, by its bytes. The list asks this of
    /// every open chat once a second, and a search by pattern costs far more than the answer,
    /// which is nearly always no.
    private static func spellsUltracode(_ prompt: String) -> Bool {
        let word = Array("ultracode".utf8)
        var prompt = prompt
        return prompt.withUTF8 { bytes in
            guard bytes.count >= word.count else { return false }
            return (0...(bytes.count - word.count)).contains { start in
                word.indices.allSatisfy { bytes[start + $0] | 0x20 == word[$0] }
            }
        }
    }

    /// The effort a session is reported at, given what it is recorded as and what its transcript
    /// last answered at. Ultracode is a mode the CLI has no name for — it runs as `xhigh` plus a
    /// settings flag — so the transcript can only ever *confirm* it, never contradict it: an
    /// observed `xhigh` against a session recorded as ultracode is the same turn described in the
    /// only vocabulary the transcript has, and overwriting it there is what made a chat started in
    /// ultracode open as plain xhigh on another client. Any other observed level was chosen after
    /// the fact — `/effort` in a terminal — and wins.
    static func reconciledEffort(stored: String, observed: String?) -> String {
        guard let observed, !observed.isEmpty else { return stored }
        if stored == ultracodeEffort && observed == ultracodeRunsAs { return stored }
        return observed
    }

    static let ultracodeEffort = "ultracode"
    static let ultracodeRunsAs = "xhigh"

    /// A readable list title from a raw prompt: the first real line (slash
    /// commands and markup skipped), whitespace collapsed, cut at a word
    /// boundary, sentence-cased. The LLM titler replaces this after the
    /// first turn; this keeps the list sane in the meantime.
    static func deriveTitle(_ text: String, fallback: String = "New chat") -> String {
        let cleaned = text.replacingOccurrences(
            of: "<[^>]{1,80}>", with: " ", options: .regularExpression)
        let line = cleaned
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("/") }
        guard var title = line else { return fallback }
        title = title.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if title.count > 48 {
            let prefix = String(title.prefix(48))
            if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) > 24 {
                title = String(prefix[..<space]) + "…"
            } else {
                title = prefix + "…"
            }
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,:;–—-"))
        guard !title.isEmpty else { return fallback }
        return title.prefix(1).uppercased() + title.dropFirst()
    }

    private static func savedURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("saved.json")
    }

    private static func marksURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("marks.json")
    }

    /// Writes the ledger, and the older bookmark file beside it when the set of bookmarks moved.
    private func persistMarks(bookmarkedBefore: Set<String>? = nil) {
        marksDirty = false
        marks.write(to: Self.marksURL(for: storeURL))
        if let bookmarkedBefore, marks.savedIDs != bookmarkedBefore {
            marks.writeLegacySaved(to: Self.savedURL(for: storeURL))
        }
    }

    private static func hiddenURL(for storeURL: URL) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("hidden.json")
    }

    private static func loadHidden(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
            let ids = try? JSONCoding.decoder.decode([String].self, from: data)
        else { return [] }
        return Set(ids)
    }

    private func persistHidden() {
        let url = Self.hiddenURL(for: storeURL)
        guard let data = try? JSONCoding.encoder.encode(hiddenTranscripts.sorted()) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The index of the store, each conversation that has a file of its own left on the shelf.
    /// One without a file (written before the store was split) carries its messages in the index.
    private static func loadStored(from url: URL) -> (sessions: [Session], filed: Set<String>) {
        guard let index = StoreWriter.loadIndex(from: url) else { return ([], []) }
        let sessions = index.sessions.map { entry in
            var session = Titler.withoutLabels(entry)
            if !index.filed.contains(entry.id) { session.messages = healed(entry.messages, agent: entry.agent) }
            return session
        }
        return (sessions, index.filed)
    }

    /// Messages as an earlier bridge may have stored them, with what it got wrong put right.
    private static func healed(_ messages: [Message], agent: String?) -> [Message] {
        wakesMarked(dedupedByID(messages).map(seamAsSystem), agent: agent)
    }

    /// The lines of Claude Code that say what woke it, where they belong and nowhere else. Any other
    /// agent may write one turn as several messages, so there two in a row mean nothing.
    static func wakesMarked(_ messages: [Message], agent: String?) -> [Message] {
        agent == nil ? Progress.folded(messages) : messages
    }

    /// A seam an earlier bridge stored as the assistant's answer, moved to the role the transcript
    /// gives it — so the fold's copy pairs with it instead of standing beside it.
    private static func seamAsSystem(_ message: Message) -> Message {
        guard message.role == .assistant, isSeam(message) else { return message }
        var moved = message
        moved.role = .system
        return moved
    }

    /// A concurrent-turn race once persisted the same assembled message twice;
    /// heal any such duplicates on load, keeping the newest occurrence in place.
    /// The transcript's account of a conversation, wearing the names this bridge already published
    /// for it.
    ///
    /// A conversation has two records and they mint ids differently: a turn this bridge ran gives
    /// every message a store-minted id and streams it under that name, while the fold reads the
    /// CLI's own JSONL and takes each id from the line's uuid. Serving the fold's set wholesale
    /// therefore renames every message in the chat — the same words, a different name — and a
    /// client's identity for a message is its id. One that has just watched an answer arrive finds
    /// nothing in the new account by that name, keeps the copy it is holding as well, and shows the
    /// answer twice until some later read happens to agree with the one before it.
    ///
    /// So the transcript is authoritative about the conversation and the store about what each
    /// message is called. The two are walked together, and a disagreement is a gap rather than an
    /// ending: the fold routinely holds what the store never saw — a compaction seam, a turn typed
    /// into a terminal, an interrupted call the CLI re-wrote — and the store holds partials the
    /// fold has not caught up with. Stopping at the first such message used to hand every message
    /// after it back under the fold's names, which is how a finished answer arrived a second time
    /// at the end of nearly every turn in any conversation long enough to have one gap in it.
    ///
    /// A folded message the store's next message does not match looks ahead in the store for the
    /// message it is, but only on evidence that cannot be a coincidence — a tool call's own id, or
    /// words long enough to be an answer — because a wrong pairing renames a different message,
    /// which is worse than the duplicate it was avoiding. A folded message nothing matches keeps
    /// its own name: it is the only one there is.
    static func named(_ folded: [Message], asPublishedIn stored: [Message]) -> [Message] {
        var folded = folded
        var next = 0
        var settled = -1
        for index in folded.indices where next < stored.count {
            if folded[index].role == stored[next].role, pair(folded[index], stored[next], .inStep) {
                folded[index].id = stored[next].id
                next += 1
                settled = index
                continue
            }
            let horizon = min(stored.count, next + 1 + lookahead)
            guard next + 1 < horizon,
                let match = (next + 1..<horizon).first(where: {
                    stored[$0].role == folded[index].role && pair(folded[index], stored[$0], .anchor)
                })
            else { continue }
            folded[index].id = stored[match].id
            // What sits between the last settled pair and this anchor is a gap on at least one
            // side, and the messages just before an anchor are the ones most likely to be the same
            // on both — the prompt that asked for the answer the anchor is. Walking back from the
            // anchor recovers them on the evidence a pinned neighbour lends, which a short prompt
            // could never supply on its own.
            var back = index - 1
            var mirror = match - 1
            while back > settled, mirror >= next, folded[back].role == stored[mirror].role,
                pair(folded[back], stored[mirror], .backfill)
            {
                folded[back].id = stored[mirror].id
                back -= 1
                mirror -= 1
            }
            next = match + 1
            settled = index
        }
        return folded
    }

    /// How much a pairing has to prove. In step, two messages are the same unless they visibly
    /// differ; across a gap, only on evidence that cannot be a coincidence; and walking back from
    /// an anchor, on agreeing words of any length, because the anchor already pinned the place.
    private enum Evidence { case inStep, anchor, backfill }

    /// How far past a gap the store is searched for the message the fold is holding.
    private static let lookahead = 64

    /// The shortest run of words that identifies a message on its own.
    private static let anchorLength = 24

    /// Whether two accounts can be the same message. In step, the old rule holds: one of them says
    /// nothing, or one's words are how the other's begin — a partial the store recorded is an
    /// opening of the finished answer on disk, and a message of nothing but tool calls has no words
    /// on either side. Across a gap the bar is identity rather than compatibility: a shared tool
    /// call id, or agreeing words long enough to be an answer. Either way, two messages whose tool
    /// calls share no id are two different messages.
    private static func pair(_ folded: Message, _ stored: Message, _ evidence: Evidence) -> Bool {
        switch (seam(of: folded), seam(of: stored)) {
        case (nil, nil):
            break
        case (let left?, let right?):
            return evidence != .anchor
                || (left.tokensBefore != nil && left.tokensBefore == right.tokensBefore)
        default:
            return false
        }
        if folded.notice != nil || stored.notice != nil {
            guard folded.notice != nil, stored.notice != nil else { return false }
            return evidence != .anchor
        }
        let leftTools = toolIDs(of: folded)
        let rightTools = toolIDs(of: stored)
        if !leftTools.isEmpty, !rightTools.isEmpty {
            return !leftTools.isDisjoint(with: rightTools)
        }
        let left = words(of: folded)
        let right = words(of: stored)
        if left.isEmpty || right.isEmpty { return evidence == .inStep }
        let agree = left.hasPrefix(right) || right.hasPrefix(left)
        return agree && (evidence != .anchor || min(left.count, right.count) >= anchorLength)
    }

    /// A compaction seam is the same seam on both sides or nothing at all: in step it is the one
    /// message a wordless pairing can never mistake, and across a gap only the numbers it carries
    /// identify it. A seam is never a message with words, whatever the words say — the old rule
    /// took a wordless stored seam for whatever answer the fold held next, and renamed it.
    private static func seam(of message: Message) -> Compaction? {
        guard message.parts.count == 1, case .compaction(let value) = message.parts[0] else {
            return nil
        }
        return value
    }

    private static func isSeam(_ message: Message) -> Bool { seam(of: message) != nil }

    private static func toolIDs(of message: Message) -> Set<String> {
        Set(message.parts.compactMap { part in
            if case .tool(let call) = part { return call.id }
            return nil
        })
    }

    private static func words(of message: Message) -> String {
        message.parts.reduce(into: "") { text, part in
            if case .text(let value) = part { text += value }
        }
    }

    private static func dedupedByID(_ messages: [Message]) -> [Message] {
        var lastIndexByID: [String: Int] = [:]
        for (index, message) in messages.enumerated() { lastIndexByID[message.id] = index }
        guard lastIndexByID.count != messages.count else { return messages }
        return messages.enumerated().compactMap { index, message in
            lastIndexByID[message.id] == index ? message : nil
        }
    }

    /// Expands `~`, requires an existing absolute path; falls back to the
    /// global workdir (nil) rather than letting the claude process die on a
    /// bad cwd.
    private static func normalizedDirectory(_ raw: String?) -> String? {
        guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty
        else { return nil }
        if path.hasPrefix("~") {
            path = NSString(string: path).expandingTildeInPath
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return path
    }

    /// Marks the store dirty and lets one write cover the burst.
    ///
    /// The store is every message of every session in one file — tens of megabytes on a machine
    /// that has been running a while — and one turn rewrites it several times as it lands:
    /// accepting the prompt, closing the turn, titling it, settling it against the transcript.
    /// The cost of finishing a turn therefore scaled with every conversation the machine had ever
    /// held. What settles here is only the *content* of a turn, which the CLI's own transcript is
    /// the real record of and `recoverJournaledTurns` rebuilds from; anything that changes which
    /// sessions exist writes on the spot through ``persistNow``, because that is the fact another
    /// reader of this file — a restart, a second process — cannot reconstruct.
    private func persist() {
        pendingWrite = true
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settleSeconds))
            await self?.writeIfDirty()
        }
    }

    private static let settleSeconds = 2.0
    private var storeGeneration = 0
    /// A write was handed off the actor since the last one made on it, and may not have landed.
    private var writeInFlight = false
    private var pendingWrite = false
    private var persistTask: Task<Void, Never>?

    private func writeIfDirty() {
        persistTask = nil
        guard pendingWrite else { return }
        pendingWrite = false
        let snapshot = storeSnapshot()
        let writer = self.writer
        writeInFlight = true
        Task.detached(priority: .utility) { writer.write(snapshot) }
    }

    /// The store on disk before this call returns: a session created, adopted, forked, renamed,
    /// deleted or cleared is a fact the next reader of the file cannot infer from anywhere else.
    private func persistNow() {
        pendingWrite = true
        flush()
    }

    /// Everything owed, written on the spot. Also the way out at shutdown, so a write still running
    /// off the actor is waited for and superseded here: a process that exits under it keeps the
    /// file it had, which would be the store from before the last settle.
    func flush() {
        persistTask?.cancel()
        persistTask = nil
        guard pendingWrite || writeInFlight else { return }
        pendingWrite = false
        writeInFlight = false
        writeNow()
    }

    private func writeNow() {
        writer.write(storeSnapshot())
    }

    /// The sessions as they stand, numbered so that a write of an older snapshot that finishes
    /// late never replaces a newer one on disk.
    private func storeSnapshot() -> StoreSnapshot {
        storeGeneration += 1
        return StoreSnapshot(
            sessions: order.compactMap { sessions.peek($0) }, shelved: sessions.shelved,
            generation: storeGeneration)
    }
}

enum JSONCoding {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    /// The same encoding with its keys in one order. A validated answer is tagged by the digest of
    /// its bytes, and Foundation is free to write an object's keys in a different order each time,
    /// which would give one unchanged transcript a new tag on every read.
    static let stableEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

/// How a turn ended, as the scheduler reads it.
struct TurnEndNote: Sendable, Equatable {
    var answer: String
    /// The error the turn reported, when it failed.
    var failure: String?
    var stopped: Bool
    /// A scheduled run that answered it had nothing new.
    var quiet: Bool
}
