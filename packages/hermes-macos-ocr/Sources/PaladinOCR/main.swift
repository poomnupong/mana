import Darwin
import Foundation
import OCRCore

let usage = """
Usage: PaladinOCR [--bind 100.69.100.23] [--port 8765]

The bind address must be in the Tailscale 100.64.0.0/10 IPv4 range.
"""

do {
    if CommandLine.arguments.dropFirst().contains("--help")
        || CommandLine.arguments.dropFirst().contains("-h") {
        print(usage)
        exit(0)
    }
    let configuration = try OCRConfiguration.parse(CommandLine.arguments)
    try HTTPServer(configuration: configuration).run()
} catch {
    FileHandle.standardError.write(Data("PaladinOCR: \(error)\n".utf8))
    exit(1)
}
