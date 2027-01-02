import Foundation
import Hummingbird
import TerminalHost
import TranscriptKit

func env(_ key: String, _ fallback: String) -> String {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback
}

/// Refuses to start when the server would hand out an unauthenticated bypass-permissions Claude:
/// in that configuration any client that can reach the port can run arbitrary commands as this user.
/// A tailnet gate that answered at startup counts as authentication — every peer it does not
/// recognise is refused — so a password is one of two ways to lock the door, not the only one.
func enforceFailClosedStartup(password: String, permissionMode: String, tailnetGate: Bool) {
    guard password.isEmpty, !tailnetGate, permissionMode == "bypassPermissions" else { return }
    FileHandle.standardError.write(
        Data(
            """
            tailscode-server: refusing to start.

            BRIDGE_PASSWORD is empty, tailscaled did not answer, and
            BRIDGE_PERMISSION=bypassPermissions (the default). In this mode Claude runs with
            --dangerously-skip-permissions, so any client that can reach this server can
            execute arbitrary shell commands as this user, with no authentication.

            Fix one of:
              1. Set BRIDGE_PASSWORD to a secret. Clients authenticate with HTTP Basic auth
                 (username "claude").
              2. Run this machine on a tailnet: peers signed in as the same Tailscale user
                 are admitted by identity (BRIDGE_TAILNET_AUTH, default same-user).
              3. Set BRIDGE_PERMISSION=default so Claude keeps its normal permission prompts.

            """.utf8))
    exit(1)
}

/// Notices external sessions going idle even when no SSE subscriber is attached
/// (the watcher's in-tail idle detection only runs while someone is streaming):
/// sweeps transcript activity and, on the active-to-idle edge, triggers the
/// coalesced silent usage push.
func startExternalIdleSweep(index: TranscriptIndex, store: SessionStore) {
    Task {
        var wasActive = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(20))
            let active = await index.anyActivity(within: 30)
            if wasActive, !active {
                await store.devicePusher.noteExternalIdle()
            }
            wasActive = active
        }
    }
}

MemoryRelief.tuneAllocator()
if WorkEntry.isRequest(CommandLine.arguments) { WorkEntry.run() }

if BridgeVersion.isVersionRequest(CommandLine.arguments) {
    print(BridgeVersion.versionLine())
    exit(0)
}

if PairingCommand.isRequest(CommandLine.arguments) {
    let options = Array(CommandLine.arguments.dropFirst(2))
    let calls = PairingCommand.isForAPerson(options) ? await PairingCommand.callPhones(.live) : false
    let outcome = PairingCommand.run(arguments: options, context: .live, callsPhones: calls)
    FileHandle.standardOutput.write(Data(outcome.stdout.utf8))
    FileHandle.standardError.write(Data(outcome.stderr.utf8))
    exit(outcome.status)
}

if ClipCommand.isRequest(CommandLine.arguments) {
    let outcome = ClipCommand.run(arguments: CommandLine.arguments)
    FileHandle.standardOutput.write(Data(outcome.stdout.utf8))
    FileHandle.standardError.write(Data(outcome.stderr.utf8))
    exit(outcome.status)
}

if InstallMoveCommand.isRequest(CommandLine.arguments) {
    exit(await InstallMoveCommand.run(home: FileManager.default.homeDirectoryForCurrentUser.path))
}

if LaunchAgentSettingsCommand.isRequest(CommandLine.arguments) {
    exit(LaunchAgentSettingsCommand.run(arguments: CommandLine.arguments))
}

if LinkCommand.isRequest(CommandLine.arguments) {
    exit(await LinkCommand.run(arguments: Array(CommandLine.arguments.dropFirst(2)), context: .live))
}

if PeersMCP.isRequest(CommandLine.arguments) { PeersMCP.run(arguments: CommandLine.arguments) }

if let unknown = BridgeVersion.unknownCommand(CommandLine.arguments) {
    FileHandle.standardError.write(
        Data("\(ServerIdentity.program): unknown command \"\(unknown)\". Started with no arguments it serves; --version prints the version; pair prints the link and code for the app; link lets this server read files from another of yours; rename-install moves an install made as \(ServerIdentity.Former.program) to this name.\n".utf8))
    exit(2)
}

// A prompt written to a CLI that has just exited must come back as an error, not take the bridge
// down with it.
signal(SIGPIPE, SIG_IGN)

