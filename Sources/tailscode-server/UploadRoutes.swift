import Foundation
import Hummingbird
import NIOCore

/// `POST /uploads`: what is about to be sent.
struct UploadRequest: Decodable, Sendable {
    let name: String
    let mime: String
    let size: Int
}

/// The answer to an upload that cannot be used: the sentence is for the person, the reason for the
/// client, which begins again when the upload is gone.
struct UploadRefused: Encodable, Sendable {
    let error: String
    let reason: String

    static let gone = UploadRefused(error: "That upload is no longer here.", reason: "upload_gone")

    static func response(_ error: any Error) -> Response {
        switch error {
        case UploadShelf.Refusal.unknown: return jsonResponse(gone, status: .gone)
        case UploadShelf.Refusal.noRoom:
            return jsonResponse(
                UploadRefused(error: "There is no room for it on that computer's disk.", reason: "no_room"),
                status: .init(code: 507, reasonPhrase: "Insufficient Storage"))
        case UploadShelf.Refusal.badRequest(let words):
            return jsonResponse(UploadRefused(error: words, reason: "bad_request"), status: .badRequest)
        default:
            return jsonResponse(UploadRefused(error: "\(error)", reason: "failed"), status: .internalServerError)
        }
    }
}

/// `/uploads`: a large file in chunks, sent while the message is still being written and then only
/// named by it (`SendAttachment.upload`).
func registerUploadRoutes(_ router: Router<BridgeRequestContext>, uploads: UploadShelf) {
    router.post("uploads") { request, _ in
        guard let body = try? await decodeBody(UploadRequest.self, request) else {
            return jsonResponse(["error": "bad request"], status: .badRequest)
        }
        do {
            return jsonResponse(try uploads.open(name: body.name, mime: body.mime, size: body.size))
        } catch {
            return UploadRefused.response(error)
        }
    }

    router.get("uploads/:id") { _, context in
        do {
            return jsonResponse(try uploads.state(context.parameters.get("id") ?? ""))
        } catch {
            return UploadRefused.response(error)
        }
    }

    router.put("uploads/:id/:chunk") { request, context in
        let bytes = try await request.body.collect(upTo: 4 << 20)
        do {
            let state = try bytes.withUnsafeReadableBytes {
                try uploads.write(
                    context.parameters.get("id") ?? "", chunk: Int(context.parameters.get("chunk") ?? "") ?? -1,
                    bytes: $0)
            }
            return jsonResponse(["left": state.missing.count])
        } catch {
            return UploadRefused.response(error)
        }
    }

    router.delete("uploads/:id") { _, context in
        uploads.drop(context.parameters.get("id") ?? "")
        return jsonResponse(["ok": true])
    }
}
