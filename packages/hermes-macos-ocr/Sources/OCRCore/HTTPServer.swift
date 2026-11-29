import Darwin
import Dispatch
import Foundation

public enum OCRConfigurationError: Error, CustomStringConvertible, Sendable {
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .invalidArgument(let message):
            return message
        }
    }
}

public struct OCRConfiguration: Sendable, Equatable {
    public static let defaultBind = "100.69.100.23"
    public static let defaultPort = 8_765

    public let bind: String
    public let port: Int

    public static func parse(_ arguments: [String]) throws -> OCRConfiguration {
        var bind = defaultBind
        var port = defaultPort
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--bind":
                index += 1
                guard index < arguments.count else {
                    throw OCRConfigurationError.invalidArgument("--bind requires a Tailscale IPv4 address")
                }
                bind = arguments[index]
            case "--port":
                index += 1
                guard index < arguments.count, let value = Int(arguments[index]) else {
                    throw OCRConfigurationError.invalidArgument("--port requires a decimal port")
                }
                port = value
            default:
                throw OCRConfigurationError.invalidArgument("Unknown argument: \(argument)")
            }
            index += 1
        }
        guard isTailscaleIPv4(bind) else {
            throw OCRConfigurationError.invalidArgument(
                "--bind must be an address in the Tailscale 100.64.0.0/10 IPv4 range; wildcard and loopback are rejected"
            )
        }
        guard (1...65_535).contains(port) else {
            throw OCRConfigurationError.invalidArgument("--port must be between 1 and 65535")
        }
        return OCRConfiguration(bind: bind, port: port)
    }

    public static func isTailscaleIPv4(_ value: String) -> Bool {
        var address = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            return false
        }
        let networkValue = UInt32(bigEndian: address.s_addr)
        let first = UInt8(networkValue >> 24)
        let second = UInt8((networkValue >> 16) & 0xff)
        return first == 100 && (64...127).contains(second)
    }
}

private final class ShutdownFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func stop() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

public final class HTTPServer: @unchecked Sendable {
    private let configuration: OCRConfiguration
    private let handler: OCRRequestHandler
    private let readTimeout: TimeInterval
    private var listeningSocket: Int32 = -1
    private let stopped = ShutdownFlag()

    public init(
        configuration: OCRConfiguration,
        handler: OCRRequestHandler = OCRRequestHandler(),
        readTimeout: TimeInterval = 15
    ) {
        self.configuration = configuration
        self.handler = handler
        self.readTimeout = readTimeout
    }

    deinit {
        if listeningSocket >= 0 {
            Darwin.close(listeningSocket)
        }
    }

    public func run() throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(configuration.port).bigEndian
        guard configuration.bind.withCString({
            inet_pton(AF_INET, $0, &address.sin_addr)
        }) == 1 else {
            throw OCRConfigurationError.invalidArgument("Unable to parse bind address")
        }

        listeningSocket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listeningSocket >= 0 else {
            throw POSIXError(errno: errno, operation: "socket")
        }
        var enabled: Int32 = 1
        setsockopt(
            listeningSocket,
            SOL_SOCKET,
            SO_REUSEADDR,
            &enabled,
            socklen_t(MemoryLayout<Int32>.size)
        )
        setsockopt(
            listeningSocket,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &enabled,
            socklen_t(MemoryLayout<Int32>.size)
        )

        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    listeningSocket,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        guard bindResult == 0 else {
            throw POSIXError(errno: errno, operation: "bind")
        }
        guard Darwin.listen(listeningSocket, 4) == 0 else {
            throw POSIXError(errno: errno, operation: "listen")
        }

        FileHandle.standardError.write(
            Data("PaladinOCR listening on \(configuration.bind):\(configuration.port)\n".utf8)
        )

        signal(SIGPIPE, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        interrupt.setEventHandler { [stopped] in stopped.stop() }
        terminate.setEventHandler { [stopped] in stopped.stop() }
        interrupt.resume()
        terminate.resume()

        while !stopped.isStopped {
            var descriptor = pollfd(
                fd: listeningSocket,
                events: Int16(POLLIN),
                revents: 0
            )
            let ready = Darwin.poll(&descriptor, 1, 200)
            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                throw POSIXError(errno: errno, operation: "poll")
            }
            guard ready > 0 else {
                continue
            }
            let client = Darwin.accept(listeningSocket, nil, nil)
            guard client >= 0 else {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                throw POSIXError(errno: errno, operation: "accept")
            }
            serve(client)
            Darwin.close(client)
        }

        interrupt.cancel()
        terminate.cancel()
        FileHandle.standardError.write(Data("PaladinOCR stopped\n".utf8))
    }

    private func serve(_ client: Int32) {
        var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
        let parser = HTTPRequestParser()
        let deadline = Date().addingTimeInterval(readTimeout)

        do {
            while !stopped.isStopped {
                var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
                let remaining = max(0, Int((deadline.timeIntervalSinceNow) * 1_000))
                guard remaining > 0 else {
                    throw OCRServiceError(
                        status: 400,
                        code: "request_timeout",
                        message: "Request was not received within 15 seconds"
                    )
                }
                let ready = Darwin.poll(&descriptor, 1, Int32(min(remaining, 500)))
                if ready < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(errno: errno, operation: "poll request")
                }
                guard ready > 0 else {
                    continue
                }
                let count = Darwin.recv(client, &readBuffer, readBuffer.count, 0)
                if count < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw POSIXError(errno: errno, operation: "recv")
                }
                guard count > 0 else {
                    throw OCRServiceError.malformedRequest
                }
                switch try parser.append(Data(readBuffer.prefix(count))) {
                case .needMore:
                    continue
                case .request(let request):
                    write(try handler.handle(request), to: client)
                    return
                }
            }
        } catch let error as OCRServiceError {
            write(HTTPResponse.error(error), to: client)
        } catch {
            write(
                HTTPResponse.error(
                    OCRServiceError(
                        status: 500,
                        code: "internal_error",
                        message: "Internal server error"
                    )
                ),
                to: client
            )
            FileHandle.standardError.write(
                Data("PaladinOCR request failed: \(String(describing: error))\n".utf8)
            )
        }
    }

    private func write(_ response: HTTPResponse, to descriptor: Int32) {
        let bytes = [UInt8](response.encoded())
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes {
                Darwin.send(
                    descriptor,
                    $0.baseAddress!.advanced(by: offset),
                    bytes.count - offset,
                    0
                )
            }
            if sent < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }
            if sent == 0 {
                return
            }
            offset += sent
        }
    }
}

private struct POSIXError: Error, CustomStringConvertible {
    let errno: Int32
    let operation: String

    var description: String {
        "\(operation) failed: \(String(cString: strerror(errno))) (\(errno))"
    }
}