let home = FileManager.default.homeDirectoryForCurrentUser.path
await InstallMoveHandOver.atStartup(home: home)
if ServiceSettings.bringUpToDate(home: home, stateDirectory: ServerIdentity.homeFolder(home: home)) {
    exit(0)
}
await LaunchAgentSettings.atStartup(home: home, stateDirectory: ServerIdentity.homeFolder(home: home))
let workGroups = WorkGroups.arrange()
let port = Int(env("BRIDGE_PORT", "4098")) ?? 4098
let bindAddress = env("BRIDGE_BIND", "127.0.0.1")
let password = env("BRIDGE_PASSWORD", "")
let workdir = env("BRIDGE_WORKDIR", "\(home)/agentapi-workdir")
let claude = ClaudeProgram(
    named: env("BRIDGE_CLAUDE", ""), home: home,
    note: URL(fileURLWithPath: ServerIdentity.stateDirectory(home: home)).appendingPathComponent("claude-path"))
let machineDefaults = MachineDefaults(
    modelOverride: ProcessInfo.processInfo.environment["BRIDGE_MODEL"].flatMap {
        $0.isEmpty ? nil : $0
    },
    effortOverride: ProcessInfo.processInfo.environment["BRIDGE_EFFORT"].flatMap {
        $0.isEmpty ? nil : $0
    },
    home: home)
let storeURL = URL(fileURLWithPath: env("BRIDGE_STORE", "\(ServerIdentity.homeFolder(home: home))/sessions.json"))
let cores = CoreService(file: storeURL.deletingLastPathComponent().appendingPathComponent("cores.json"))
await cores.start()
let permissionMode = env("BRIDGE_PERMISSION", "bypassPermissions")
let projectsDir = env("BRIDGE_PROJECTS", "\(ClaudeFolder.path(home: home))/projects")

Watchdog.shared.start(
    Watchdog.Settings(
        port: port, address: bindAddress, password: password,
        limit: Watchdog.Settings.limit(environment: ProcessInfo.processInfo.environment),
        stateDirectory: storeURL.deletingLastPathComponent().path))

let tailnetPolicy = TailnetPolicy.parse(ProcessInfo.processInfo.environment["BRIDGE_TAILNET_AUTH"])
let tailscaleCLI = TailnetGate.locateCLI(override: env("BRIDGE_TAILSCALE", ""))
let tailnetReady = TailnetGate.probe(policy: tailnetPolicy, cli: tailscaleCLI)
enforceFailClosedStartup(
    password: password, permissionMode: permissionMode, tailnetGate: tailnetReady)

/// Read before anything can rewrite it. The stamp names the build that produced *this* process, and
/// an update landing later replaces the file — so a lazy first read halfway through the day would
/// hand back the version of a binary nobody has started yet, which is the one thing it exists to
/// prevent saying.
_ = BridgeVersion.running

/// Stamped now, for the same reason. A static is set the first time something reads it, and the
/// first thing to read this one used to be the first update check — two minutes after launch, or
/// whenever a client asked. A build landing within a minute after that looked no newer than the
/// process, so the bridge refused the restart it owed, saying it already ran the build in its
/// checkout.
_ = UpdateService.processStarted

try? FileManager.default.createDirectory(
    at: URL(fileURLWithPath: workdir), withIntermediateDirectories: true)

let apnsKeyPath = env("BRIDGE_APNS_KEY", "")
let apnsClient: APNSClient? = {
    guard !apnsKeyPath.isEmpty,
        let pem = try? String(contentsOfFile: apnsKeyPath, encoding: .utf8)
    else { return nil }
    return APNSClient(config: APNSClient.Config(
        keyPEM: pem,
        keyID: env("BRIDGE_APNS_KEY_ID", ""),
        teamID: env("BRIDGE_APNS_TEAM_ID", ""),
        topic: env("BRIDGE_APNS_TOPIC", "com.guitaripod.tailscode.push-type.liveactivity")))
}()

let desks = DeskRegistry()
let uploadShelf = UploadShelf(
    root: storeURL.deletingLastPathComponent().appendingPathComponent("uploads", isDirectory: true))
