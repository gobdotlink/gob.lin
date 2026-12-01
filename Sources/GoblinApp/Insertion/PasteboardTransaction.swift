import AppKit

struct ClipboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    init?(pasteboard: NSPasteboard) {
        let count = pasteboard.changeCount
        var result: [[NSPasteboard.PasteboardType: Data]] = []
        guard let items = pasteboard.pasteboardItems else { return nil }
        for item in items {
            var representations: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // Never overwrite a clipboard whose promised representation cannot be preserved.
                guard let data = item.data(forType: type) else { return nil }
                representations[type] = data
            }
            result.append(representations)
        }
        guard count == pasteboard.changeCount else { return nil }
        self.items = result
    }

    @discardableResult
    func restore(to pasteboard: NSPasteboard) -> Bool {
        let restored = items.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations { item.setData(data, forType: type) }
            return item
        }
        pasteboard.clearContents()
        return restored.isEmpty || pasteboard.writeObjects(restored)
    }
}

/// AppKit does not report who requested the data: a read is necessary, never sufficient evidence.
final class TranscriptDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let text: String
    private let lock = NSLock()
    private var read = false
    init(text: String) { self.text = text }
    var hasBeenRead: Bool { lock.lock(); defer { lock.unlock() }; return read }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .string else { return }
        item.setString(text, forType: type)
        lock.lock()
        read = true
        lock.unlock()
    }

    enum Handoff: Equatable { case read, targetGone, clipboardChanged, timedOut }

    /// Waits for the app a paste went to to read the transcript, without messaging that app. It reads the clipboard on
    /// its main thread and waits there while this provider answers on ours, so an Accessibility call to it meanwhile
    /// only waits out its timeout, as Slack's did, and reads as a focus change although the paste lands. `stillTarget`
    /// must not message the app either.
    @MainActor func waitUntilRead(until deadline: TimeInterval, clipboardIntact: () -> Bool, stillTarget: () -> Bool) async -> Handoff {
        while !hasBeenRead {
            guard clipboardIntact() else { return .clipboardChanged }
            guard stillTarget() else { return .targetGone }
            guard ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled else { return .timedOut }
            // Short sleeps leave this thread free to answer the app as soon as it asks.
            try? await Task.sleep(for: .milliseconds(10))
        }
        return .read
    }
}
