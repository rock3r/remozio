import OSLog

/// What the log says about the Mac's connections to the relay.
/// It holds only fixed words and numbers, so no address, key, device name or command can reach the log.
enum PhoneRelayEvent: Equatable, Sendable {
    enum ControlEnd: String { case refused, unreachable, silent, changed, protocolError = "protocol_error", closed, stopped }
    enum PhoneFailure: String { case limit, duplicate, signature, changed, relay, listener, stopped }

    case controlOpened(milliseconds: Int64)
    /// `lived` is nil when the connection never opened. `status` is the HTTP status of a refusal.
    case controlEnded(ControlEnd, status: Int?, livedMilliseconds: Int64?, retryMilliseconds: Int64)
    /// The time from the relay's message to the moment when the phone can talk to the listener.
    case phoneOpened(milliseconds: Int64)
    case phoneFailed(PhoneFailure, status: Int? = nil, milliseconds: Int64)
    case phoneEnded(livedMilliseconds: Int64)

    var line: String {
        switch self {
        case .controlOpened(let milliseconds): return "relay_control_opened elapsed_ms=\(milliseconds)"
        case .controlEnded(let reason, let status, let lived, let retry):
            var line = "relay_control_ended reason=\(reason.rawValue)"
            if let status { line += " status=\(status)" }
            if let lived { line += " lived_ms=\(lived)" }
            return line + " retry_ms=\(retry)"
        case .phoneOpened(let milliseconds): return "relay_phone_opened elapsed_ms=\(milliseconds)"
        case .phoneFailed(let reason, let status, let milliseconds):
            var line = "relay_phone_failed reason=\(reason.rawValue)"
            if let status { line += " status=\(status)" }
            return line + " elapsed_ms=\(milliseconds)"
        case .phoneEnded(let lived): return "relay_phone_ended lived_ms=\(lived)"
        }
    }

    private static let logger = Logger(subsystem: "dev.sebastiano.remozio", category: "phone-relay")
    @Sendable static func write(_ event: PhoneRelayEvent) { logger.notice("\(event.line, privacy: .public)") }
}

extension Duration {
    var wholeMilliseconds: Int64 { components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000 }
}

extension ContinuousClock.Instant {
    var millisecondsSince: Int64 { (ContinuousClock.now - self).wholeMilliseconds }
}