let store = SessionStore(
    runner: ClaudeRunner(
        claude: claude, workdir: workdir, permissionMode: permissionMode,
        appendsClientNote: env("BRIDGE_CLIENT_NOTE", "1") != "0"),
    defaults: machineDefaults, storeURL: storeURL,
    projectsDir: projectsDir,
    pusher: LiveActivityPusher(
        client: apnsClient,
        activitiesURL: storeURL.deletingLastPathComponent()
            .appendingPathComponent("live-activities.json"),
        desks: desks),
    devicePusher: DevicePusher(
        client: apnsClient,
        devicesURL: storeURL.deletingLastPathComponent().appendingPathComponent("devices.json"),
        desks: desks),
    autoResumeDefault: env("BRIDGE_AUTO_RESUME", "0") == "1"
        || OwnEndings.owesResume(
            OwnEndings.read(stateDirectory: storeURL.deletingLastPathComponent().path))
        || OwnEndings.owesResume(
            ChosenRestarts.read(stateDirectory: storeURL.deletingLastPathComponent().path)),
    picksUpPending: PickUpJudge.quiet(environment: ProcessInfo.processInfo.environment) > 0,
    processTTL: Double(env("BRIDGE_PROCESS_TTL", "1800")) ?? 1800,
    processPool: Int(env("BRIDGE_PROCESS_POOL", "4")) ?? 4,
    launchTimeout: Double(env("BRIDGE_LAUNCH_TIMEOUT", "300")) ?? 300,
    turnSilenceTTL: Double(env("BRIDGE_TURN_SILENCE_TTL", "7200")) ?? 7200,
    stallWindow: Double(env("BRIDGE_STALL_WINDOW", "600")) ?? 600,
    uploads: uploadShelf)
await store.startReaper()
Task.detached {
    while true {
        await store.pulse()
        Watchdog.shared.beat()
        try? await Task.sleep(for: .seconds(2))
    }
}
Rehearsal.wedge(store)
let warden = workGroups.map { Warden(groups: $0) }
warden?.observe { event in Task { await store.workEnded(event) } }
warden?.start()

let router = Router(context: BridgeRequestContext.self)
let tailnetGate: TailnetGate? =
    tailnetPolicy == .off || tailscaleCLI == nil
    ? nil : TailnetGate(policy: tailnetPolicy, cli: tailscaleCLI)
let fileTickets = FileTickets()
let servedBytes = ServedBytes()
if !password.isEmpty || tailnetGate != nil {
    router.middlewares.add(
        AccessMiddleware(password: password, gate: tailnetGate, tickets: fileTickets))
}
router.middlewares.add(AnswerCompression<BridgeRequestContext>())
MadeMedia.keeper = PictureShelf.shared
let index = TranscriptIndex(
    root: URL(fileURLWithPath: projectsDir), defaults: machineDefaults,
    ledger: WorkedLedger(file: storeURL.deletingLastPathComponent().appendingPathComponent("worked.json")),
    owners: { LiveCLI.sessionsServed() })
let watcher = TranscriptWatcher(index: index, store: store)
let hub = Hub()
await store.attach(index: index)
let hubFeed = HubFeed(into: hub)
await store.installHubTap { id, event in hubFeed.publish(.session(id: id, event: event)) }
let answers = AnswerLedger()
let observer = ObserverLoop(index: index, store: store, hub: hub)
Task { await observer.run() }
Task { await hub.runHeartbeats() }
Task.detached {
    while true {
        try? await Task.sleep(for: .seconds(60))
        answers.letGo()
        if await index.dropIdleFolds() { MemoryRelief.returnFreedPages() }
    }
}
// Before anything is served: decide what became of every turn that was open when this process last
// stopped. A client that connects first would otherwise be told a cut-off conversation is idle.
let journaled = await store.journaledSessions()
await store.recoverJournaledTurns()
Task.detached { await runPickUps(store, warden: warden) }
await store.pusher.restore(journaled: journaled)
Task {
    await store.pusher.runClock(
        inFlight: { await store.sessionsInFlight() },
        atWorkElsewhere: { id in
            await index.hasTurnUnderWay((await store.record(id))?.claudeSessionID ?? id)
        })
}
let updater = UpdateService(stateDirectory: storeURL.deletingLastPathComponent())
var terminalPolicy = TerminalHall.Policy()
terminalPolicy.secrets = ["BRIDGE_PASSWORD", "BRIDGE_APNS_KEY", "BRIDGE_APNS_KEY_ID", "BRIDGE_APNS_TEAM_ID"]
let terminalHall = TerminalHall(policy: terminalPolicy)
let auth = AuthService(claude: claude, workdir: workdir)
let permissions = MachinePermissionService(home: home)
// What a restart would destroy, and what has to reach disk before one. Composed here because no
// single part of the bridge knows all of it, and answered as one value so the ticker that decides
// to restart and the barrier that performs it can never disagree.
await updater.attach(
    quiet: {
        MachineQuiet.read(
            turns: await store.turnsInFlight(
                activeClaudeIDs: await index.activeIDs(within: TranscriptIndex.activityWindow)),
            signingIn: await auth.isSigningIn(),
            swept: await observer.hasSwept,
            commands: terminalHall.busyCount())
    },
    settle: { await store.flush() })
