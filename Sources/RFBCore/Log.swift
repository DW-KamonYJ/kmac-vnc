import Foundation

public enum RFBLogLevel: Int, Comparable {
    case debug = 0, info, warning, error
    public static func < (a: RFBLogLevel, b: RFBLogLevel) -> Bool { a.rawValue < b.rawValue }
    public var tag: String { ["DEBUG", "INFO", "WARN", "ERROR"][rawValue] }
}

/// Minimal thread-safe logger. Hosts can replace `sink` (e.g. to forward to os_log / a file).
public enum RFBLog {
    public static var level: RFBLogLevel = .info
    public static var sink: (RFBLogLevel, String) -> Void = { lvl, msg in
        let ts = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                             formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        FileHandle.standardError.write("\(ts) [\(lvl.tag)] \(msg)\n".data(using: .utf8)!)
    }
    private static let lock = NSLock()

    public static func log(_ lvl: RFBLogLevel, _ msg: @autoclosure () -> String) {
        guard lvl >= level else { return }
        let m = msg()
        lock.lock(); defer { lock.unlock() }
        sink(lvl, m)
    }
    public static func debug(_ m: @autoclosure () -> String) { log(.debug, m()) }
    public static func info(_ m: @autoclosure () -> String) { log(.info, m()) }
    public static func warn(_ m: @autoclosure () -> String) { log(.warning, m()) }
    public static func error(_ m: @autoclosure () -> String) { log(.error, m()) }
}
