import Foundation

enum EntryKind: String, Codable, Sendable, CaseIterable {
    case systemPrompt
    case task
    case personMessage
    case request
    case thinking
    case output
    case toolCall
    case toolResult
    case capture
}

struct DebugEntry: Codable, Sendable, Identifiable {
    var id: String = UUID().uuidString
    var step: Int
    var time: Date = Date()
    var kind: EntryKind
    var summary: String
    var duration: TimeInterval?
    var promptTokens: Int?
    var replyTokens: Int?
    var promptText: String?
    var thinking: String?
    var output: String?
    var toolCallsJSON: String?
    var resultText: String?
    var capturePath: String?
    var timeToFirstToken: TimeInterval?
    var generationTime: TimeInterval?
}

/// The transcript reads the same entries the loop writes. `reset` is the task's
/// start, which is the only thing that empties the window; the conversation file
/// keeps every task.
final class EntryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DebugEntry] = []

    func append(_ entry: DebugEntry) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var all: [DebugEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func reset() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
