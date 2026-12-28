import Foundation

enum LogCategory: String, CaseIterable, Identifiable {
    case all = "ALL"
    case net = "NET"
    case audio = "AUDIO"
    case proto = "PROTO"
    case ui = "UI"
    case err = "ERR"

    var id: String { rawValue }
}

struct LogEntry: Identifiable, Equatable {
    let id: UInt64
    let timestamp: Date
    let category: LogCategory
    let message: String

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var formattedLine: String {
        "[\(Self.formatter.string(from: timestamp))] [\(category.rawValue)] \(message)"
    }

    var formattedTime: String {
        Self.formatter.string(from: timestamp)
    }
}

final class DebugLogger: ObservableObject {
    static let shared = DebugLogger()
    static let maxEntries = 500

    @Published private(set) var entries: [LogEntry] = []

    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private var nextId: UInt64 = 1
    private var flushScheduled = false

    private init() {
        buffer.reserveCapacity(Self.maxEntries)
    }

    func log(_ message: String, category: LogCategory = .ui) {
        let entryCategory: LogCategory = (category == .all) ? .ui : category
        let now = Date()

        lock.lock()
        let entry = LogEntry(id: nextId, timestamp: now, category: entryCategory, message: message)
        nextId += 1
        buffer.append(entry)
        if buffer.count > Self.maxEntries {
            buffer.removeFirst(buffer.count - Self.maxEntries)
        }
        let shouldSchedule = !flushScheduled
        if shouldSchedule {
            flushScheduled = true
        }
        lock.unlock()

        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let snapshot = self.buffer
                self.flushScheduled = false
                self.lock.unlock()
                self.entries = snapshot
            }
        }
    }

    func clear() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.entries = []
        }
    }

    func formattedText(for category: LogCategory = .all, search: String = "") -> String {
        let filtered = filteredEntries(category: category, search: search)
        return filtered.map { $0.formattedLine }.joined(separator: "\n")
    }

    func filteredEntries(category: LogCategory, search: String) -> [LogEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            let matchesCat = (category == .all) || (entry.category == category)
            if !matchesCat { return false }
            if query.isEmpty { return true }
            return entry.message.lowercased().contains(query) ||
                entry.category.rawValue.lowercased().contains(query)
        }
    }

    func exportLogFile(category: LogCategory = .all, search: String = "") -> URL? {
        let content = formattedText(for: category, search: search)
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let targetDir = dir else { return nil }
        let fileURL = targetDir.appendingPathComponent("agentdeck-debug-log.txt")
        do {
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            log("导出日志文件失败: \(error.localizedDescription)", category: .err)
            return nil
        }
    }
}
