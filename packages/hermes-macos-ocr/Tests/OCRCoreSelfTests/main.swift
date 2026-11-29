import Foundation
import OCRCore

private enum SelfTestError: Error, CustomStringConvertible {
    case unexpectedState(String)

    var description: String {
        switch self {
        case .unexpectedState(let message):
            return message
        }
    }
}

private func test(_ name: String, _ body: () throws -> Void) throws {
    do {
        try body()
        print("PASS \(name)")
    } catch {
        FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
        throw error
    }
}

private func fail(_ message: String) throws -> Never {
    throw SelfTestError.unexpectedState(message)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        try fail(message)
    }
}

private func expectEqual<T: Equatable>(
    _ actual: @autoclosure () -> T,
    _ expected: @autoclosure () -> T,
    _ message: String
) throws {
    let actualValue = actual()
    let expectedValue = expected()
    if actualValue != expectedValue {
        try fail("\(message): got \(actualValue), expected \(expectedValue)")
    }
}

private func expectDouble(
    _ actual: Double,
    _ expected: Double,
    accuracy: Double,
    _ message: String
) throws {
    if abs(actual - expected) > accuracy {
        try fail("\(message): got \(actual), expected \(expected) ± \(accuracy)")
    }
}

private func expectServiceError(
    _ operation: () throws -> Void,
    validate: (OCRServiceError) throws -> Void
) throws {
    do {
        try operation()
    } catch let error as OCRServiceError {
        try validate(error)
        return
    } catch {
        try fail("Unexpected error: \(error)")
    }
    try fail("Expected an OCRServiceError")
}

