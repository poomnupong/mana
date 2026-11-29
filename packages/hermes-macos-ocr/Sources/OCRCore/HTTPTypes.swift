import Foundation

public enum HTTPParseState {
    case needMore
    case request(HTTPRequest)
}

public struct HTTPRequest: Sendable {
    public let method: String
    public let target: String
    public let version: String
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        target: String,
        version: String,
        headers: [String: String],
        body: Data
    ) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    public let reason: String
    public let body: Data

    public init(status: Int, reason: String, body: Data) {
        self.status = status
        self.reason = reason
        self.body = body
    }

    public static func json(status: Int, reason: String, object: [String: Any]) -> HTTPResponse {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return HTTPResponse(status: status, reason: reason, body: data)
        } catch {
            return HTTPResponse(
                status: 500,
                reason: "Internal Server Error",
                body: Data(#"{"error":{"code":"json_encoding_failure","message":"Unable to encode JSON response"}}"#.utf8)
            )
        }
    }

    public static func error(_ error: OCRServiceError) -> HTTPResponse {
        json(
            status: error.status,
            reason: error.reason,
            object: [
                "error": [
                    "code": error.code,
                    "message": error.message
                ]
            ]
        )
    }

    public func encoded() -> Data {
        let headers = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
            "X-Content-Type-Options: nosniff",
            "",
            ""
        ].joined(separator: "\r\n")
        var result = Data(headers.utf8)
        result.append(body)
        return result
    }
}

public struct OCRServiceError: Error, Sendable, Equatable {
    public let status: Int
    public let reason: String
    public let code: String
    public let message: String

    public init(status: Int, code: String, message: String) {
        self.status = status
        self.code = code
        self.message = message
        switch status {
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 413: reason = "Content Too Large"
        case 415: reason = "Unsupported Media Type"
        case 500: reason = "Internal Server Error"
        default: reason = "Error"
        }
    }

    public static let malformedRequest = OCRServiceError(
        status: 400,
        code: "malformed_request",
        message: "Malformed HTTP request"
    )
}
