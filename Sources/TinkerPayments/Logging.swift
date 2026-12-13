import Foundation
import os

/// How much the SDK logs to the console. Tokens and signed transactions are never logged.
public enum LogLevel: Sendable {
    case off, error, debug

    /// `.debug` in DEBUG builds, `.off` in release builds.
    public static var automatic: LogLevel {
        #if DEBUG
        return .debug
        #else
        return .off
        #endif
    }
}

struct Log: Sendable {
    let level: LogLevel
    private let logger = Logger(subsystem: "com.tinkerpayments.sdk", category: "Tinker")

    init(level: LogLevel) { self.level = level }

    func debug(_ message: @autoclosure () -> String) {
        guard level == .debug else { return }
        let text = message()
        logger.notice("\(text, privacy: .public)")
    }

    func error(_ message: @autoclosure () -> String) {
        guard level != .off else { return }
        let text = message()
        logger.error("\(text, privacy: .public)")
    }
}
