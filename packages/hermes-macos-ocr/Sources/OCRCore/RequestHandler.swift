import Foundation

public final class OCRRequestHandler: @unchecked Sendable {
    private let ocr: VisionOCR

    public init(ocr: VisionOCR = VisionOCR()) {
        self.ocr = ocr
    }

    public func handle(_ request: HTTPRequest) throws -> HTTPResponse {
        let target = try RequestTarget.parse(request.target)
        switch target.path {
        case "/health":
            guard request.method == "GET" else {
                throw methodNotAllowed(["GET"])
            }
            guard target.region == nil else {
                throw OCRServiceError(
                    status: 400,
                    code: "invalid_query",
                    message: "The health endpoint does not accept a region"
                )
            }
            return HTTPResponse.json(
                status: 200,
                reason: "OK",
                object: ["status": "ok"]
            )

        case "/ocr":
            guard request.method == "POST" else {
                throw methodNotAllowed(["POST"])
            }
            guard request.headers["content-length"] != nil, request.headers["content-length"] != "0" else {
                throw OCRServiceError(
                    status: 400,
                    code: "content_length_required",
                    message: "POST /ocr requires Content-Length and a non-empty image body"
                )
            }
            guard let rawContentType = request.headers["content-type"] else {
                throw OCRServiceError(
                    status: 415,
                    code: "content_type_required",
                    message: "POST /ocr requires Content-Type image/jpeg or image/png"
                )
            }
            let contentType = rawContentType
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard contentType == "image/jpeg" || contentType == "image/png" else {
                throw OCRServiceError(
                    status: 415,
                    code: "unsupported_media_type",
                    message: "Content-Type must be image/jpeg or image/png"
                )
            }
            let result = try ocr.recognize(
                data: request.body,
                contentType: contentType,
                region: target.region
            )
            return HTTPResponse.json(
                status: 200,
                reason: "OK",
                object: ["text": result.text, "confidence": result.confidence]
            )

        default:
            throw OCRServiceError(
                status: 404,
                code: "not_found",
                message: "No endpoint exists at \(target.path)"
            )
        }
    }

    private func methodNotAllowed(_ methods: [String]) -> OCRServiceError {
        OCRServiceError(
            status: 405,
            code: "method_not_allowed",
            message: "Allowed method: \(methods.joined(separator: ", "))"
        )
    }
}