await updater.resume()
await updater.startAutomation()
let stateDirectory = storeURL.deletingLastPathComponent()
let agentService = AgentService(home: home, stateDirectory: stateDirectory)
await agentService.observe {
    Task {
        await store.noteStandIn(await agentService.standInModel())
        await hub.publish(.machine(topic: "agents"))
    }
}
await store.attach(agents: agentService)
await store.noteStandIn(await agentService.standInModel())
let agentConversations = AgentConversations(
    agents: agentService, workdir: workdir, stateDirectory: stateDirectory)
await store.resolveAgentSessions { [agentConversations] id, agent in
    await agentConversations.sessionToResume(id, agent: agent)
}
await store.attach(agentHistory: { [agentConversations] id in
    await agentConversations.latestHistory(of: id)?.messages
})
await agentConversations.observeInheritedMarks { marks in await store.inheritMarks(marks) }
await observer.attach(conversations: agentConversations)
await observer.attach(
    hours: AgentHours(
        opencodeDatabase: OpencodeSpend.databasePath(home: home),
        ompSessions: OmpLibrary.sessionsDirectory(home: home, environment: ProcessInfo.processInfo.environment),
        stateDirectory: stateDirectory))
let projectIcons = ProjectIcons(home: home)
await observer.attach(
    placing: PlaceStamp(
        ledger: PlaceLedger(
            sources: .init(
                home: home, standing: [home, workdir, "\(home)/.omp-bridge/workdir"], claudeProjects: projectsDir,
                ompSessions: OmpLibrary.sessionsDirectory(home: home, environment: ProcessInfo.processInfo.environment),
                opencodeDatabase: OpencodeSpend.databasePath(home: home)),
            file: stateDirectory.appendingPathComponent("worked-places.json")),
        icons: projectIcons))
registerProjectRoutes(router, icons: projectIcons)
Task { await agentConversations.run() }
let scheduler = Scheduler(
    url: stateDirectory.appendingPathComponent("schedules.json"), store: store)
await scheduler.start()
let modelRefusals = ModelRefusals()
registerMachineRoutes(
    router, agents: agentService, conversations: agentConversations, scheduler: scheduler,
    cores: cores, refusals: modelRefusals)
registerRecoveryRoutes(router, groups: workGroups, warden: warden)
let sharedChoices = SharedChoiceStore(url: stateDirectory.appendingPathComponent("choices.json"))
await sharedChoices.observe { Task { await hub.publish(.machine(topic: "choices")) } }
registerChoiceRoutes(router, choices: sharedChoices)
let formerServers = FormerServerDesk.machine(home: home)
let formerRetirement = FormerServerRetirement(
    desk: formerServers, pulse: .machine(desk: formerServers),
    file: stateDirectory.appendingPathComponent("former-servers.json")
) { agent in
    await agentService.report().agents.contains { $0.id == agent && $0.added && $0.state == "ready" }
}
await formerRetirement.resume()
registerFormerServerRoutes(
    router, retirement: formerRetirement, pairing: FormerPairing(password: password, desk: formerServers))
let expertStore = ExpertStore(
    root: stateDirectory.appendingPathComponent("experts"), store: store, claude: claude)
await expertStore.observe { Task { await hub.publish(.machine(topic: "experts")) } }
await expertStore.observeGuardFlips { expert, item, _ in
    await store.devicePusher.pushGuardFlip(expertID: expert.id, expertName: expert.name, guardName: item.name)
}
let horizonStore = HorizonStore(
    root: stateDirectory.appendingPathComponent("horizons"), floor: SessionFloor(store: store))
