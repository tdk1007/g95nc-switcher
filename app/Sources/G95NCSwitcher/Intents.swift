import AppIntents
import G9Core

// Shortcuts / Siri actions. They compile here, but Shortcuts only lists an app's intents after Xcode's
// build step extracts their metadata (appintentsmetadataprocessor), which `swift build` doesn't run. Until the
// app gets an Xcode build, Shortcuts reaches it through "Open URL" (g95nc://switch/work) or "Run Shell
// Script" (g9 work). See app/README.md.

@available(macOS 13, *)
func runInApp(_ cmd: Command) async -> Outcome {
    await withCheckedContinuation { cont in
        DispatchQueue.main.async {
            guard let rt = delegate.runtime else {
                cont.resume(returning: Outcome(result: .failed, message: delegate.loadError ?? "not loaded")); return
            }
            delegate.queue.async { cont.resume(returning: rt.switcher.run(cmd)) }
        }
    }
}

@available(macOS 13, *)
struct SwitchMonitorIntent: AppIntent {
    static var title: LocalizedStringResource = "Switch G95NC monitor"
    static var description = IntentDescription("Switch to a mode (work, personal, mixed) or a scene.")
    @Parameter(title: "Mode or scene") var name: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let out = await runInApp(.switchTo(name))
        return .result(value: out.message)
    }
}

@available(macOS 13, *)
struct ToggleMonitorIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle G95NC monitor"
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: await runInApp(.toggle).message)
    }
}

@available(macOS 13, *)
struct UnparkIntent: AppIntent {
    static var title: LocalizedStringResource = "Bring Mac windows back"
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: await runInApp(.unpark).message)
    }
}

@available(macOS 13, *)
struct MonitorStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "G95NC monitor status"
    static var description = IntentDescription("The current mode and details, as JSON.")
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let out = await runInApp(.status)
        return .result(value: out.status?.json() ?? out.message)
    }
}

@available(macOS 13, *)
struct MonitorTriggerIntent: AppIntent {
    static var title: LocalizedStringResource = "Send G95NC trigger"
    static var description = IntentDescription("Send an automatic-switch trigger such as pc.wake; the rules decide.")
    @Parameter(title: "Trigger") var name: String
    func perform() async throws -> some IntentResult {
        await MainActor.run { delegate.trigger(AutoRunner.normalize(name)) }
        return .result()
    }
}
