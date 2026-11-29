import Foundation

public struct ImageRegion: Sendable, Equatable {
    public let x1: Int
    public let y1: Int
    public let x2: Int
    public let y2: Int

    public init(x1: Int, y1: Int, x2: Int, y2: Int) throws {
        guard x1 >= 0, y1 >= 0, x2 > x1, y2 > y1 else {
            throw OCRServiceError(
                status: 400,
                code: "invalid_region",
                message: "Region must be a non-empty rectangle [x1,y1,x2,y2] in top-left pixel coordinates"
            )
        }
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    public func validated(width: Int, height: Int) throws -> ImageRegion {
        guard x2 <= width, y2 <= height else {
            throw OCRServiceError(
                status: 400,
                code: "region_out_of_bounds",
                message: "Region must fit within the source image"
            )
        }
        return self
    }
}

public struct RequestTarget: Sendable, Equatable {
    public let path: String
    public let region: ImageRegion?

    public static func parse(_ target: String) throws -> RequestTarget {
        guard
            let components = URLComponents(string: target),
            target.hasPrefix("/"),
            components.host == nil,
            components.port == nil,
            components.fragment == nil
        else {
            throw OCRServiceError(
                status: 400,
                code: "invalid_request_target",
                message: "Request target must be an origin-form path"
            )
        }

        let queryItems = components.queryItems ?? []
        let regionItems = queryItems.filter { $0.name == "region" }
        guard
            queryItems.allSatisfy({ $0.name == "region" }),
            regionItems.count <= 1
        else {
            throw OCRServiceError(
                status: 400,
                code: "invalid_query",
                message: "The only supported query is a single region=x1,y1,x2,y2 value"
            )
        }

        guard let rawRegion = regionItems.first?.value else {
            return RequestTarget(path: components.path, region: nil)
        }
        let pieces = rawRegion.split(separator: ",", omittingEmptySubsequences: false)
        guard
            pieces.count == 4,
            let x1 = Int(pieces[0]),
            let y1 = Int(pieces[1]),
            let x2 = Int(pieces[2]),
            let y2 = Int(pieces[3])
        else {
            throw OCRServiceError(
                status: 400,
                code: "invalid_region",
                message: "Region must contain four decimal integers: region=x1,y1,x2,y2"
            )
        }
        return RequestTarget(
            path: components.path,
            region: try ImageRegion(x1: x1, y1: y1, x2: x2, y2: y2)
        )
    }
}

public struct RecognitionLine: Sendable, Equatable {
    public let text: String
    public let confidence: Float
    public let minimumX: Float
    public let maximumY: Float
    public let height: Float

    public init(
        text: String,
        confidence: Float,
        minimumX: Float,
        maximumY: Float,
        height: Float
    ) {
        self.text = text
        self.confidence = confidence
        self.minimumX = minimumX
        self.maximumY = maximumY
        self.height = height
    }
}

public struct RecognitionAggregate: Sendable, Equatable {
    public let text: String
    public let confidence: Double
}

public func aggregateRecognition(_ lines: [RecognitionLine]) -> RecognitionAggregate {
    let cleaned = lines.filter {
        !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard !cleaned.isEmpty else {
        return RecognitionAggregate(text: "", confidence: 0)
    }

    struct Row {
        var maximumY: Float
        var averageHeight: Float
        var lines: [RecognitionLine]
    }

    let topToBottom = cleaned.sorted {
        if abs($0.maximumY - $1.maximumY) < 0.0001 {
            return $0.minimumX < $1.minimumX
        }
        return $0.maximumY > $1.maximumY
    }
    var rows: [Row] = []
    for line in topToBottom {
        if let index = rows.firstIndex(where: {
            abs($0.maximumY - line.maximumY) <= max(0.01, min($0.averageHeight, line.height) * 0.6)
        }) {
            rows[index].lines.append(line)
            rows[index].maximumY = rows[index].lines.reduce(0) { $0 + $1.maximumY }
                / Float(rows[index].lines.count)
            rows[index].averageHeight = rows[index].lines.reduce(0) { $0 + $1.height }
                / Float(rows[index].lines.count)
        } else {
            rows.append(Row(maximumY: line.maximumY, averageHeight: line.height, lines: [line]))
        }
    }

    let ordered = rows
        .sorted { $0.maximumY > $1.maximumY }
        .flatMap { $0.lines.sorted { $0.minimumX < $1.minimumX } }

    var weightedConfidence = 0.0
    var weight = 0.0
    for line in ordered {
        let lineWeight = Double(max(1, line.text.count))
        let value = Double(line.confidence)
        if value.isFinite {
            weightedConfidence += min(1, max(0, value)) * lineWeight
            weight += lineWeight
        }
    }

    return RecognitionAggregate(
        text: ordered
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n"),
        confidence: weight == 0 ? 0 : weightedConfidence / weight
    )
}
