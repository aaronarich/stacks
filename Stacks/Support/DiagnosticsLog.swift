import CoreTransferable
import Foundation
import MetricKit
import OSLog
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Rolling on-device diagnostic log and MetricKit crash/hang collector.
/// Keeps everything local in Application Support until the user explicitly exports it.
nonisolated final class DiagnosticsLog: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    enum Level: String, Sendable {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
        case crash = "CRASH"
    }

    struct Summary: Sendable {
        let totalBytes: Int64
        let crashReportCount: Int
    }

    static let shared = DiagnosticsLog()
    static let enabledKey = "diagnosticLoggingEnabled"

    /// Off by default so nothing is logged to disk unless the user turns on debugging in Settings.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        if enabled {
            shared.startIfNeeded()
            record(.info, category: "Diagnostics", "Diagnostic logging enabled (\(environmentHeader()))")
        } else {
            shared.stopIfNeeded()
        }
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.aaronrich.Stacks",
        category: "Diagnostics"
    )
    private static let maxLogBytes: Int64 = 512 * 1024
    private static let maxDiagnosticFiles = 10

    private let queue = DispatchQueue(label: "stacks.diagnostics.log", qos: .utility)
    private var started = false
    private var exceptionHandlerInstalled = false

    private nonisolated(unsafe) static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?

    private override init() {
        super.init()
    }

    /// Starts MetricKit subscription and uncaught exception logging when the user has enabled
    /// diagnostic logging in Settings. Safe to call more than once.
    static func start() {
        guard isEnabled else { return }
        shared.startIfNeeded()
    }

    private func startIfNeeded() {
        let shouldStart: Bool = queue.sync {
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }

        MXMetricManager.shared.add(self)
        installExceptionHandlerIfNeeded()
        Self.record(.info, category: "Lifecycle", "App started (\(Self.environmentHeader()))")
    }

    private func stopIfNeeded() {
        let wasStarted: Bool = queue.sync {
            guard started else { return false }
            started = false
            return true
        }
        guard wasStarted else { return }
        MXMetricManager.shared.remove(self)
    }

    static func record(_ level: Level, category: String, _ message: String) {
        guard isEnabled else { return }
        let cleaned = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        switch level {
        case .info:
            logger.info("[\(category, privacy: .public)] \(cleaned, privacy: .private)")
        case .warning:
            logger.warning("[\(category, privacy: .public)] \(cleaned, privacy: .private)")
        case .error, .crash:
            logger.error("[\(category, privacy: .public)] \(cleaned, privacy: .private)")
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) [\(level.rawValue)] [\(category)] \(cleaned)\n"
        shared.queue.async {
            shared.appendLine(line)
        }
    }

    /// Synchronous write used inside the uncaught-exception handler right before the process exits.
    private static func recordSynchronously(_ level: Level, category: String, _ message: String) {
        guard isEnabled else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) [\(level.rawValue)] [\(category)] \(message)\n"
        shared.queue.sync {
            shared.appendLine(line)
        }
    }

    // MARK: - Uncaught Objective-C exceptions

    private func installExceptionHandlerIfNeeded() {
        let shouldInstall: Bool = queue.sync {
            guard !exceptionHandlerInstalled else { return false }
            exceptionHandlerInstalled = true
            return true
        }
        guard shouldInstall else { return }
        Self.previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n  ")
            let body = "\(exception.name.rawValue): \(exception.reason ?? "(no reason)")\n  \(stack)"
            DiagnosticsLog.recordSynchronously(.crash, category: "Exception", body)
            DiagnosticsLog.previousExceptionHandler?(exception)
        }
    }

    // MARK: - MetricKit

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard Self.isEnabled, !payloads.isEmpty else { return }
        queue.async {
            let fm = FileManager.default
            let dir = Self.logsDirectory
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]

            for (index, payload) in payloads.enumerated() {
                let crashes = payload.crashDiagnostics?.count ?? 0
                let hangs = payload.hangDiagnostics?.count ?? 0
                let cpu = payload.cpuExceptionDiagnostics?.count ?? 0
                let disk = payload.diskWriteExceptionDiagnostics?.count ?? 0

                let stamp = formatter.string(from: payload.timeStampEnd)
                    .replacingOccurrences(of: ":", with: "-")
                let fileURL = dir.appending(path: "diagnostic-\(stamp)-\(index).json")
                try? payload.jsonRepresentation().write(to: fileURL, options: .atomic)

                let summary = "MetricKit payload saved (\(crashes) crash, \(hangs) hang, \(cpu) CPU, \(disk) disk)"
                let line = "\(formatter.string(from: Date())) [\(Level.crash.rawValue)] [MetricKit] \(summary)\n"
                self.appendLine(line)
            }

            self.pruneDiagnosticFiles()
        }
    }

    // MARK: - Storage & export

    static var logsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "Stacks/Logs", directoryHint: .isDirectory)
    }

    private static var currentLogURL: URL { logsDirectory.appending(path: "stacks.log") }
    private static var previousLogURL: URL { logsDirectory.appending(path: "stacks.previous.log") }

    private func appendLine(_ line: String) {
        let fm = FileManager.default
        let dir = Self.logsDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = Self.currentLogURL
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64,
           size >= Self.maxLogBytes {
            try? fm.removeItem(at: Self.previousLogURL)
            try? fm.moveItem(at: url, to: Self.previousLogURL)
        }

        let data = Data(line.utf8)
        if fm.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func pruneDiagnosticFiles() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: Self.logsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        let diagnostics = files
            .filter { $0.lastPathComponent.hasPrefix("diagnostic-") && $0.pathExtension == "json" }
            .sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 > d1
            }

        for old in diagnostics.dropFirst(Self.maxDiagnosticFiles) {
            try? fm.removeItem(at: old)
        }
    }

    static func summary() -> Summary {
        shared.queue.sync {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: logsDirectory,
                includingPropertiesForKeys: [.fileSizeKey],
                options: .skipsHiddenFiles
            ) else {
                return Summary(totalBytes: 0, crashReportCount: 0)
            }
            var bytes: Int64 = 0
            var crashes = 0
            for file in files {
                if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes += Int64(size)
                }
                if file.lastPathComponent.hasPrefix("diagnostic-") && file.pathExtension == "json" {
                    crashes += 1
                }
            }
            return Summary(totalBytes: bytes, crashReportCount: crashes)
        }
    }

    static func clear() {
        shared.queue.sync {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: nil) else { return }
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// Bundles environment metadata, rolling logs, and any MetricKit crash payloads into one
    /// temporary text file ready for ShareLink.
    static func buildExportFile() -> URL {
        shared.queue.sync {
            var sections: [String] = []
            sections.append("# Stacks Diagnostics\n\(environmentHeader())\nExported: \(ISO8601DateFormatter().string(from: Date()))")

            if let previous = try? String(contentsOf: previousLogURL, encoding: .utf8), !previous.isEmpty {
                sections.append("## Previous Log\n\(previous)")
            }
            if let current = try? String(contentsOf: currentLogURL, encoding: .utf8), !current.isEmpty {
                sections.append("## Current Log\n\(current)")
            }

            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                let diagnostics = files
                    .filter { $0.lastPathComponent.hasPrefix("diagnostic-") && $0.pathExtension == "json" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                for file in diagnostics {
                    if let body = try? String(contentsOf: file, encoding: .utf8), !body.isEmpty {
                        sections.append("## \(file.lastPathComponent)\n\(body)")
                    }
                }
            }

            if sections.count == 1 {
                sections.append("(No log entries recorded yet.)")
            }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            let url = fm.temporaryDirectory.appending(path: "Stacks-Diagnostics-\(formatter.string(from: Date())).txt")
            let output = sections.joined(separator: "\n\n")
            try? Data(output.utf8).write(to: url, options: .atomic)
            return url
        }
    }

    private static func environmentHeader() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        return "Stacks \(version) (\(build)) · \(platform) \(os)"
    }
}

/// Exportable diagnostics report for SwiftUI's `ShareLink`.
nonisolated struct DiagnosticsReport: Transferable, Sendable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            SentTransferredFile(DiagnosticsLog.buildExportFile())
        }
    }
}