private func runTests() throws {
try test("parses fragmented request and body by Content-Length") {
    let parser = HTTPRequestParser()
    let first = Data(
        "POST /ocr HTTP/1.1\r\nHost: mac\r\nContent-Type: image/png\r\nContent-Length: 4\r\n\r\nab".utf8
    )
    switch try parser.append(first) {
    case .needMore:
        break
    case .request:
        try fail("Body was incomplete")
    }

    guard case .request(let request) = try parser.append(Data("cd".utf8)) else {
        throw SelfTestError.unexpectedState("Expected a complete request")
    }
    try expectEqual(request.method, "POST", "Request method")
    try expectEqual(request.headers["content-length"], "4", "Content-Length")
    try expectEqual(request.body, Data("abcd".utf8), "Request body")
}

try test("rejects invalid and duplicate Content-Length") {
    for lengthLine in [
        "Content-Length: nope",
        "Content-Length: 1\r\nContent-Length: 1"
    ] {
        try expectServiceError {
            let parser = HTTPRequestParser()
            _ = try parser.append(
                Data("POST /ocr HTTP/1.1\r\n\(lengthLine)\r\n\r\nx".utf8)
            )
        } validate: {
            try expectEqual($0.status, 400, "Invalid Content-Length status")
        }
    }
}

try test("rejects body beyond limit") {
    try expectServiceError {
        let parser = HTTPRequestParser(maximumBodyBytes: 32)
        _ = try parser.append(
            Data("POST /ocr HTTP/1.1\r\nContent-Length: 33\r\n\r\n".utf8)
        )
    } validate: {
        try expectEqual($0.status, 413, "Oversize body status")
        try expectEqual($0.code, "body_too_large", "Oversize body code")
    }
}

try test("rejects Transfer-Encoding") {
    try expectServiceError {
        _ = try HTTPRequestParser().append(
            Data("POST /ocr HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        )
    } validate: {
        try expectEqual($0.code, "transfer_encoding_unsupported", "Transfer-Encoding error")
    }
}

try test("parses and validates region") {
    let target = try RequestTarget.parse("/ocr?region=10,20,300,400")
    let expectedRegion = try ImageRegion(x1: 10, y1: 20, x2: 300, y2: 400)
    try expectEqual(target.path, "/ocr", "Region target path")
    try expectEqual(
        target.region,
        expectedRegion,
        "Parsed region"
    )
    let validated = try target.region?.validated(width: 640, height: 640)
    try expectEqual(validated, target.region, "Validated region")
}

try test("rejects malformed, duplicate, and out-of-bounds region") {
    try expectServiceError {
        _ = try RequestTarget.parse("/ocr?region=1,2,3")
    } validate: { _ in }
    try expectServiceError {
        _ = try RequestTarget.parse("/ocr?region=1,2,3,4&region=5,6,7,8")
    } validate: { _ in }
    try expectServiceError {
        let target = try RequestTarget.parse("/ocr?region=10,20,800,400")
        _ = try target.region?.validated(width: 640, height: 640)
    } validate: { _ in }
}

try test("accepts 640px-wide frames and rejects narrower widths") {
    try VisionOCR.validateDimensions(width: 640, height: 360)
    try expectServiceError {
        try VisionOCR.validateDimensions(width: 639, height: 360)
    } validate: {
        try expectEqual($0.status, 400, "Narrow image status")
        try expectEqual($0.code, "image_too_small", "Narrow image code")
    }
    try expectServiceError {
        try VisionOCR.validateDimensions(width: 640, height: 0)
    } validate: {
        try expectEqual($0.code, "image_too_small", "Zero-height image code")
    }
}

try test("aggregates observations in reading order with observed confidence") {
    let result = aggregateRecognition([
        RecognitionLine(
            text: "second",
            confidence: 0.4,
            minimumX: 0.1,
            maximumY: 0.6,
            height: 0.1
        ),
        RecognitionLine(
            text: "first",
            confidence: 1.2,
            minimumX: 0.1,
            maximumY: 0.9,
            height: 0.1
        )
    ])
    try expectEqual(result.text, "first\nsecond", "Reading order")
    try expectDouble(result.confidence, 7.4 / 11.0, accuracy: 0.0001, "Weighted confidence")
}

try test("returns empty text and zero confidence with no recognition") {
    let result = aggregateRecognition([
        RecognitionLine(text: "   ", confidence: 0.9, minimumX: 0, maximumY: 1, height: 0.1)
    ])
    try expectEqual(result.text, "", "Empty recognition text")
    try expectDouble(result.confidence, 0, accuracy: 0, "Empty recognition confidence")
}

try test("requires a Tailscale bind and valid port") {
    try expect(OCRConfiguration.isTailscaleIPv4("100.69.100.23"), "Tailscale IPv4 accepted")
    for arguments in [
        ["PaladinOCR", "--bind", "0.0.0.0"],
        ["PaladinOCR", "--bind", "127.0.0.1"],
        ["PaladinOCR", "--port", "0"]
    ] {
        do {
            _ = try OCRConfiguration.parse(arguments)
            try fail("Expected invalid configuration for \(arguments)")
        } catch {
            try expect(error is OCRConfigurationError, "Configuration error type")
        }
    }
}

try test("returns explicit routing errors and health JSON") {
    let handler = OCRRequestHandler()
    for expectation in [
        ("GET", "/ocr", 405),
        ("GET", "/missing", 404)
    ] {
        let request = HTTPRequest(
            method: expectation.0,
            target: expectation.1,
            version: "HTTP/1.1",
            headers: [:],
            body: Data()
        )
        do {
            _ = try handler.handle(request)
            try fail("Expected status \(expectation.2)")
        } catch let error as OCRServiceError {
            try expectEqual(error.status, expectation.2, "Route error status")
        } catch {
            try fail("Unexpected error: \(error)")
        }
    }

    let unsupported = HTTPRequest(
        method: "POST",
        target: "/ocr",
        version: "HTTP/1.1",
        headers: ["content-length": "1"],
        body: Data([0])
    )
    do {
        _ = try handler.handle(unsupported)
        try fail("Expected unsupported media response")
    } catch let error as OCRServiceError {
        try expectEqual(error.status, 415, "Unsupported media status")
    } catch {
        try fail("Unexpected error: \(error)")
    }

    let health = try handler.handle(
        HTTPRequest(
            method: "GET",
            target: "/health",
            version: "HTTP/1.1",
            headers: [:],
            body: Data()
        )
    )
    try expectEqual(health.status, 200, "Health status")
    try expectEqual(
        String(data: health.body, encoding: .utf8),
        "{\"status\":\"ok\"}",
        "Health JSON"
    )
}
}

do {
    try runTests()
    print("All OCRCore self-tests passed")
} catch {
    FileHandle.standardError.write(Data("OCRCore self-tests failed: \(error)\n".utf8))
    exit(1)
}
