import Foundation
import HTTPTypes
import Hummingbird
import SetupKit

/// What this machine can be made to do and the jobs that make it so, on the wire every machine that
/// sets itself up speaks (`SetupKit`): `GET /setup` says what is there and what is missing, `POST
/// /setup/fix` starts one fix or answers 409 with the one that is running, and `/setup/jobs/:id` is
/// how far it has come, or stops it.
func registerSetupRoutes(_ router: Router<BridgeRequestContext>, pictures: PictureSetup) {
    @Sendable func answer<T: Encodable>(_ value: T, _ status: HTTPResponse.Status = .ok) -> Response {
        jsonResponse(value, status: status)
    }
    let gone = ["error": "no such job"]

    router.get("setup") { _, _ in answer([await pictures.report()]) }

    router.post("setup/fix") { request, _ in
        guard let ask = try? await decodeBody(SetupFixRequest.self, request), ask.fix == PictureSetup.fix else {
            return answer(["error": "no such fix"], .badRequest)
        }
        if let running = await pictures.job(), !running.state.isSettled { return answer(running, .conflict) }
        guard let job = await pictures.start() else {
            return answer(["error": "this machine cannot be set up"], .unprocessableContent)
        }
        return answer(job)
    }

    router.get("setup/jobs/:id") { _, context in
        guard let job = await pictures.job(), job.id == context.parameters.get("id") else {
            return answer(gone, .notFound)
        }
        return answer(job)
    }

    router.delete("setup/jobs/:id") { _, context in
        guard let job = await pictures.job(), job.id == context.parameters.get("id") else {
            return answer(gone, .notFound)
        }
        await pictures.cancel()
        return answer(["cancelled": true])
    }
}
