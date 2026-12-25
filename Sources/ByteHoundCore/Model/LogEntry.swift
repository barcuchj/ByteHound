import Foundation
import os

public enum LogSeverity: String, Sendable {
    case info
    case warning
    case error
}

public struct LogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let severity: LogSeverity
    public let path: String?
    public let message: String
    public let isPermissionDenied: Bool

    public init(
        timestamp: Date = Date(),
        severity: LogSeverity,
        path: String? = nil,
        message: String,
        isPermissionDenied: Bool = false
    ) {
        self.timestamp = timestamp
        self.severity = severity
        self.path = path
        self.message = message
        self.isPermissionDenied = isPermissionDenied
    }
}

/// Thread-safe centralized log store feeding the Log Console window.
public final class LogStore: @unchecked Sendable {
    public static let shared = LogStore()
    public static let didAppendNotification = Notification.Name("ByteHoundLogDidAppend")

    private let lock = OSAllocatedUnfairLock()
    private var _entries: [LogEntry] = []
    private var _hasPermissionErrors = false
    private var _suppressedPopup = false
    private let maxEntries = 2000

    public var entries: [LogEntry] {
        lock.withLock { _entries }
    }

    public var hasPermissionErrors: Bool {
        lock.withLock { _hasPermissionErrors }
    }

    public var isPopupSuppressed: Bool {
        get { lock.withLock { _suppressedPopup } }
        set { lock.withLock { _suppressedPopup = newValue } }
    }

    public func log(
        _ severity: LogSeverity,
        path: String? = nil,
        message: String,
        isPermissionDenied: Bool = false
    ) {
        let entry = LogEntry(
            severity: severity,
            path: path,
            message: message,
            isPermissionDenied: isPermissionDenied
        )
        lock.withLock {
            if _entries.count >= maxEntries {
                _entries.removeFirst(200)
            }
            _entries.append(entry)
            if isPermissionDenied {
                _hasPermissionErrors = true
            }
        }
        NotificationCenter.default.post(name: Self.didAppendNotification, object: entry)
    }

    public func clear() {
        lock.withLock {
            _entries.removeAll()
            _hasPermissionErrors = false
        }
        NotificationCenter.default.post(name: Self.didAppendNotification, object: nil)
    }
}