await horizonStore.observe { Task { await hub.publish(.machine(topic: "horizons")) } }
await horizonStore.observeReports { await store.devicePusher.pushHorizon($0, round: $1) }
let peerMachine = PeerMachine.name(tailscale: tailscaleCLI)
let peerKeys = PeerKeys(stateDirectory: stateDirectory)
let peerHost = PeerHost(store: store, stateDirectory: stateDirectory, home: home)
await peerHost.attach(machine: peerMachine) { model in
    let agent = SessionStore.agentID(inModel: model) ?? model
    return (await agentService.runs(model), await agentService.name(of: agent))
}
let peerDesk = PeerDesk(store: store, host: peerHost, stateDirectory: stateDirectory, machine: peerMachine)
await peerHost.attach(
    door: ConversationDoor(store: store, index: index, conversations: agentConversations),
    waitsOnOthers: { session in await peerDesk.expectsMore(session) })
let peerBridge = "http://\(bindAddress == "0.0.0.0" || bindAddress == "::" ? "127.0.0.1" : bindAddress):\(port)"
let peerExecutable = Bundle.main.executablePath ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
await store.attach(
    peerTools: { session in
        PeersMCP.Launch(
            executable: peerExecutable, bridge: peerBridge, session: session,
            token: await peerKeys.leadToken(for: session))
    },
    machine: peerMachine,
    sent: { session in await peerDesk.personSent(session) },
    carry: { session in await peerDesk.carried(session) },
    stopped: { session in _ = await peerDesk.leadStopped(session) },
    gone: { session in await peerDesk.leadDeleted(session, keys: peerKeys) },
    speak: { session, handle, prompt in await peerDesk.speak(session, handle: handle, prompt: prompt) },
    hush: { session, handle in await peerDesk.stopGuest(session, handle: handle) })
await peerDesk.onCards { session, peers in
    let claudeID = (await store.record(session))?.claudeSessionID ?? session
    let native = await index.subagents(for: claudeID).filter { $0.peer == nil }
    await hub.publish(.agents(sessionID: session, agents: native + peers))
}
await observer.attach(peerCards: { session in await peerDesk.cards(session) })
await peerDesk.resume()
registerPeerRoutes(router, desk: peerDesk, host: peerHost, keys: peerKeys, store: store, machine: peerMachine)
await store.observeTurnEnds { id, note in
    await scheduler.turnEnded(id, note)
    await expertStore.turnEnded(id)
    await horizonStore.turnEnded(id, note)
    await peerHost.turnEnded(id, note: note)
    if let session = await store.record(id), let agent = session.agent {
        await modelRefusals.turnEnded(
            agent: agent, agentName: session.agentName ?? agent,
            model: SessionStore.agentModel(inModel: session.model), failure: note.failure,
            stopped: note.stopped)
    }
    await peerDesk.leadTurnEnded(id)
}
await expertStore.watches { id in await scheduler.watches(of: id) }
await store.attach(briefs: { session, expert in await expertStore.briefFor(session: session, expertID: expert) })
await scheduler.observe {
    Task {
        await hub.publish(.machine(topic: "schedules"))
        await hub.publish(.machine(topic: "experts"))
    }
}
await expertStore.start()
registerExpertRoutes(router, experts: expertStore)
await horizonStore.start()
registerHorizonRoutes(
    router, horizons: horizonStore, author: HorizonAuthor { await ExpertAsk.ask(claudePath: claude.path, $0) })
