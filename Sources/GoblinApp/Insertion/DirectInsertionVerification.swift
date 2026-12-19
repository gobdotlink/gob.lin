import Foundation

@MainActor
enum DirectInsertionVerification {
    // AX ranges count UTF-16 units. Canonically equivalent text may still be a different edit.
    static func matches(_ value: String?, _ expected: String?, verbatim: Bool) -> Bool {
        guard verbatim, let value, let expected else { return value == expected }
        return value.utf16.elementsEqual(expected.utf16)
    }

    // An accepted AX write can be a no-op; observe the editor before reporting success.
    static func wait<Value: Equatable>(expected: Value, readValue: () -> Value?, isSafe: () -> Bool,
                                       matches: (Value, Value) -> Bool = (==)) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
            guard isSafe() else { return false }
            let observed = readValue()
            guard isSafe(), !Task.isCancelled else { return false }
            if let observed, matches(observed, expected) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
