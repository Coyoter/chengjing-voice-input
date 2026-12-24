import Foundation
import OSLog

/// Focus verification phase recorded in privacy-safe diagnostic logs.
public enum FocusProbePhase: String, Codable, Sendable {
    case initial
    case afterTranscription = "after_transcription"
    case afterPolish = "after_polish"
    case beforePaste = "before_paste"
    case beforeSubmit = "before_submit"
}

/// Strictly non-content metadata for diagnosing macOS Accessibility focus confirmation.
/// NEVER stores user text (`AXValue`, `AXSelectedText`, transcript, or clipboard contents).
public struct FocusDiagnosticEvent: Codable, Equatable, Sendable {
    public let timestamp: String
    public let phase: FocusProbePhase
    public let bundleID: String
    public let pid: Int32
    public let outcome: String
    public let attempts: Int
    public let elapsedMs: Int
    public let focusedWindowErr: Int32?
    public let focusedElementErr: Int32?
    public let systemWideErr: Int32?
    public let manualAXBefore: Bool?
    public let manualAXReadErr: Int32?
    public let manualAXSetErr: Int32?
    public let manualAXAfter: Bool?
    public let enhancedUIBefore: Bool?
    public let enhancedUIReadErr: Int32?
    public let enhancedUISetErr: Int32?
    public let enhancedUIAfter: Bool?
    public let role: String?
    public let hasSelection: Bool?
    public let selectionLocation: Int?
    public let selectionLength: Int?
    public let userInterruptReason: String?
    public let hasInitialValue: Bool?
    public let initialValueLength: Int?
    public let initialValueMatchesPlaceholder: Bool?
    public let hasAfterValue: Bool?
    public let afterValueLength: Int?
    public let initialCharacterCount: Int?
    public let afterCharacterCount: Int?
    public let hasRangeString: Bool?
    public let rangeStringLength: Int?
    public let afterSelectionLocation: Int?
    public let afterSelectionLength: Int?

    public init(
        timestamp: String = FocusDiagnosticsLogger.iso8601Now(),
        phase: FocusProbePhase,
        bundleID: String,
        pid: pid_t,
        outcome: String,
        attempts: Int,
        elapsedMs: Int,
        focusedWindowErr: Int32? = nil,
        focusedElementErr: Int32? = nil,
        systemWideErr: Int32? = nil,
        manualAXBefore: Bool? = nil,
        manualAXReadErr: Int32? = nil,
        manualAXSetErr: Int32? = nil,
        manualAXAfter: Bool? = nil,
        enhancedUIBefore: Bool? = nil,
        enhancedUIReadErr: Int32? = nil,
        enhancedUISetErr: Int32? = nil,
        enhancedUIAfter: Bool? = nil,
        role: String? = nil,
        hasSelection: Bool? = nil,
        selectionLocation: Int? = nil,
        selectionLength: Int? = nil,
        userInterruptReason: String? = nil,
        hasInitialValue: Bool? = nil,
        initialValueLength: Int? = nil,
        initialValueMatchesPlaceholder: Bool? = nil,
        hasAfterValue: Bool? = nil,
        afterValueLength: Int? = nil,
        initialCharacterCount: Int? = nil,
        afterCharacterCount: Int? = nil,
        hasRangeString: Bool? = nil,
        rangeStringLength: Int? = nil,
        afterSelectionLocation: Int? = nil,
        afterSelectionLength: Int? = nil
    ) {
        self.timestamp = timestamp
        self.phase = phase
        self.bundleID = bundleID
        self.pid = pid
        self.outcome = outcome
        self.attempts = attempts
        self.elapsedMs = elapsedMs
        self.focusedWindowErr = focusedWindowErr
        self.focusedElementErr = focusedElementErr
        self.systemWideErr = systemWideErr
        self.manualAXBefore = manualAXBefore
        self.manualAXReadErr = manualAXReadErr
        self.manualAXSetErr = manualAXSetErr
        self.manualAXAfter = manualAXAfter
        self.enhancedUIBefore = enhancedUIBefore
        self.enhancedUIReadErr = enhancedUIReadErr
        self.enhancedUISetErr = enhancedUISetErr
        self.enhancedUIAfter = enhancedUIAfter
        self.role = role
        self.hasSelection = hasSelection
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
        self.userInterruptReason = userInterruptReason
        self.hasInitialValue = hasInitialValue
        self.initialValueLength = initialValueLength
        self.initialValueMatchesPlaceholder = initialValueMatchesPlaceholder
        self.hasAfterValue = hasAfterValue
        self.afterValueLength = afterValueLength
        self.initialCharacterCount = initialCharacterCount
        self.afterCharacterCount = afterCharacterCount
        self.hasRangeString = hasRangeString
        self.rangeStringLength = rangeStringLength
        self.afterSelectionLocation = afterSelectionLocation
        self.afterSelectionLength = afterSelectionLength
    }
}

public protocol FocusDiagnosticsLogging: Sendable {
    func record(_ event: FocusDiagnosticEvent)
}

/// Privacy-safe focus diagnostic logger writing JSONL entries to
/// `~/Library/Logs/ChengjingVoice/focus-diagnostics.log` (with size rotation) and OSLog.
public final class FocusDiagnosticsLogger: FocusDiagnosticsLogging, @unchecked Sendable {
    public static let maxLogFileBytes: UInt64 = 512 * 1024 // 512 KB

    public static var defaultLogFileURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("ChengjingVoice", isDirectory: true)
            .appendingPathComponent("focus-diagnostics.log")
    }

    public static let shared = FocusDiagnosticsLogger()

    public let logFileURL: URL
    private let maxBytes: UInt64
    private let writeQueue = DispatchQueue(label: "local.chengjing.focus.diagnostics", qos: .utility)
    private let osLogger = Logger(subsystem: AppMetadata.bundleIdentifier, category: "FocusDiagnostics")

    public init(
        logFileURL: URL = FocusDiagnosticsLogger.defaultLogFileURL,
        maxBytes: UInt64 = FocusDiagnosticsLogger.maxLogFileBytes
    ) {
        self.logFileURL = logFileURL
        self.maxBytes = maxBytes
    }

    public static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    public func record(_ event: FocusDiagnosticEvent) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let jsonData = try? encoder.encode(event),
              let line = String(data: jsonData, encoding: .utf8) else {
            return
        }

        osLogger.info("\(line, privacy: .public)")

        writeQueue.async { [logFileURL, maxBytes] in
            Self.appendLine(line, to: logFileURL, maxBytes: maxBytes)
        }
    }

    /// Blocks until all previously enqueued diagnostic entries are flushed to disk (useful in tests).
    public func flushSync() {
        writeQueue.sync {}
    }

    private static func appendLine(_ line: String, to fileURL: URL, maxBytes: UInt64) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let fileSize = attrs[.size] as? UInt64,
           fileSize >= maxBytes {
            let rotatedURL = fileURL.appendingPathExtension("1")
            try? fm.removeItem(at: rotatedURL)
            try? fm.moveItem(at: fileURL, to: rotatedURL)
        }

        let payload = Data((line + "\n").utf8)
        if fm.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: payload)
            }
        } else {
            try? payload.write(to: fileURL, options: .atomic)
        }
    }
}
