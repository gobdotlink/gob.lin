import AVFoundation
import Combine
import GoblinCore
import GoblinMeetings
import GoblinEngines
@testable import GoblinApp

@main
struct PermissionChecks {
    @MainActor static func main() throws {
        for microphone in [AVAuthorizationStatus.notDetermined, .denied, .restricted, .authorized] {
            for accessibility in [false, true] {
                for inputMonitoring in [false, true] {
                    let snapshot = PermissionModel.Snapshot(microphone: microphone,
                        accessibility: accessibility, inputMonitoring: inputMonitoring)
                    precondition(snapshot.ready == (microphone == .authorized && accessibility),
                        "Readiness must require microphone and Accessibility only")
                }
            }
        }

        // Supplied permission snapshots exercise warning transitions without changing any grants.
        let diagnostics = DiagnosticsModel()
        diagnostics.refresh(permissions: .init(microphone: .authorized, accessibility: false, inputMonitoring: true), secureInput: false)
        precondition(diagnostics.activeFailures[.permissions] == .requiredPermissionsMissing)
        diagnostics.refresh(permissions: .init(microphone: .authorized, accessibility: true, inputMonitoring: false), secureInput: false)
        precondition(diagnostics.activeFailures[.permissions] == nil,
            "Missing Input Monitoring must clear a previous Accessibility warning")
        diagnostics.refresh(permissions: .init(microphone: .denied, accessibility: true, inputMonitoring: false), secureInput: false)
        precondition(diagnostics.activeFailures[.microphone] == .microphonePermissionMissing)
        diagnostics.refresh(permissions: .init(microphone: .authorized, accessibility: false, inputMonitoring: false), secureInput: true)
        precondition(diagnostics.activeFailures[.permissions] == .requiredPermissionsMissing)
        precondition(diagnostics.activeFailures[.secureInput] == .secureInputEnabled)
        precondition(!DiagnosticFailure.requiredPermissionsMissing.message.contains("Input Monitoring"))
        let report = DiagnosticsReport.render(environment: diagnostics.environment,
            activeFailures: diagnostics.warnings, events: [], timings: nil)
        precondition(report.contains("Input Monitoring permission (not required): denied"))
        let allowed = PermissionModel.Snapshot(microphone: .authorized, accessibility: true, inputMonitoring: false)
        let model = PermissionModel(snapshot: allowed, monitorSystem: false)
        var retries = 0
        var callbacks: [String] = []
        model.onRetry = { retries += 1 }
        model.onRevocation = { callbacks.append("revoked:\($0.rawValue)") }
        model.onChange = { _, _ in callbacks.append("changed") }

        var publications = 0
        let publication = model.$snapshot.dropFirst().sink { _ in publications += 1 }
        model.updateSnapshot(allowed)
        precondition(publications == 0 && callbacks.isEmpty, "The once-a-second poll must not republish an unchanged snapshot")
        publication.cancel()

        var listenChanged = allowed
        listenChanged.inputMonitoring = true
        model.updateSnapshot(listenChanged)
        precondition(model.snapshot.ready && model.lastRevoked == nil && callbacks == ["changed"],
            "Informational listen-access changes must not revoke required grants")
        callbacks.removeAll()
        model.updateSnapshot(allowed)
        precondition(model.snapshot.ready && model.lastRevoked == nil && callbacks == ["changed"],
            "Listen-access revocation must remain informational")
        callbacks.removeAll()

        model.reportTapFailure(.creationFailed)
        precondition(model.snapshot == allowed && model.snapshot.ready)
        precondition(model.tapFailure == .creationFailed, "A tap failure must not rewrite a permission status")
        model.checkAgain()
        precondition(retries == 1 && callbacks.isEmpty, "Unchanged grants must still allow an explicit retry")
        model.reportTapWorking()
        precondition(model.tapFailure == nil)
        model.reportTapFailure(.runLoopSourceFailed)
        precondition(model.tapFailure == .runLoopSourceFailed, "Run-loop failure must remain distinct from creation failure")
        model.reportTapWorking()

        for permission in [PermissionModel.Permission.microphone, .accessibility] {
            var revoked = allowed
            switch permission {
            case .microphone: revoked.microphone = .denied
            case .accessibility: revoked.accessibility = false
            }
            callbacks.removeAll()
            model.updateSnapshot(revoked)
            precondition(callbacks == ["revoked:\(permission.rawValue)", "changed"], "Stop services before grant-change callbacks")
            precondition(model.lastRevoked == permission && !model.snapshot.ready)
            model.updateSnapshot(revoked)
            precondition(callbacks.count == 2, "Unchanged status must not repeat revocation callbacks")
            model.updateSnapshot(allowed)
            precondition(model.lastRevoked == nil && model.snapshot.ready)
        }
        for (status, expected) in [(AVAuthorizationStatus.notDetermined, "not_determined"), (.denied, "denied"),
                                   (.restricted, "restricted"), (.authorized, "authorized")] {
            var snapshot = allowed
            snapshot.microphone = status
            precondition(snapshot.diagnosticFields["microphone"] == expected)
        }
        var denied = allowed
        denied.accessibility = false
        model.updateSnapshot(denied)
        model.reportTapFailure(.creationFailed)
        precondition(!model.snapshot.accessibility && model.tapFailure == .creationFailed)
        model.stop()
        try checkMeetingConsent()
        print("Permission recovery probes passed (synthetic status only; no TCC, UI, or microphone access).")
        print("Permission checks passed: 16 readiness combinations, Accessibility warning recovery, microphone and Secure Input warnings, informational listen access.")
    }

