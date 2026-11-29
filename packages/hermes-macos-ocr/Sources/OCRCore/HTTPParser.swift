import Foundation

public final class HTTPRequestParser {
    public static let defaultMaximumBodyBytes = 32 * 1024 * 1024

    public static let defaultMaximumHeaderBytes = 16 * 1024
    private let maximumBodyBytes: Int
    private let maximumHeaderBytes: Int
    private var buffer = Data()
    private var completed = false

    public init(
        maximumBodyBytes: Int = HTTPRequestParser.defaultMaximumBodyBytes,
        maximumHeaderBytes: Int = HTTPRequestParser.defaultMaximumHeaderBytes
    ) {
        self.maximumBodyBytes = maximumBodyBytes
        self.maximumHeaderBytes = maximumHeaderBytes
    }

    public func append(_ bytes: Data) throws -> HTTPParseState {
        guard !completed else {
            throw OCRServiceError.malformedRequest
        }
        buffer.append(bytes)
        let separator = Data([13, 10, 13, 10])
        guard let headerBoundary = buffer.range(of: separator) else {
            if buffer.count > maximumHeaderBytes {
                throw OCRServiceError(
                    status: 400,
                    code: "headers_too_large",
                    message: "HTTP headers exceed the 16 KiB limit"
                )
            }
            return .needMore
        }

        guard headerBoundary.lowerBound <= maximumHeaderBytes else {
            throw OCRServiceError(
                status: 400,
                code: "headers_too_large",
                message: "HTTP headers exceed the 16 KiB limit"
            )
        }

        let headerData = buffer.subdata(in: 0..<headerBoundary.lowerBound)
        let header = try parseHeaders(headerData)
        let contentLength = try parseContentLength(from: header.headers)
        let bodyOffset = headerBoundary.upperBound
        let expectedLength = bodyOffset + contentLength

        if buffer.count < expectedLength {
            return .needMore
        }
        if buffer.count > expectedLength {
            throw OCRServiceError.malformedRequest
        }

        completed = true
        return .request(
            HTTPRequest(
                method: header.method,
                target: header.target,
                version: header.version,
                headers: header.headers,
                body: buffer.subdata(in: bodyOffset..<expectedLength)
            )
        )
    }

    private func parseHeaders(
        _ data: Data
    ) throws -> (method: String, target: String, version: String, headers: [String: String]) {
        guard let text = String(data: data, encoding: .isoLatin1) else {
            throw OCRServiceError.malformedRequest
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw OCRServiceError.malformedRequest
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard
            parts.count == 3,
            parts[0].unicodeScalars.allSatisfy({ isTokenCharacter($0) }),
            !parts[1].isEmpty,
            !parts[1].unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7f }),
            parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else {
            throw OCRServiceError.malformedRequest
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else {
                throw OCRServiceError.malformedRequest
            }
            let name = String(line[..<colon]).lowercased()
            let rawValue = String(line[line.index(after: colon)...])
            let value = rawValue.trimmingCharacters(in: .whitespaces)
            guard
                !name.isEmpty,
                name.unicodeScalars.allSatisfy({ isTokenCharacter($0) }),
                !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
            else {
                throw OCRServiceError.malformedRequest
            }
            if name == "content-length", headers[name] != nil {
                throw OCRServiceError(
                    status: 400,
                    code: "duplicate_content_length",
                    message: "Content-Length must appear exactly once"
                )
            }
            if headers[name] != nil {
                headers[name] = "\(headers[name]!), \(value)"
            } else {
                headers[name] = value
            }
        }

        return (
            method: String(parts[0]),
            target: String(parts[1]),
            version: String(parts[2]),
            headers: headers
        )
    }

    private func parseContentLength(from headers: [String: String]) throws -> Int {
        if headers["transfer-encoding"] != nil {
            throw OCRServiceError(
                status: 400,
                code: "transfer_encoding_unsupported",
                message: "Transfer-Encoding is not supported; send a Content-Length"
            )
        }
        guard let rawLength = headers["content-length"] else {
            return 0
        }
        guard
            !rawLength.isEmpty,
            rawLength.allSatisfy(\.isNumber),
            let contentLength = Int(rawLength)
        else {
            throw OCRServiceError(
                status: 400,
                code: "invalid_content_length",
                message: "Content-Length must be a decimal integer"
            )
        }
        guard contentLength <= maximumBodyBytes else {
            throw OCRServiceError(
                status: 413,
                code: "body_too_large",
                message: "Request body exceeds the \(maximumBodyBytes)-byte limit"
            )
        }
        return contentLength
    }

    private func isTokenCharacter(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x21, 0x23...0x27, 0x2a, 0x2b, 0x2d, 0x2e, 0x30...0x39,
             0x41...0x5a, 0x5e...0x7a, 0x7c, 0x7e:
            return true
        default:
            return false
        }
    }
}
