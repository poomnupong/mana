import AppKit
import Foundation

enum SmokeError: Error, CustomStringConvertible {
    case usage
    case invalidResponse(String)

    var description: String {
        switch self {
        case .usage:
            return "Usage: OCRSmokeTool generate PNG_PATH | verify-ocr JSON_PATH | verify-health JSON_PATH"
        case .invalidResponse(let message):
            return message
        }
    }
}

func generateImage(at path: String) throws {
    let width = 1_280
    let height = 640
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw SmokeError.invalidResponse("Could not create bitmap")
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.white.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()

    let font = NSFont(name: "Hiragino Sans W5", size: 64)
        ?? NSFont.systemFont(ofSize: 64, weight: .medium)
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
        .paragraphStyle: style
    ]
    let text = "日本語 OCR テスト\n漢字 かな カナ Latin 123"
    (text as NSString).draw(
        in: NSRect(x: 60, y: 175, width: 1_160, height: 260),
        withAttributes: attributes
    )
    NSGraphicsContext.restoreGraphicsState()

    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw SmokeError.invalidResponse("Could not encode generated PNG")
    }
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func loadObject(at path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw SmokeError.invalidResponse("Response is not a JSON object")
    }
    return object
}

func verifyOCR(at path: String) throws {
    let object = try loadObject(at: path)
    guard Set(object.keys) == ["text", "confidence"], object["text"] is String else {
        throw SmokeError.invalidResponse("OCR response must contain only string text and numeric confidence")
    }
    guard
        let number = object["confidence"] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.doubleValue.isFinite,
        (0...1).contains(number.doubleValue)
    else {
        throw SmokeError.invalidResponse("OCR confidence must be a finite number from 0 through 1")
    }
}

func verifyHealth(at path: String) throws {
    let object = try loadObject(at: path)
    guard object.count == 1, object["status"] as? String == "ok" else {
        throw SmokeError.invalidResponse("Health response must be exactly {\"status\":\"ok\"}")
    }
}

do {
    let arguments = CommandLine.arguments
    guard arguments.count == 3 else {
        throw SmokeError.usage
    }
    switch arguments[1] {
    case "generate":
        try generateImage(at: arguments[2])
    case "verify-ocr":
        try verifyOCR(at: arguments[2])
    case "verify-health":
        try verifyHealth(at: arguments[2])
    default:
        throw SmokeError.usage
    }
} catch {
    FileHandle.standardError.write(Data("OCRSmokeTool: \(error)\n".utf8))
    exit(1)
}