    @MainActor private static func checkMeetingConsent() throws {
        let suite = "app.goblin.setup-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = URL(fileURLWithPath: ".context").appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        MeetingStorage.root = directory.appendingPathComponent("Meetings", isDirectory: true)
        let log = directory.appendingPathComponent("detection.jsonl")
        try Data("retained".utf8).write(to: log)
        let store = MeetingStore(root: MeetingStorage.root)
        let notes = MeetingNotesModel(defaults: defaults, store: store, discovers: false, vocabulary: { [] })
        let switches = SystemAudioAccess.SetupChoices()
        precondition(!switches.writeNotes && !switches.rememberVoices)
        precondition(!notes.afterEachCall && !notes.consented)
        defaults.set(true, forKey: MeetingNotesModel.automaticKey)
        precondition(notes.afterEachCall && !notes.consented)
        notes.consented = true
        precondition(!notes.afterEachCall, "manual consent must not enable automatic notes")
        notes.consented = false
        notes.afterEachCall = switches.writeNotes
        precondition(!notes.consented)
        notes.afterEachCall = true
        precondition(notes.consented && notes.afterEachCall && notes.choice == .automatic)
        let reloaded = MeetingNotesModel(defaults: defaults, store: store, discovers: false, vocabulary: { [] })
        precondition(reloaded.afterEachCall && reloaded.consented)
        reloaded.choice = .none
        precondition(reloaded.afterEachCall && reloaded.notesRecipient == nil)
        precondition(reloaded.setupNotesDetail.contains("Choose a notes model"))
        reloaded.afterEachCall = false
        reloaded.choice = .automatic
        precondition(!notes.afterEachCall)
        let codex = NotesToolInstall(tool: .codex, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                     version: "1.0", signedIn: false, signIn: nil)
        notes.usePreview(tools: [.codex: .notInstalled, .claudeCode: .notInstalled], models: [:])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("Install Codex or Claude Code"))
        notes.usePreview(tools: [.codex: .signedOut(codex), .claudeCode: .notInstalled], models: [:])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("Sign in to Codex"))
        notes.usePreview(tools: [.codex: .ready(codex)],
                         models: [.codex: [NotesModelOption(id: "gpt-5", title: "GPT-5", efforts: [], defaultEffort: nil)]])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("GPT-5 through Codex"))
        defaults.removeObject(forKey: MeetingNotesModel.automaticKey)
        precondition(notes.consented && notes.afterEachCall, "preserve legacy consent")
        defaults.set(true, forKey: MeetingsController.rememberVoicesKey)
        defaults.set(["com.apple.Safari"], forKey: MeetingsController.neverAskKey)
        func controller() -> MeetingsController {
            MeetingsController(defaults: defaults, servicesEnabled: false, speechModels: SpeechModelService(defaults: defaults),
                               gate: SpeechPriorityGate())
        }
        let meetings = controller()
        precondition(meetings.initialSetupChoices.rememberVoices && !meetings.enabled)
        let browsers = MeetingsController.callAppRows.first { $0.bundleIDs.contains("com.apple.Safari") }!
        precondition(meetings.policy(for: browsers) == nil && meetings.policy(for: "com.apple.Safari") == .never)
        meetings.setPolicy(.ask, for: browsers)
        precondition(controller().policy(for: browsers) == .ask, "An inherited Never must not return after relaunch")
        let retained = try Data(contentsOf: log)
        precondition(retained == Data("retained".utf8), "A controller without services must leave the detection log alone")
        print("Meeting setup, recording rules and notes consent checks passed.")
    }
}
