import CoreGraphics
import Foundation
import ImageIO
import Vision

public struct OCRResult: Sendable, Equatable {
    public let text: String
    public let confidence: Double
}

public final class VisionOCR: @unchecked Sendable {
    public static let minimumImageDimension = 640
    public static let maximumPixelCount = 64 * 1024 * 1024

    public init() {}

    public static func validateDimensions(width: Int, height: Int) throws {
        guard width >= minimumImageDimension, height > 0 else {
            throw OCRServiceError(
                status: 400,
                code: "image_too_small",
                message: "JPEG and PNG images must be at least \(minimumImageDimension) pixels wide with positive height"
            )
        }
        guard
            width <= 32_768,
            height <= 32_768,
            width <= maximumPixelCount / height
        else {
            throw OCRServiceError(
                status: 413,
                code: "image_dimensions_too_large",
                message: "Decoded image dimensions exceed the 64-megapixel safety limit"
            )
        }
    }

    public func recognize(data: Data, contentType: String, region: ImageRegion?) throws -> OCRResult {
        try validateMagic(data: data, contentType: contentType)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw OCRServiceError(
                status: 415,
                code: "invalid_image",
                message: "Body is not a decodable JPEG or PNG image"
            )
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else {
            throw OCRServiceError(
                status: 415,
                code: "invalid_image",
                message: "Image dimensions could not be read"
            )
        }
        try Self.validateDimensions(width: width, height: height)

        let requestedRegion = try region?.validated(width: width, height: height)
        guard var image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRServiceError(
                status: 415,
                code: "invalid_image",
                message: "Image could not be decoded"
            )
        }
        if let requestedRegion {
            let crop = CGRect(
                x: requestedRegion.x1,
                y: height - requestedRegion.y2,
                width: requestedRegion.x2 - requestedRegion.x1,
                height: requestedRegion.y2 - requestedRegion.y1
            )
            guard let cropped = image.cropping(to: crop) else {
                throw OCRServiceError(
                    status: 400,
                    code: "invalid_region",
                    message: "Requested region could not be cropped"
                )
            }
            image = cropped
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true

        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            throw OCRServiceError(
                status: 500,
                code: "vision_failure",
                message: "Apple Vision OCR failed"
            )
        }

        let lines = (request.results ?? []).compactMap { observation -> RecognitionLine? in
            guard let candidate = observation.topCandidates(1).first else {
                return nil
            }
            let box = observation.boundingBox
            return RecognitionLine(
                text: candidate.string,
                confidence: candidate.confidence,
                minimumX: Float(box.minX),
                maximumY: Float(box.maxY),
                height: Float(box.height)
            )
        }
        let aggregate = aggregateRecognition(lines)
        return OCRResult(text: aggregate.text, confidence: aggregate.confidence)
    }

    private func validateMagic(data: Data, contentType: String) throws {
        let pngMagic = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let hasPngMagic = data.starts(with: pngMagic)
        let hasJpegMagic = data.count >= 3 && data[0] == 0xff && data[1] == 0xd8 && data[2] == 0xff
        let supported = (contentType == "image/png" && hasPngMagic)
            || (contentType == "image/jpeg" && hasJpegMagic)
        guard supported else {
            throw OCRServiceError(
                status: 415,
                code: "unsupported_media_type",
                message: "Send raw JPEG or PNG bytes with Content-Type image/jpeg or image/png"
            )
        }
    }
}
