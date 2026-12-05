import AppKit

/// The session transcript: every entry the loop records, newest last, with the
/// model's thinking in full rather than a character count.
///
/// Nothing here is configurable. The task arrives over the `Agent` CDP domain
/// and the settings live in `settings.json`, so the window has no input of its
/// own: it shows the frame the agent received and what the session did.
final class DebugPanelView: NSView {
    private static let headerFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
    private static let bodyFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private let textView = NSTextView()
    private let scrollView = NSScrollView()
    private var entries: [DebugEntry] = []
    /// How many messages the previous request carried, so a request's block can
    /// show only what this turn added instead of repeating the whole window.
    private var lastRequestMessageCount = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = Self.bodyFont
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setEntries(_ entries: [DebugEntry]) {
        self.entries = entries
        let transcript = NSMutableAttributedString()
        var requestCount = 0
        for entry in entries {
            transcript.append(block(for: entry, previousRequestMessageCount: requestCount))
            if entry.kind == .request {
                requestCount = Self.promptMessages(entry.promptText ?? "").count
            }
        }
        lastRequestMessageCount = requestCount
        textView.textStorage?.setAttributedString(transcript)
        scrollToEnd()
    }

    func append(_ entry: DebugEntry) {
        entries.append(entry)
        textView.textStorage?.append(
            block(for: entry, previousRequestMessageCount: lastRequestMessageCount))
        if entry.kind == .request {
            lastRequestMessageCount = Self.promptMessages(entry.promptText ?? "").count
        }
        scrollToEnd()
    }

    /// A line with no model turn behind it: a startup failure, a status change,
    /// or the reply that ended a task.
    func appendNotice(_ text: String) {
        let notice = NSMutableAttributedString()
        notice.append(header(["session"], color: .secondaryLabelColor))
        notice.append(body(text))
        textView.textStorage?.append(notice)
        scrollToEnd()
    }

    private func scrollToEnd() {
        textView.scrollToEndOfDocument(nil)
    }

    private func block(
        for entry: DebugEntry,
        previousRequestMessageCount: Int
    ) -> NSAttributedString {
        let block = NSMutableAttributedString()
        block.append(headerLine(for: entry))
        if let text = bodyText(for: entry, previousRequestMessageCount: previousRequestMessageCount) {
            block.append(body(text))
        }
        return block
    }

    /// The `[n] role: content` lines a request records, split back into
    /// messages. A message's content holds newlines of its own, so a message
    /// starts only where the index increments.
    private static func promptMessages(_ prompt: String) -> [String] {
        var messages: [String] = []
        var expected = 1
        var current: [String] = []
        for line in prompt.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("[\(expected)] ") {
                if !current.isEmpty { messages.append(current.joined(separator: "\n")) }
                current = [String(line)]
                expected += 1
            } else if !current.isEmpty {
                current.append(String(line))
            }
        }
        if !current.isEmpty { messages.append(current.joined(separator: "\n")) }
        return messages
    }

    private func headerLine(for entry: DebugEntry) -> NSAttributedString {
        var parts = ["step \(entry.step)", entry.kind.rawValue, Self.time.string(from: entry.time)]
        if let duration = entry.duration {
            parts.append(String(format: "%.2fs", duration))
        }
        if let prompt = entry.promptTokens, let reply = entry.replyTokens {
            parts.append("\(prompt)/\(reply) tokens")
        }
        if let thinking = entry.thinking {
            parts.append("\(thinking.count) chars")
        }
        return header(parts, color: color(for: entry.kind))
    }

    private func header(_ parts: [String], color: NSColor) -> NSAttributedString {
        NSAttributedString(
            string: parts.joined(separator: " · ") + "\n",
            attributes: [.font: Self.headerFont, .foregroundColor: color]
        )
    }

    private func body(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text.hasSuffix("\n") ? text : text + "\n",
            attributes: [.font: Self.bodyFont, .foregroundColor: NSColor.labelColor]
        )
    }

    /// Everything the entry carries, in full: the system prompt, the prepared
    /// prompt of the turn, the model's reasoning, its output, the calls it made
    /// and the results it read. Nothing is summarized here; the summary is only
    /// a fallback for an entry whose own text is missing.
    private func bodyText(
        for entry: DebugEntry,
        previousRequestMessageCount: Int
    ) -> String? {
        let text: String?
        switch entry.kind {
        case .systemPrompt:
            text = entry.promptText ?? entry.summary
        case .task, .personMessage:
            text = entry.output ?? entry.summary
        case .request:
            // What this turn adds, not the whole window again: the earlier
            // messages are already in the transcript, once, where they arrived.
            let added = Self.promptMessages(entry.promptText ?? "")
                .dropFirst(previousRequestMessageCount)
            let tail = added.isEmpty
                ? "(no message was added since the previous request)"
                : added.joined(separator: "\n")
            text = [entry.summary, tail].joined(separator: "\n\n")
        case .thinking:
            text = entry.thinking ?? entry.summary
        case .output:
            text = [entry.output, entry.toolCallsJSON]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        case .toolCall:
            text = entry.toolCallsJSON ?? entry.summary
        case .toolResult:
            text = entry.resultText ?? entry.summary
        case .capture:
            text = [entry.summary, entry.capturePath]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return entry.kind == .output ? entry.summary : nil
        }
        return text
    }

    private func color(for kind: EntryKind) -> NSColor {
        switch kind {
        case .task, .personMessage: .systemYellow
        case .request: .systemBlue
        case .thinking: .systemPurple
        case .output: .systemGreen
        case .toolCall: .systemOrange
        case .toolResult: .systemTeal
        case .capture: .systemPink
        case .systemPrompt: .secondaryLabelColor
        }
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}
