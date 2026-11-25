import Darwin
import Foundation
import OSLog

/// Opt-in diagnostic breadcrumb and crash logger, off by default and toggled from Settings →
/// Diagnostics.
///
/// Writes synchronously to `Caches/Stacks/debug.log` so breadcrumbs right before a hard crash are
/// never lost in an async queue, and installs exception + signal handlers to capture crash stacks
/// into `Caches/Stacks/last-crash.log` for the next launch. Never logs email bodies, subjects,
/// sender addresses, or API keys — only opaque IDs, counts, and UI/model state transitions.
nonisolated enum DebugLog {
    static let enabledKey = "debugLoggingEnabled"

    private static let maxBytes: Int64 = 512 * 1024
    private static let trimTargetBytes = 256 * 1024
    private static let maxSignalFrames: Int32 = 64

    private static let lock = NSLock()
    private static let logger = Logger(subsystem: "com.aaronrich.Stacks", category: "Debug")
    private static let root = URL.cachesDirectory.appending(path: "Stacks")
    private static let logFileURL = root.appending(path: "debug.log")
    private static let crashFileURL = root.appending(path: "last-crash.log")

    nonisolated(unsafe) private static var crashPathCString: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) private static var signalFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    nonisolated(unsafe) private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) private static var handlersInstalled = false
    nonisolated(unsafe) private static var capturedException = false

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// Call once at app launch. Installs crash hooks and records a session header if enabled.
    static func startIfEnabled() {
        guard isEnabled else { return }
        installCrashHandlers()
        record("session", "launch \(environmentSummary()) previousCrash=\(hasCrashReport)")
    }

    /// Call when the user flips the Debug logging switch in Settings.
    static func setEnabled(_ enabled: Bool) {
        if enabled {
            UserDefaults.standard.set(true, forKey: enabledKey)
            installCrashHandlers()
            record("session", "debug-enabled \(environmentSummary()) previousCrash=\(hasCrashReport)")
        } else {
            record("session", "debug-disabled")
            UserDefaults.standard.set(false, forKey: enabledKey)
        }
    }

    /// Appends one breadcrumb line synchronously when Debug logging is on.
    /// The message closure is not evaluated when logging is disabled.
    static func record(_ category: String, _ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let body = message()
        let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(.now)
        let threadTag = Thread.isMainThread ? "main" : "bg"
        let line = "\(stamp) [\(threadTag)] [\(category)] \(body)\n"
        logger.debug("[\(category, privacy: .public)] \(body, privacy: .public)")
        appendLine(line)
    }

    /// Compact, readable identifier for logs (first 8 characters of an opaque ID, or "nil").
    static func shortID(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "nil" }
        return id.count <= 10 ? id : String(id.prefix(8))
    }

    static var hasCrashReport: Bool {
        FileManager.default.fileExists(atPath: crashFileURL.path(percentEncoded: false))
    }

    static func crashReportText() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: crashFileURL), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func logText() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: logFileURL), !data.isEmpty else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func logByteCount() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let logSize = fileSize(at: logFileURL)
        let crashSize = fileSize(at: crashFileURL)
        return logSize + crashSize
    }

    /// Plain-text bundle ready to copy or share: device/OS header, any captured crash stack,
    /// and the recent breadcrumb trail.
    static func buildDiagnosticReport() -> String {
        var sections: [String] = []
        sections.append("""
        === Stacks Diagnostics ===
        Generated: \(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(.now))
        Environment: \(environmentSummary())
        Debug logging: \(isEnabled ? "ON" : "OFF")
        """)

        if let crash = crashReportText() {
            sections.append("""
            === Last Captured Crash ===
            \(crash.trimmingCharacters(in: .whitespacesAndNewlines))
            """)
        } else {
            sections.append("=== Last Captured Crash ===\n(none captured)")
        }

        let trail = logText().trimmingCharacters(in: .whitespacesAndNewlines)
        if trail.isEmpty {
            sections.append("=== Breadcrumbs ===\n(empty)")
        } else {
            sections.append("=== Breadcrumbs ===\n\(trail)")
        }

        return sections.joined(separator: "\n\n") + "\n"
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: logFileURL)
        try? FileManager.default.removeItem(at: crashFileURL)
    }

    // MARK: - Environment

    private static func environmentSummary() -> String {
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return "\(platform) (\(hardwareModel)) OS=\"\(os)\" app=\(version) (\(build))"
    }

    private static var hardwareModel: String {
        var info = utsname()
        _ = uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    // MARK: - File I/O

    private static func appendLine(_ line: String) {
        let data = Data(line.utf8)
        lock.lock()
        defer { lock.unlock() }

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = logFileURL.path(percentEncoded: false)

        if FileManager.default.fileExists(atPath: path) {
            if fileSize(at: logFileURL) + Int64(data.count) > maxBytes {
                trimLogLocked()
            }
            if let handle = try? FileHandle(forWritingTo: logFileURL) {
                defer { try? handle.close() }
                do {
                    _ = try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    return
                } catch {}
            }
        }
        try? data.write(to: logFileURL, options: .atomic)
    }

    private static func trimLogLocked() {
        guard let existing = try? Data(contentsOf: logFileURL), existing.count > trimTargetBytes else { return }
        let suffix = existing.suffix(trimTargetBytes)
        // Drop a partial first line so the trimmed log starts cleanly on a timestamp.
        let clean: Data
        if let newline = suffix.firstIndex(of: UInt8(ascii: "\n")) {
            clean = Data(suffix[suffix.index(after: newline)...])
        } else {
            clean = Data(suffix)
        }
        try? clean.write(to: logFileURL, options: .atomic)
    }

    private static func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    // MARK: - Crash capture

    private static func installCrashHandlers() {
        lock.lock()
        if handlersInstalled {
            lock.unlock()
            return
        }
        handlersInstalled = true
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        crashPathCString = strdup(crashFileURL.path(percentEncoded: false))
        signalFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(maxSignalFrames))
        lock.unlock()

        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            DebugLog.handleUncaughtException(exception)
        }

        for sig in [SIGABRT, SIGILL, SIGSEGV, SIGBUS, SIGTRAP] {
            _ = Darwin.signal(sig) { code in
                DebugLog.handleSignal(code)
            }
        }
    }

    private static func handleUncaughtException(_ exception: NSException) {
        capturedException = true
        let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(.now)
        let name = exception.name.rawValue
        let reason = exception.reason ?? "(no reason)"
        let stack = exception.callStackSymbols.joined(separator: "\n")
        let report = """
        Time: \(stamp)
        Type: Uncaught NSException
        Name: \(name)
        Reason: \(reason)
        Stack:
        \(stack)
        """
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data(report.utf8).write(to: crashFileURL, options: .atomic)
        appendLine("\(stamp) [crash] [exception] \(name): \(reason)\n")
        previousExceptionHandler?(exception)
    }

    /// Async-signal-safe crash dump: zero heap allocations, zero locks, zero ObjC/Swift formatting.
    /// Restores the default signal handler and re-raises so iOS/macOS still writes its `.ips` report.
    private static func handleSignal(_ sig: Int32) {
        // An uncaught NSException raises SIGABRT right after; keep the richer exception report.
        if !capturedException, let path = crashPathCString {
            let fd = creat(path, mode_t(S_IRUSR | S_IWUSR))
            if fd >= 0 {
                writeStatic("Type: Fatal Signal\nSignal: ", to: fd)
                switch sig {
                case SIGABRT: writeStatic("SIGABRT (6)\n", to: fd)
                case SIGILL: writeStatic("SIGILL (4)\n", to: fd)
                case SIGSEGV: writeStatic("SIGSEGV (11)\n", to: fd)
                case SIGBUS: writeStatic("SIGBUS (10)\n", to: fd)
                case SIGTRAP: writeStatic("SIGTRAP (5)\n", to: fd)
                default: writeStatic("OTHER\n", to: fd)
                }
                writeStatic("Stack:\n", to: fd)
                if let frames = signalFrames {
                    let count = backtrace(frames, maxSignalFrames)
                    backtrace_symbols_fd(frames, count, fd)
                }
                _ = Darwin.close(fd)
            }
        }
        _ = Darwin.signal(sig, SIG_DFL)
        _ = Darwin.raise(sig)
    }

    private static func writeStatic(_ text: StaticString, to fd: Int32) {
        _ = Darwin.write(fd, text.utf8Start, text.utf8CodeUnitCount)
    }
}
