import Foundation
import HTTPTypes
import Hummingbird

struct AgentKeyRequest: Codable, Sendable {
    var env: String
    var value: String
}

struct AgentSignInRequest: Codable, Sendable {
    var method: String?
}

struct AgentSignInInput: Codable, Sendable {
    var text: String
}

struct AgentInstallRequest: Codable, Sendable {
    var id: String
}

/// The routes that are about the machine rather than one conversation: the ACP agents it hosts
/// beside Claude, the schedules it keeps, and the cores its work runs on.
func registerMachineRoutes(
    _ router: Router<BridgeRequestContext>, agents: AgentService, conversations: AgentConversations,
    scheduler: Scheduler, cores: CoreService, refusals: ModelRefusals = ModelRefusals()
) {
    @Sendable func failure(_ error: Error) -> Response {
        jsonResponse(["error": String(describing: error)], status: .unprocessableContent)
    }

    @Sendable func agentID(_ context: BridgeRequestContext) -> String {
        context.parameters.get("id") ?? ""
    }

    router.get("agents") { request, _ in
        let refresh = request.uri.queryParameters.get("refresh") == "1"
        return jsonResponse(await agents.report(refreshBrains: refresh))
    }

    router.get("agents/:id/commands") { _, context in
        jsonResponse(await agents.commands(agentID(context)))
    }

    router.get("agents/:id/former-ids") { _, context in
        jsonResponse(await conversations.formerIDs(of: agentID(context)))
    }

    router.get("agents/registry") { _, _ in
        jsonResponse(await agents.registryRows())
    }

    router.get("agents/models") { _, _ in
        jsonResponse(await refusals.annotate(await agents.modelRows()))
    }

    router.post("agents/install") { request, _ in
        guard let body = try? await decodeBody(AgentInstallRequest.self, request) else {
            return jsonResponse(["error": "id required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await agents.install(body.id))
        } catch {
            return failure(error)
        }
    }

    router.post("agents/:id/add") { _, context in
        do {
            return jsonResponse(try await agents.add(agentID(context)))
        } catch {
            return failure(error)
        }
    }

    router.post("agents/:id/remove") { _, context in
        await agents.remove(agentID(context))
        return jsonResponse(["ok": true])
    }

    router.post("agents/:id/check") { _, context in
        do {
            return jsonResponse(try await agents.check(agentID(context)))
        } catch {
            return failure(error)
        }
    }

    router.post("agents/:id/key") { request, context in
        guard let body = try? await decodeBody(AgentKeyRequest.self, request) else {
            return jsonResponse(["error": "env and value required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await agents.setKey(agentID(context), env: body.env, value: body.value))
        } catch {
            return failure(error)
        }
    }

    router.post("agents/:id/brain") { request, context in
        guard let body = try? await decodeBody(BrainRequest.self, request) else {
            return jsonResponse(["error": "kind required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await agents.setBrain(agentID(context), body))
        } catch {
            return failure(error)
        }
    }

    router.post("agents/:id/signin") { request, context in
        let body = try? await decodeBody(AgentSignInRequest.self, request)
        do {
            return jsonResponse(
                try await agents.startSignIn(agentID(context), method: body?.method ?? ""))
        } catch {
            return failure(error)
        }
    }

    router.get("agents/:id/signin") { _, context in
        guard let state = await agents.signInState(agentID(context)) else {
            return jsonResponse(["error": "No sign-in is running for this agent."], status: .notFound)
        }
        return jsonResponse(state)
    }

    router.post("agents/:id/signin/input") { request, context in
        guard let body = try? await decodeBody(AgentSignInInput.self, request) else {
            return jsonResponse(["error": "text required"], status: .badRequest)
        }
        await agents.signInInput(agentID(context), text: body.text)
        return jsonResponse(["ok": true])
    }

    router.post("agents/:id/signin/cancel") { _, context in
        await agents.cancelSignIn(agentID(context))
        return jsonResponse(["ok": true])
    }

    router.get("cores") { _, _ in
        jsonResponse(await cores.status())
    }

    /// Whether this server's work leaves the fast cores to the person, and how many fast cores it
    /// may borrow while they are here. The machine's setting, so every client reads back the same
    /// answer; either field alone changes only that one.
    router.post("cores/yield") { request, _ in
        guard let body = try? await decodeBody(CoreYieldRequest.self, request),
            body.enabled != nil || body.lend != nil
        else {
            return jsonResponse(
                ["error": "Say what to change: {\"enabled\": true, \"lend\": 0}"], status: .badRequest)
        }
        return jsonResponse(await cores.setYield(body.enabled, lend: body.lend))
    }

    /// The second switch: agents take every core while the person is away. Each field alone
    /// changes only that one; `after` snaps to the nearest of the offered times, `onLock` says
    /// whether a locked screen counts, `holds` whether a film or game keeping the screen awake
    /// counts as the person being here.
    router.post("cores/away") { request, _ in
        guard let body = try? await decodeBody(CoreAwayRequest.self, request) else {
            return jsonResponse(
                ["error": "Say what to change: {\"enabled\": true, \"after\": 300}"], status: .badRequest)
        }
        return jsonResponse(
            await cores.setAway(enabled: body.enabled, after: body.after, onLock: body.onLock, holds: body.holds))
    }

    /// Game mode: while a game Steam started runs, agents keep to the efficient cores whatever the
    /// other switches say, and go back where they were when it ends. On unless turned off.
    router.post("cores/game") { request, _ in
        guard let body = try? await decodeBody(CoreGameRequest.self, request) else {
            return jsonResponse(["error": "Say what to change: {\"enabled\": true}"], status: .badRequest)
        }
        return jsonResponse(await cores.setGame(body.enabled))
    }

    /// Times every core alone, a few seconds in all, and answers with the whole picture.
    router.post("cores/probe") { _, _ in
        jsonResponse(await cores.probe())
    }

    router.get("schedules") { _, _ in
        jsonResponse(await scheduler.list())
    }

    router.post("schedules") { request, _ in
        guard let draft = try? await decodeBody(ScheduleDraft.self, request) else {
            return jsonResponse(["error": "text and rule required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await scheduler.create(draft), status: .created)
        } catch {
            return failure(error)
        }
    }

    router.get("schedules/:id") { _, context in
        guard let schedule = await scheduler.schedule(context.parameters.get("id") ?? "") else {
            return jsonResponse(["error": ScheduleError.unknown.description], status: .notFound)
        }
        return jsonResponse(schedule)
    }

    router.patch("schedules/:id") { request, context in
        guard let patch = try? await decodeBody(SchedulePatch.self, request) else {
            return jsonResponse(["error": "nothing to change"], status: .badRequest)
        }
        do {
            return jsonResponse(try await scheduler.update(context.parameters.get("id") ?? "", patch))
        } catch ScheduleError.unknown {
            return jsonResponse(["error": ScheduleError.unknown.description], status: .notFound)
        } catch {
            return failure(error)
        }
    }

    router.delete("schedules/:id") { _, context in
        guard await scheduler.delete(context.parameters.get("id") ?? "") else {
            return jsonResponse(["error": ScheduleError.unknown.description], status: .notFound)
        }
        return jsonResponse(["ok": true])
    }

    router.post("schedules/:id/run") { _, context in
        do {
            return jsonResponse(try await scheduler.runNow(context.parameters.get("id") ?? ""))
        } catch ScheduleError.unknown {
            return jsonResponse(["error": ScheduleError.unknown.description], status: .notFound)
        } catch {
            return failure(error)
        }
    }
}