registerTerminalRoutes(router, hall: terminalHall) { id in
    if let directory = await store.record(id)?.directory { return directory }
    return await index.session(id)?.directory
}
let fusion: Fusion? = {
    guard env("BRIDGE_FUSION", "1") != "0" else { return nil }
    let client = Fusion.makeClient()
    let linked = LinkedServers(stateDirectory: storeURL.deletingLastPathComponent())
    let seen = SeenServers(stateDirectory: storeURL.deletingLastPathComponent())
    let looksAround = tailnetPolicy != .off
    return Fusion(
        client: client,
        servers: FusedServers(
            port: port, linked: { linked.all() },
            neighbours: {
                guard looksAround, let tailscaleCLI else { return [] }
                return await Task.detached(priority: .userInitiated) {
                    TailnetNeighbour.own(statusJSON: Shell.data(tailscaleCLI, ["status", "--json"], timeout: 2))
                }.value
            },
            greet: { await Fusion.greet($0, client: client, within: Fusion.Patience().greeting) },
            seen: looksAround ? seen.all() : [], keep: { seen.write($0) }),
        gate: tailnetGate)
}()
let editLedger = EditLedger(root: URL(fileURLWithPath: projectsDir))
Task { await editLedger.warm() }
registerRoutes(
    router, store: store, index: index, watcher: watcher, updater: updater, auth: auth,
    permissions: permissions, hub: hub, observer: observer, defaults: machineDefaults, hasAuth: !password.isEmpty || tailnetGate != nil,
    projectsDir: projectsDir, tickets: fileTickets, fusion: fusion, served: servedBytes,
    downloads: DownloadCards(transport: apnsClient, served: servedBytes), uploads: uploadShelf, answers: answers, edits: editLedger,
    conversations: agentConversations, agents: agentService,
    waitMax: Double(env("BRIDGE_WAIT_MAX", "10800")) ?? 10800,
    peerCards: { session in await peerDesk.cards(session) },
    peerSteps: { session, agent in await peerDesk.steps(session, agentID: agent) })
let workLedger = WorkLedger(
    root: URL(fileURLWithPath: projectsDir),
    stateURL: storeURL.deletingLastPathComponent().appendingPathComponent("work-ledger.json"))
registerWorkRoutes(router, ledger: workLedger, store: store, index: index, observer: observer)
registerComposerPredictionRoutes(
    router, store: store, index: index, conversations: agentConversations,
    desk: ComposerPredictionDesk.fromEnvironment())
Task { await workLedger.warm() }
Task { await PlanSpend.shared.warm() }
let pullLedger = PullLedger(
    root: URL(fileURLWithPath: projectsDir),
    stateURL: storeURL.deletingLastPathComponent().appendingPathComponent("pull-requests.json"),
    asker: { PullScan.asker(home: NSHomeDirectory()) })
Task { await pullLedger.run { await store.notePullRequests($0) } }
startExternalIdleSweep(index: index, store: store)
await store.devicePusher.setNewsCheck { id, kind, since in
    await store.stillNews(id, kind: kind, since: since)
}
registerDeskRoutes(
    router, desks: desks, devices: store.devicePusher, cards: store.pusher,
    hasAuth: !password.isEmpty || tailnetGate != nil,
    waitMax: Double(env("BRIDGE_WAIT_MAX", "10800")) ?? 10800)
startHeldSweep(devices: store.devicePusher)
let pictures = PictureSetup(
    place: PictureSetup.Place(
        root: URL(
            fileURLWithPath: env("BRIDGE_PICTURES_DIR", stateDirectory.appendingPathComponent("picture-maker").path)),
        port: Int(env("BRIDGE_PICTURES_PORT", "8188")) ?? 8188, unit: env("BRIDGE_PICTURES_UNIT", "tailscode-pictures")),
    tailscale: tailscaleCLI, finished: { await store.devicePusher.pushPicturesReady($0) })
await pictures.resume()
registerSetupRoutes(router, pictures: pictures)
registerPhoneCallRoutes(router, calls: PhoneCalls.live(cli: tailscaleCLI))
registerUploadRoutes(router, uploads: uploadShelf)
startUploadSweep(uploadShelf, store: store)
registerRenderRoutes(router, waitMax: Double(env("BRIDGE_WAIT_MAX", "10800")) ?? 10800)

let app = Application(
    router: router,
    configuration: .init(address: .hostname(bindAddress, port: port), serverName: ServerIdentity.program))

/// What ending costs, paid in the order that matters: everything this process knows goes to disk
/// first, then the work is ended, all of it at once where it stands in a group of its own and one
/// process at a time elsewhere. The turns that were open stay in the journal, which is what the
/// next start reads to say they were interrupted.
@Sendable func farewell() async {
    await store.flush()
    if let workGroups {
        await store.letGoOfProcesses()
        workGroups.endAll()
    } else {
        await store.shutdownProcesses()
    }
    await store.flush()
}

StopRequest.answer(with: farewell)

print("\(ServerIdentity.program) listening on \(bindAddress):\(port) — workdir \(workdir), claude \(claude.isInstalled ? claude.path : "not found")")
do {
    try await app.runService()
    await farewell()
} catch {
    await farewell()
    throw error
}
