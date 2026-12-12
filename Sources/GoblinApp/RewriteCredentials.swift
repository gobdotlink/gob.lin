import Foundation
import GoblinCore

/// Load the key before dictation, then reuse the credential (or failure) for this launch.
/// Keeps voice submissions prompt-free once keys move back to Keychain (see RewriteKeyStore).
@MainActor
final class RewriteCredentials {
    private let load: (RewriteSettings) throws -> String
    // Provider and endpoint: Custom and a named provider at the same address hold different keys.
    private var scope: String?
    private var credential: Result<String, Error>?
    /// A command can detect a replacement key without retaining the key in its session.
    private(set) var revision = UUID()

    init(load: @escaping (RewriteSettings) throws -> String = { try RewriteKeyStore.load(for: $0) }) {
        self.load = load
    }

    func prepare(for settings: RewriteSettings) throws {
        // The level is per profile, so any take may clean up while the switch is on.
        guard settings.enabled else { reset(); return }
        let scope = try Self.scope(settings)
        guard self.scope != scope else { return }
        revision = UUID()
        self.scope = scope
        let result = Result { try load(settings) }
        credential = result
        _ = try result.get()
    }

    /// Never read the key store here: processing a transcript must not open an auth dialog.
    func key(for settings: RewriteSettings) throws -> String {
        guard scope == (try Self.scope(settings)), let credential else {
            throw RewriteFailure.configuration("Save AI cleanup settings to authorize the provider key before dictating.")
        }
        return try credential.get()
    }

    func reset() { scope = nil; credential = nil; revision = UUID() }

    private static func scope(_ settings: RewriteSettings) throws -> String {
        // The on-device provider has no endpoint or key; it still needs a stable scope.
        settings.provider.runsOnDevice ? settings.provider.rawValue : settings.provider.rawValue + " " + (try settings.endpoint().absoluteString)
    }
}
