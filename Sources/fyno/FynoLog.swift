import Foundation
import os

/// Unified-logging (os_log) output for the SDK, so it can be read from Console.app on a real device,
/// including from the Notification Service Extension, whose `print` output Xcode usually does not show.
///
/// Subsystem: `io.fyno.sdk`, with one category per area (see `Category`). Filter Console.app with
/// `subsystem:io.fyno.sdk`, optionally adding `category:push`.
/// Data that may identify a user (payloads, tokens, URLs, response bodies) is logged in full in Debug
/// builds and redacted (`<private>`) in Release.
/// Apps can also receive every line through `fyno.app.setLogHandler` (e.g. to forward it elsewhere).
enum FynoLog {
    static let subsystem = "io.fyno.sdk"

    enum Category: String {
        /// Rich push handling: service extension, images, action buttons, notification taps.
        case push
        /// SDK lifecycle and profile calls: init, register, identify, reset, permissions.
        case general
        /// HTTP requests to the Fyno API and delivery callbacks.
        case network
        /// The SQLite request queue.
        case database

        var log: OSLog { Self.logs[self]! }
        private static let logs: [Category: OSLog] = [
            .push: OSLog(subsystem: FynoLog.subsystem, category: Category.push.rawValue),
            .general: OSLog(subsystem: FynoLog.subsystem, category: Category.general.rawValue),
            .network: OSLog(subsystem: FynoLog.subsystem, category: Category.network.rawValue),
            .database: OSLog(subsystem: FynoLog.subsystem, category: Category.database.rawValue),
        ]
    }

    /// Optional app-provided receiver of every log line: (level, message).
    private static let handlerLock = NSLock()
    nonisolated(unsafe) private static var _handler: (@Sendable (String, String) -> Void)?
    static var handler: (@Sendable (String, String) -> Void)? {
        get { handlerLock.lock(); defer { handlerLock.unlock() }; return _handler }
        set { handlerLock.lock(); _handler = newValue; handlerLock.unlock() }
    }

    static func info(_ message: String, _ category: Category = .push) {
        os_log("%{public}@", log: category.log, type: .info, message)
        handler?("info", "[\(category.rawValue)] \(message)")
    }

    /// High-volume detail; not persisted by the system log unless debug logging is enabled.
    static func debug(_ message: String, _ category: Category = .push) {
        os_log("%{public}@", log: category.log, type: .debug, message)
        handler?("debug", "[\(category.rawValue)] \(message)")
    }

    static func error(_ message: String, _ category: Category = .push) {
        os_log("%{public}@", log: category.log, type: .error, message)
        handler?("error", "[\(category.rawValue)] \(message)")
    }

    /// Logs `prefix` publicly and `value` (which may identify a user) only in Debug builds.
    static func sensitive(_ prefix: String, _ value: String, _ category: Category = .push, error: Bool = false) {
        let type: OSLogType = error ? .error : .info
        let level = error ? "error" : "info"
        #if DEBUG
        os_log("%{public}@ %{public}@", log: category.log, type: type, prefix, value)
        handler?(level, "[\(category.rawValue)] \(prefix) \(value)")
        #else
        os_log("%{public}@ %{private}@", log: category.log, type: type, prefix, value)
        handler?(level, "[\(category.rawValue)] \(prefix) <private>")
        #endif
    }
}
