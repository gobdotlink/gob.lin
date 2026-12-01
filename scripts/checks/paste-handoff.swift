import AppKit
import ApplicationServices
import Foundation

// A paste target reads the clipboard on its main thread and waits there while gob.lin's provider answers on gob.lin's.
// This stands a windowless reader in for the target, on a private named pasteboard, and checks the wait that keeps
// gob.lin from messaging the target until it has the transcript. The general clipboard is never touched.

func expect(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--reader" {
    // The stand-in target: reads the promised transcript on its main thread, as Chromium does on Command-V.
    NSApplication.shared.setActivationPolicy(.prohibited)
    let board = NSPasteboard(name: NSPasteboard.Name(arguments[2]))
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        print(board.string(forType: .string) ?? "<nothing>", terminator: "")
        fflush(stdout)
        // Stays up a moment so the checker can ask it something once it has read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
    }
    NSApplication.shared.run()
}

@MainActor func check() async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func offer(_ text: String) -> (TranscriptDataProvider, Int) {
        let provider = TranscriptDataProvider(text: text)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        board.clearContents()
        expect(board.writeObjects([item]), "write the lazy transcript")
        return (provider, board.changeCount)
    }
    func deadline(_ seconds: Double) -> TimeInterval { ProcessInfo.processInfo.systemUptime + seconds }

    // The target reads the transcript while the wait sleeps, and gets it whole.
    let (provider, owned) = offer("transcript ")
    let reader = Process(), output = Pipe()
    reader.executableURL = URL(fileURLWithPath: arguments[0])
    reader.arguments = ["--reader", board.name.rawValue]
    reader.standardOutput = output
    try! reader.run()
    let started = ProcessInfo.processInfo.systemUptime
    let handoff = await provider.waitUntilRead(until: deadline(5), clipboardIntact: { board.changeCount == owned },
                                               stillTarget: { reader.isRunning })
    let waited = ProcessInfo.processInfo.systemUptime - started
    expect(handoff == .read, "the target's read ends the wait, not \(handoff)")
    expect(waited < 2, "the provider answers while the wait sleeps (\(waited) s)")
    // Once it has the transcript, the target answers Accessibility at once rather than after a timeout.
    if AXIsProcessTrusted() {
        let app = AXUIElementCreateApplication(reader.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var role: CFTypeRef?
        let asked = ProcessInfo.processInfo.systemUptime
        let result = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
        let took = ProcessInfo.processInfo.systemUptime - asked
        expect(result == .success && took < 0.2, "the target answers after its read (\(result.rawValue), \(took) s)")
    } else {
        print("Accessibility isn't allowed for this process, so the target's answer after its read went unchecked")
    }
    reader.waitUntilExit()
    let pasted = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    expect(pasted == "transcript ", "the target got the transcript untrimmed, not \(pasted ?? "nil")")

    // Without a read, the wait ends when the target goes, the clipboard changes or time runs out.
    let (unread, unreadCount) = offer("unread ")
    let gone = await unread.waitUntilRead(until: deadline(5), clipboardIntact: { board.changeCount == unreadCount },
                                          stillTarget: { false })
    expect(gone == .targetGone, "a target that went ends the wait")
    board.clearContents()
    let replaced = await unread.waitUntilRead(until: deadline(5), clipboardIntact: { board.changeCount == unreadCount },
                                              stillTarget: { true })
    expect(replaced == .clipboardChanged, "a newer clipboard ends the wait")
    let (late, lateCount) = offer("late ")
    let timed = ProcessInfo.processInfo.systemUptime
    let ranOut = await late.waitUntilRead(until: deadline(0.2), clipboardIntact: { board.changeCount == lateCount },
                                          stillTarget: { true })
    expect(ranOut == .timedOut, "an unread paste times out")
    expect(ProcessInfo.processInfo.systemUptime - timed < 1, "the wait keeps to its deadline")
    expect(!late.hasBeenRead, "waiting never reads the transcript itself")
    print("Paste handoff checks passed; general clipboard untouched")
}

Task { @MainActor in
    await check()
    exit(0)
}
NSApplication.shared.run()
