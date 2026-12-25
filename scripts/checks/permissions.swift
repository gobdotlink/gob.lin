import AVFoundation
import Combine
import GoblinCore
import GoblinMeetings
import GoblinEngines
@testable import GoblinApp

@main
struct PermissionChecks {
    @MainActor static func main() async throws {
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
        try await checkMeetingConsent()
        print("Permission recovery probes passed (synthetic status only; no TCC, UI, or microphone access).")
        print("Permission checks passed: 16 readiness combinations, Accessibility warning recovery, microphone and Secure Input warnings, informational listen access.")
    }

    @MainActor private static func checkMeetingConsent() async throws {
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
        var codex = NotesToolInstall(tool: .codex, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                     version: "1.0", signedIn: false, signIn: nil)
        codex.route = CodexRoute(provider: "openai", addsInstructions: false)
        notes.usePreview(tools: [.codex: .notInstalled, .claudeCode: .notInstalled], models: [:])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("Install Codex or Claude Code"))
        notes.usePreview(tools: [.codex: .signedOut(codex), .claudeCode: .notInstalled], models: [:])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("Sign in to Codex"))
        notes.usePreview(tools: [.codex: .ready(codex)],
                         models: [.codex: [NotesModelOption(id: "gpt-5", title: "GPT-5", efforts: [], defaultEffort: nil)]])
        precondition(notes.setupNotesDetail.contains("OpenAI or Anthropic") && notes.setupNotesDetail.contains("GPT-5 through Codex"))
        precondition(notes.paused == nil && !notes.asksAboutCodexInstructions && !notes.codexUnchecked, "Codex adding nothing needs no answer")
        func route(_ route: CodexRoute?) {
            var routed = codex
            routed.route = route
            notes.usePreview(tools: [.codex: .ready(routed)], models: notes.models)
        }
        route(nil)
        precondition(notes.codexUnchecked && notes.paused == nil, "A failed check is no pause: the next request asks again")
        route(CodexRoute(provider: "openai", addsInstructions: true))
        precondition(notes.paused == .codexAddsInstructions && notes.asksAboutCodexInstructions && notes.settings?.tool == .codex)
        precondition(notes.setupNotesDetail.contains("Settings › Meeting Recording › Notes"), "Setup says where to look, not that Codex is in use")
        notes.includesCodexInstructions = true
        precondition(notes.paused == nil && defaults.bool(forKey: CodexRoute.instructionsKey))
        route(CodexRoute(provider: "acme", addsInstructions: true))
        precondition(notes.paused == .codexProvider("acme"), "A yes can't help with another provider")
        notes.usePreview(tools: [.codex: .signedOut(codex)], models: notes.models)
        precondition(notes.asksAboutCodexInstructions, "The answer can be taken back while Codex is signed out")
        route(CodexRoute(provider: "openai", addsInstructions: true))
        notes.includesCodexInstructions = false
        precondition(notes.paused == .codexAddsInstructions, "The answer can be taken back")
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
        await checkNotesDiscoveryRaces(store: store)
        print("Meeting setup, recording rules and notes consent checks passed.")
    }

    @MainActor private static func checkNotesDiscoveryRaces(store: MeetingStore) async {
        let suite = "app.goblin.notes-race." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        actor ProbeGate {
            private var results: [([NotesTool: MeetingNotesModel.ToolState], [NotesTool: [NotesModelOption]])]
            private var release: CheckedContinuation<Void, Never>?
            private var blockedPasses: Set<Int>
            private var count = 0

            init(results: [([NotesTool: MeetingNotesModel.ToolState], [NotesTool: [NotesModelOption]])], blockedPasses: Set<Int>) {
                self.results = results
                self.blockedPasses = blockedPasses
            }

            func probe() async -> ([NotesTool: MeetingNotesModel.ToolState], [NotesTool: [NotesModelOption]]) {
                count += 1
                let pass = count
                let result = results[min(pass - 1, results.count - 1)]
                if blockedPasses.contains(pass) {
                    await withCheckedContinuation { release = $0 }
                }
                return result
            }

            func waitForStart(pass: Int, timeout: Duration = .seconds(5)) async {
                let deadline = ContinuousClock.now.advanced(by: timeout)
                while count < pass || release == nil {
                    precondition(ContinuousClock.now < deadline, "Timed out waiting for discovery probe pass \(pass)")
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }

            func proceed() {
                release?.resume()
                release = nil
            }

            func passes() -> Int { count }
        }

        let codexSignedOut = NotesToolInstall(tool: .codex, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                              version: "1.0", signedIn: false, signIn: nil)
        let codexReady = NotesToolInstall(tool: .codex, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                          version: "1.0", signedIn: true, signIn: "ChatGPT")
        let claudeReady = NotesToolInstall(tool: .claudeCode, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                           version: "1.0", signedIn: true, signIn: "Claude")
        let gpt = NotesModelOption(id: "gpt-5", title: "GPT-5", efforts: [], defaultEffort: nil)
        let claude = NotesModelOption(id: "claude-sonnet", title: "Sonnet", efforts: [], defaultEffort: nil)

        // 1. Joining initial discovery via ready() does not schedule a redundant pass; explicit refresh() coalesces
        // without publishing intermediate results while a follow-up scan is still pending.
        let joinGate = ProbeGate(results: [
            ([.codex: .ready(codexReady), .claudeCode: .notInstalled], [.codex: [gpt]]),
        ], blockedPasses: [1])
        let joinNotes = MeetingNotesModel(defaults: defaults, store: store, discovers: true,
                                          probeTools: { await joinGate.probe() }, vocabulary: { [] })
        joinNotes.refresh()
        await joinGate.waitForStart(pass: 1)
        let joinWaiter = Task { @MainActor in
            Task { @MainActor in await joinGate.proceed() }
            await joinNotes.ready()
        }
        await joinWaiter.value
        let joinPasses = await joinGate.passes()
        precondition(joinPasses == 1 && joinNotes.tools[.codex] == .ready(codexReady),
                     "Joining initial discovery must not trigger an extra probe pass")

        let coalesceGate = ProbeGate(results: [
            ([.codex: .signedOut(codexSignedOut), .claudeCode: .ready(claudeReady)], [.claudeCode: [claude]]),
            ([.codex: .ready(codexReady), .claudeCode: .ready(claudeReady)], [.codex: [gpt], .claudeCode: [claude]]),
        ], blockedPasses: [1, 2])
        let coalesceNotes = MeetingNotesModel(defaults: defaults, store: store, discovers: true,
                                              probeTools: { await coalesceGate.probe() }, vocabulary: { [] })
        coalesceNotes.refresh()
        await coalesceGate.waitForStart(pass: 1)
        coalesceNotes.refresh()
        await coalesceGate.proceed()
        await coalesceGate.waitForStart(pass: 2)
        precondition(coalesceNotes.tools.isEmpty && coalesceNotes.scanning,
                     "Intermediate discovery results must not publish while a coalesced rescan is pending")
        await coalesceGate.proceed()
        await coalesceNotes.ready()
        precondition(!coalesceNotes.scanning && coalesceNotes.tools[.codex] == .ready(codexReady),
                     "Overlapping refresh must run a follow-up pass before ready() returns")
        let passCount = await coalesceGate.passes()
        precondition(passCount == 2, "Expected coalesced second discovery pass")

        // 2. Manual write reserves writing before awaiting ready(), does not persist consent if the route changed,
        // preserves an unavailable override's instruction for Try Again, and clears stale retry state on route rejection.
        let raceGate = ProbeGate(results: [
            ([.codex: .notInstalled, .claudeCode: .ready(claudeReady)], [.claudeCode: [claude]]),
            ([.codex: .ready(codexReady), .claudeCode: .ready(claudeReady)], [.codex: [gpt], .claudeCode: [claude]]),
            ([.codex: .signedOut(codexSignedOut), .claudeCode: .ready(claudeReady)], [.claudeCode: [claude]]),
        ], blockedPasses: [2, 3])
        let raceNotes = MeetingNotesModel(defaults: defaults, store: store, discovers: true,
                                          probeTools: { await raceGate.probe() }, vocabulary: { [] })
        await raceNotes.ready()
        precondition(raceNotes.settings?.tool == .claudeCode && !raceNotes.consented)
        let disclosedTool = raceNotes.settings?.tool
        // Seed an unavailable failure first so we verify route rejection clears superseded retry state.
        let oldOverride = NotesSettings(tool: .codex, model: gpt.id, ask: "old instruction")
        _ = await raceNotes.write("meeting-1", override: oldOverride, consent: true, stillWanted: { true })
        precondition(raceNotes.failedRequests["meeting-1"]?.ask == "old instruction" && !raceNotes.consented)
        raceNotes.refresh()
        await raceGate.waitForStart(pass: 2)
        let writeTask = Task { @MainActor in
            Task { @MainActor in
                precondition(raceNotes.writing.contains("meeting-1"),
                             "Manual write must reserve the meeting in writing before awaiting discovery")
                await raceGate.proceed()
            }
            return await raceNotes.write("meeting-1", consent: true, stillWanted: {
                raceNotes.settings?.tool == disclosedTool
            })
        }
        let wrote = await writeTask.value
        precondition(!wrote, "Route change during discovery must abort the write")
        precondition(!raceNotes.consented, "Aborted write must not persist consent for a different recipient")
        precondition(!raceNotes.writing.contains("meeting-1"), "Aborted write must release its writing reservation")
        precondition(raceNotes.failures["meeting-1"] == nil && raceNotes.failedRequests["meeting-1"] == nil,
                     "Rejected manual write must clear superseded failure and retry state")

        // Pass 3: Codex signs out while Best Available switches to Claude Code; explicit Codex override keeps new ask,
        // and generic Try Again stays disabled rather than sending to Anthropic.
        let newOverride = NotesSettings(tool: .codex, model: gpt.id, ask: "new instruction")
        raceNotes.refresh()
        await raceGate.waitForStart(pass: 3)
        let overrideTask = Task { @MainActor in
            Task { @MainActor in
                precondition(raceNotes.writing.contains("meeting-1"),
                             "Override write must reserve the meeting in writing before awaiting discovery")
                await raceGate.proceed()
            }
            return await raceNotes.write("meeting-1", override: newOverride, consent: true, stillWanted: {
                raceNotes.settings?.tool == .codex
            })
        }
        let overrideWrote = await overrideTask.value
        precondition(!overrideWrote && !raceNotes.consented)
        precondition(raceNotes.failedRequests["meeting-1"]?.ask == "new instruction",
                     "Unavailable override must retain its latest instruction for Try Again")
        precondition(!raceNotes.canRetry("meeting-1"),
                     "Try Again beside a Codex sign-in error must stay disabled when Best Available switched to Claude Code")

        // 3. afterProcessing reserves writing before awaiting discovery and releases on early exit.
        let autoSuite = "app.goblin.notes-auto." + UUID().uuidString
        let autoDefaults = UserDefaults(suiteName: autoSuite)!
        defer { autoDefaults.removePersistentDomain(forName: autoSuite) }
        let autoGate = ProbeGate(results: [
            ([.codex: .notInstalled, .claudeCode: .notInstalled], [:]),
        ], blockedPasses: [1])
        let autoNotes = MeetingNotesModel(defaults: autoDefaults, store: store, discovers: true,
                                          probeTools: { await autoGate.probe() }, vocabulary: { [] })
        autoNotes.afterEachCall = true
        let autoTask = Task { await autoNotes.afterProcessing("meeting-auto") }
        await autoGate.waitForStart(pass: 1)
        precondition(autoNotes.writing.contains("meeting-auto"),
                     "afterProcessing must reserve the meeting in writing before awaiting discovery")
        await autoGate.proceed()
        let autoWrote = await autoTask.value
        precondition(!autoWrote && !autoNotes.writing.contains("meeting-auto"),
                     "afterProcessing must release its writing reservation on exit")
    }
}
