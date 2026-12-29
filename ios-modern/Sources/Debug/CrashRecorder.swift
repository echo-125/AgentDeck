import Darwin
import Foundation

private var gCrashFilePath: UnsafeMutablePointer<CChar>?

private func signalName(_ sig: Int32) -> StaticString {
    switch sig {
    case SIGABRT: return "SIGABRT"
    case SIGILL: return "SIGILL"
    case SIGSEGV: return "SIGSEGV"
    case SIGFPE: return "SIGFPE"
    case SIGBUS: return "SIGBUS"
    case SIGTRAP: return "SIGTRAP"
    default: return "SIGNAL"
    }
}

private func writeStaticString(_ fd: Int32, _ s: StaticString) {
    s.withUTF8Buffer { buf in
        guard let base = buf.baseAddress else { return }
        _ = Darwin.write(fd, base, buf.count)
    }
}

private func handleCrashSignal(_ sig: Int32) {
    if let path = gCrashFilePath {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        if fd >= 0 {
            writeStaticString(fd, "AgentDeckModern Crash Signal: ")
            writeStaticString(fd, signalName(sig))
            writeStaticString(fd, "\nApp terminated unexpectedly by POSIX signal.\n")
            Darwin.close(fd)
        }
    }
    Darwin.signal(sig, SIG_DFL)
    Darwin.raise(sig)
}

enum CrashRecorder {
    private static var installed = false
    private static let fileName = "agentdeck_last_crash.txt"
    private static let bootTraceFileName = "agentdeck_last_boot.txt"
    private static let traceQueue = DispatchQueue(label: "com.agentdeck.modern.boot_trace", qos: .utility)

    static var crashFileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(fileName)
    }

    static var bootTraceURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(bootTraceFileName)
    }

    static func recordBootStage(_ stage: String) {
        let now = ISO8601DateFormatter().string(from: Date())
        let line = "\(now) | \(stage)\n"
        traceQueue.async {
            guard let url = bootTraceURL else { return }
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func loadLastBootTrace() -> String? {
        guard let url = bootTraceURL,
              FileManager.default.fileExists(atPath: url.path),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func install() {
        guard !installed else { return }
        installed = true

        // Prevent socket write failures from killing the process with SIGPIPE.
        Darwin.signal(SIGPIPE, SIG_IGN)

        if let url = crashFileURL {
            let path = url.path
            if let cString = strdup(path) {
                gCrashFilePath = cString
            }
        }

        NSSetUncaughtExceptionHandler { exception in
            let now = ISO8601DateFormatter().string(from: Date())
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let report = """
            AgentDeckModern Uncaught Exception
            Time: \(now)
            Name: \(exception.name.rawValue)
            Reason: \(exception.reason ?? "nil")

            Call Stack:
            \(stack)
            """
            if let url = CrashRecorder.crashFileURL {
                try? report.write(to: url, atomically: true, encoding: .utf8)
            }
        }

        let signals: [Int32] = [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP]
        for sig in signals {
            Darwin.signal(sig, handleCrashSignal)
        }
    }

    static func loadLastCrashReport() -> String? {
        guard let url = crashFileURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func clearLastCrashReport() {
        guard let url = crashFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
