import Foundation
import HTTPTypes
import Hummingbird

/// The routes of the horizons this machine keeps: the goals themselves, the rounds that worked on
/// them, the notebook those rounds keep, and what the person says and answers in between.
func registerHorizonRoutes(_ router: Router<BridgeRequestContext>, horizons: HorizonStore, author: HorizonAuthor) {
    @Sendable func failure(_ error: Error) -> Response {
        let status: HTTPResponse.Status
        switch error {
        case HorizonError.unknown: status = .notFound
        case HorizonError.busy: status = .conflict
        default: status = .unprocessableContent
        }
        return jsonResponse(["error": String(describing: error)], status: status)
    }

    @Sendable func id(_ context: BridgeRequestContext) -> String { context.parameters.get("id") ?? "" }

    @Sendable func answering(_ work: () async throws -> HorizonView) async -> Response {
        do { return jsonResponse(try await work()) } catch { return failure(error) }
    }

    router.get("horizons") { _, _ in jsonResponse(await horizons.list()) }

    router.post("horizons") { request, _ in
        guard let draft = try? await decodeBody(HorizonDraft.self, request) else {
            return jsonResponse(["error": "goal required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await horizons.create(draft), status: .created)
        } catch {
            return failure(error)
        }
    }

    router.post("horizons/draft") { request, _ in
        guard let body = try? await decodeBody(HorizonDraftRequest.self, request) else {
            return jsonResponse(["error": "text required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await author.draft(body))
        } catch {
            return failure(error)
        }
    }

    router.post("horizons/measure") { request, _ in
        guard let body = try? await decodeBody(HorizonTrial.self, request) else {
            return jsonResponse(["error": "measure required"], status: .badRequest)
        }
        do {
            return jsonResponse(try await horizons.tryMeasure(body))
        } catch {
            return failure(error)
        }
    }

    router.get("horizons/:id") { _, context in
        guard let view = await horizons.get(id(context)) else { return failure(HorizonError.unknown) }
        return jsonResponse(view)
    }

    router.patch("horizons/:id") { request, context in
        guard let patch = try? await decodeBody(HorizonPatch.self, request) else {
            return jsonResponse(["error": "nothing to change"], status: .badRequest)
        }
        return await answering { try await horizons.update(id(context), patch) }
    }

    router.delete("horizons/:id") { _, context in
        guard await horizons.delete(id(context)) else { return failure(HorizonError.unknown) }
        return jsonResponse(["ok": true])
    }

    router.get("horizons/:id/rounds") { _, context in
        do {
            return jsonResponse(try await horizons.allRounds(id(context)))
        } catch {
            return failure(error)
        }
    }

    router.get("horizons/:id/notebook") { _, context in
        do {
            return jsonResponse(try await horizons.notebook(id(context)))
        } catch {
            return failure(error)
        }
    }

    router.post("horizons/:id/wake") { _, context in
        await answering { try await horizons.wake(id(context)) }
    }

    router.post("horizons/:id/measure") { _, context in
        await horizons.takeMeasure(id(context))
        guard let view = await horizons.get(id(context)) else { return failure(HorizonError.unknown) }
        return jsonResponse(view)
    }

    router.post("horizons/:id/notes") { request, context in
        guard let word = try? await decodeBody(HorizonWord.self, request) else {
            return jsonResponse(["error": "text required"], status: .badRequest)
        }
        return await answering { try await horizons.note(id(context), word) }
    }

    router.delete("horizons/:id/notes/:note") { _, context in
        await answering { try await horizons.takeBack(id(context), note: context.parameters.get("note") ?? "") }
    }

    router.post("horizons/:id/asks/:ask") { request, context in
        guard let given = try? await decodeBody(HorizonAnswer.self, request) else {
            return jsonResponse(["error": "answer required"], status: .badRequest)
        }
        return await answering {
            try await horizons.answer(id(context), ask: context.parameters.get("ask") ?? "", given)
        }
    }
}
