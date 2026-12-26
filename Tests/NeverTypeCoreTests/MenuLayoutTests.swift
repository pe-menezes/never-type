import Foundation
import Testing
@testable import NeverTypeCore

/// Which lines the menu builds, given the state it read when it opened.
///
/// The verdict that produced this layout was about the state where everything
/// works: the menu opened with six lines of grey text before anything you could
/// click. That is the first test here, and it is an equality against the whole
/// list, not a search for what should be missing: a menu is an ordered thing,
/// and the order is half of the complaint.
@Suite("Menu layout")
struct MenuLayoutTests {

    /// The six lines the verdict was about, plus the notice that comes with the
    /// login item. None of them takes a click.
    private static let unclickable: [MenuLayout.Row] = [
        .trigger, .gestureHint, .model, .version,
        .microphoneMissing, .accessibilityMissing, .loginItemTurnedOff,
    ]

    private func conditions(microphone: MicrophoneAccess = .authorized,
                            accessibility: Bool = true,
                            option: Bool = false,
                            history: Int = 0,
                            kept: Bool = false,
                            pending: Int = 0,
                            dictating: Bool = false,
                            again: Bool = false,
                            trigger: String = "Right ⌘",
                            handsFree: Bool = true,
                            handsFreeKey: String? = nil,
                            startsAtLogin: Bool = false,
                            needsApproval: Bool = false,
                            pillAlwaysVisible: Bool = true,
                            pausesMedia: Bool = true,
                            updateCheck: Bool = false) -> MenuLayout.Conditions {
        MenuLayout.Conditions(microphone: microphone,
                              accessibilityAuthorized: accessibility,
                              showsDiagnostics: option,
                              historyCount: history,
                              keptFiles: kept,
                              pendingAudio: pending,
                              dictating: dictating,
                              transcribingAgain: again,
                              triggerLabel: trigger,
                              handsFreeEnabled: handsFree,
                              handsFreeKeyLabel: handsFreeKey,
                              startsAtLogin: startsAtLogin,
                              loginItemNeedsApproval: needsApproval,
                              pillAlwaysVisible: pillAlwaysVisible,
                              pausesMedia: pausesMedia,
                              updateCheckAvailable: updateCheck)
    }

    @Test("with everything in order the menu holds nothing you cannot click")
    func theDefaultMenu() {
        let rows = MenuLayout.rows(for: conditions(history: 30))

        #expect(rows == [
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
            .separator,
            .copyLastTranscription,
            .history(count: 30),
            .clearHistory,
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ])
        for dead in Self.unclickable {
            #expect(!rows.contains(dead), "\(dead) takes no click and it was in the default menu")
        }
    }

    /// Option restores the four lines that left, each one back where it used to
    /// be: the trigger and its summary open the menu, the model and the version
    /// sit above the login item.
    @Test("Option brings the four diagnostic lines back, and touches nothing else")
    func optionShowsTheDiagnostics() {
        let rows = MenuLayout.rows(for: conditions(option: true, history: 30))

        #expect(rows == [
            .trigger,
            .gestureHint,
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
            .separator,
            .copyLastTranscription,
            .history(count: 30),
            .clearHistory,
            .separator,
            .model,
            .version,
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ])
    }

    /// The state that has something to say says it first. Without Accessibility
    /// the trigger does not even start a recording, so the line and the way out
    /// of it open the menu, above the settings.
    @Test("a missing Accessibility opens the menu, with its settings item under it")
    func accessibilityMissing() {
        let rows = MenuLayout.rows(for: conditions(accessibility: false, history: 30))

        #expect(Array(rows.prefix(4)) == [
            .accessibilityMissing,
            .openAccessibilitySettings,
            .separator,
            .hotkey(trigger: "Right ⌘"),
        ])
        #expect(!rows.contains(.microphoneMissing), "the microphone was granted")
    }

    /// The microphone line comes with its way out, like the Accessibility one.
    /// It used to come alone, on the idea that macOS asks once at launch; on
    /// 2026-10-15 a person got the Accessibility prompt and never the
    /// microphone one, and the menu had nothing to offer.
    @Test("a denied or restricted microphone shows its line with its settings item under it",
          arguments: [MicrophoneAccess.denied, .restricted])
    func microphoneMissing(access: MicrophoneAccess) {
        let rows = MenuLayout.rows(for: conditions(microphone: access))

        #expect(rows == [
            .microphoneMissing,
            .openMicrophoneSettings,
            .separator,
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ])
    }

    /// Audit B2: never answered, the app may not be in the Microphone list
    /// yet, and that page has no + button. The way out is the prompt, so the
    /// item asks again instead of sending the person to a list with nothing
    /// to turn on.
    @Test("a microphone never answered offers to ask again, never the Settings page")
    func undeterminedMicrophoneAsksAgain() {
        let rows = MenuLayout.rows(for: conditions(microphone: .notDetermined))

        #expect(Array(rows.prefix(4)) == [
            .microphoneMissing,
            .askForMicrophone,
            .separator,
            .hotkey(trigger: "Right ⌘"),
        ])
        #expect(!rows.contains(.openMicrophoneSettings),
                "the Microphone page may not list the app yet: \(rows)")
    }

    @Test("a granted microphone takes no line and no item")
    func microphoneGrantedHasNoItem() {
        let rows = MenuLayout.rows(for: conditions(microphone: .authorized, accessibility: false))

        #expect(!rows.contains(.microphoneMissing))
        #expect(!rows.contains(.openMicrophoneSettings))
        #expect(!rows.contains(.askForMicrophone))
    }

    @Test("with both permissions missing both lines show, Accessibility first")
    func bothPermissionsMissing() {
        let denied = MenuLayout.rows(for: conditions(microphone: .denied, accessibility: false))
        let unanswered = MenuLayout.rows(for: conditions(microphone: .notDetermined, accessibility: false))

        #expect(Array(denied.prefix(5)) == [
            .accessibilityMissing,
            .openAccessibilitySettings,
            .microphoneMissing,
            .openMicrophoneSettings,
            .separator,
        ])
        #expect(Array(unanswered.prefix(5)) == [
            .accessibilityMissing,
            .openAccessibilitySettings,
            .microphoneMissing,
            .askForMicrophone,
            .separator,
        ])
    }

    /// `Sources/NeverType/` is not importable from here, so the alert and the
    /// item are held by the text of `main.swift`: the oracle the repository
    /// uses for the executable target (`.vibeflow/conventions.md`, Team
    /// Conventions). The behavior itself is checked by hand.
    ///
    /// Each call is looked for inside the body that has to make it, never
    /// anywhere in the file: audit B1 found `showMicrophoneRequiredAlert()`
    /// matching its own declaration, and the test stayed green with the call
    /// deleted from the trigger.
    @Test("the app draws the microphone items and alerts, and opens the Microphone page")
    func microphoneWiring() throws {
        let source = try Self.mainSource()
        #expect(source.components(separatedBy: "\"Open Microphone Settings…\"").count - 1 == 1,
                "expected the menu item once")
        #expect(source.components(separatedBy: "\"Ask for Microphone Access…\"").count - 1 == 1,
                "expected the menu item once")
        let openItem = try Self.body(of: "case .openMicrophoneSettings:", in: source)
        #expect(openItem.contains("#selector(openMicrophoneSettings)"))
        let askItem = try Self.body(of: "case .askForMicrophone:", in: source)
        #expect(askItem.contains("#selector(askForMicrophoneFromMenu)"))
        let opener = try Self.body(of: "@objc private func openMicrophoneSettings() {", in: source)
        #expect(opener.contains("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"))

        // Denied or restricted: the alert that opens the Microphone page. The
        // trigger reaching it after returning false is `DictationCycleTests`
        // (`pressWithRefusedMicrophone`); here, that the cycle's request is
        // this alert and nothing else.
        let refused = try Self.body(of: "func presentMicrophoneAlert() {", in: source)
        #expect(Self.codeLines(refused) == ["showMicrophoneRequiredAlert()"],
                "the trigger with a refused microphone must reach its alert:\n\(refused)")
        try Self.expectAlert("private func showMicrophoneRequiredAlert() {", in: source,
                             title: "\"NeverType needs Microphone access\"",
                             text: "\"Recording did not start. Enable NeverType in System Settings › Privacy & Security › Microphone, then try again.\"",
                             buttons: ["\"Open System Settings\"", "\"Not Now\""],
                             shown: ["if alert.runModal() == .alertFirstButtonReturn {",
                                     "openMicrophoneSettings()",
                                     "}"])
        #expect(try Self.body(of: "private func showMicrophoneRequiredAlert() {", in: source)
            .contains("openMicrophoneSettings()"))

        // Launch goes through the Core rule that waits for the microphone
        // answer, never the two calls side by side.
        #expect(source.components(separatedBy: "LaunchPermissions.run(").count - 1 == 1)
        #expect(!source.contains("requestMicrophoneAccess()\n        warnIfAccessibilityMissing()"),
                "the two prompts back to back are the race this replaced")
    }

    /// Audit D1: the trigger with a microphone never answered. With a request
    /// in flight the waiting alert comes at once; with none, the app asks
    /// again and the same alert comes when the wait ends with no answer.
    @Test("the trigger with an unanswered microphone reaches the request and the waiting alert")
    func undeterminedMicrophoneWiring() throws {
        let source = try Self.mainSource()

        // The launch request is the one a trigger can find in flight.
        let launch = try Self.body(of: "func applicationDidFinishLaunching(_ notification: Notification) {", in: source)
        #expect(launch.contains("requestMicrophone: { await self.microphoneRequest.ask { await self.askForMicrophone() } }"),
                "the launch request must go through the request in flight:\n\(launch)")

        // The decision and the order are the cycle's (`DictationCycleTests`,
        // `pressWithRequestInFlight` and `pressWithUnansweredMicrophone`);
        // here, that what it reads and asks for is the app's own.
        let pending = try Self.body(of: "var microphoneRequestPending: Bool {", in: source)
        #expect(Self.codeLines(pending) == ["microphoneRequest.isPending"],
                "the trigger must tell the rule whether a request is in flight:\n\(pending)")

        let waiting = try Self.body(of: "func presentMicrophoneWaitingAlert() {", in: source)
        #expect(Self.codeLines(waiting) == ["showMicrophoneWaitingAlert()"],
                "with a request in flight the trigger must show the alert:\n\(waiting)")

        let asking = try Self.body(of: "func askMicrophoneAgain() {", in: source)
        #expect(Self.codeLines(asking) == ["askAgainForMicrophone()"],
                "the unanswered trigger must ask again:\n\(asking)")
        let menuAction = try Self.body(of: "@objc private func askForMicrophoneFromMenu() {", in: source)
        #expect(menuAction.contains("askAgainForMicrophone()"))

        let again = try Self.body(of: "private func askAgainForMicrophone() {", in: source)
        #expect(again.contains("await self.microphoneRequest.askAgain("))
        #expect(again.contains("request: { await self.askForMicrophone() }"))
        #expect(again.contains("onNoAnswer: { self.showMicrophoneWaitingAlert() }"),
                "the alert after the wait must be wired:\n\(again)")

        try Self.expectAlert("private func showMicrophoneWaitingAlert() {", in: source,
                             title: "\"NeverType is waiting for the microphone answer\"",
                             text: "\"Recording did not start. The macOS prompt may be behind other windows. If there is none, quit NeverType and open it again: it asks at launch.\"",
                             buttons: ["\"OK\""],
                             shown: ["_ = alert.runModal()"],
                             logged: ["log(\"microphone: waiting alert shown\")"])
    }

    /// The key without a model (never-type-nucleo part 2b). The decision and
    /// the order are the cycle's (`pressWithoutModel`); here, that the state
    /// it reads is the app's own record of the load, and that its alert is
    /// one more behind the shared gate, with one button, since there is no
    /// page to open: the way out is to fix what the reason names and reopen.
    /// The reason is `modelStatus`, written before `modelState` at the end of
    /// the load, so a `.notLoaded` always finds it there.
    @Test("the trigger without a model reaches its alert, which gives the load's reason")
    func modelMissingWiring() throws {
        let source = try Self.mainSource()
        try Self.expectAlert("private func showModelMissingAlert() {", in: source,
                             title: "\"NeverType could not load its model\"",
                             text: "DictationAttempt.modelWarningText(reason: modelStatus)",
                             buttons: ["\"OK\""],
                             shown: ["_ = alert.runModal()"])
    }

    /// The microphone that does not answer (2026-12-26). When it comes is the
    /// cycle's (`stuckMicrophoneIsExplained`), and what it says is
    /// `MicrophoneUsersTests`; here, that it is one more behind the shared
    /// gate, with one button.
    @Test("a microphone that does not answer reaches its alert, which names the apps that hold it")
    func stuckMicrophoneWiring() throws {
        let source = try Self.mainSource()
        try Self.expectAlert("private func showMicrophoneStuckAlert(apps: [String]) {", in: source,
                             title: "\"The microphone is not answering\"",
                             text: "MicrophoneUsers.stuckText(apps: apps)",
                             buttons: ["\"OK\""],
                             shown: ["_ = alert.runModal()"])
    }

    /// A second copy launched together with the first used to read both files
    /// before the lock sent it away. Both read a file that could not be read,
    /// one set it aside, the other's rename failed, and that copy saved
    /// nothing until it was reopened (`UnreadableFile.Load.blocked`,
    /// never-type-nucleo part 2b). The recovery of a `recording.wav` is held
    /// the same way since part 3: before the lock, a second copy would take
    /// the first's recording in progress to `pending/`. The lock, the log, the
    /// two reads, each problem in the log and the recovery, in that order,
    /// with no read or recovery anywhere else in the file.
    @Test("the history, the vocabulary and the kept audio are read only after the instance lock, and logged")
    func personFilesAfterTheLock() throws {
        let source = try Self.mainSource()
        let code = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        // The type's own name before the parenthesis, not the end of a longer
        // one: `openVocabulary(` is a selector, not a read.
        func makes(_ type: String, _ line: String) -> Bool {
            line.components(separatedBy: type + "(").dropLast().contains { before in
                !(before.last.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false)
            }
        }
        #expect(code.filter { makes("TranscriptHistory", $0) } == [
            "history = TranscriptHistory(url: Self.historyURL)",
        ], "the history is read in one place")
        #expect(code.filter { makes("Vocabulary", $0) } == [
            "vocabulary = Vocabulary(url: Self.vocabularyURL)",
        ], "the vocabulary is read in one place")
        #expect(code.filter { $0.hasPrefix("private var history") || $0.hasPrefix("private let history")
                              || $0.hasPrefix("private lazy var history") } == [
            "private var history: TranscriptHistory!",
        ], "a property with a value would read the file when the delegate is made, before the lock")
        #expect(code.filter { $0.hasPrefix("private var vocabulary:") || $0.hasPrefix("private let vocabulary")
                              || $0.hasPrefix("private lazy var vocabulary =") } == [
            "private var vocabulary: Vocabulary!",
        ], "a property with a value would read the file when the delegate is made, before the lock")
        #expect(code.filter { $0.contains(".recover()") } == [
            "if let line = keptAudio.recover() { log(line) }",
        ], "the recovery runs in one place")

        let launch = Self.codeLines(try Self.body(
            of: "func applicationDidFinishLaunching(_ notification: Notification) {", in: source))
        let order = [
            "guard Self.acquireInstanceLock() else {",
            "let ranBefore = startLog()",
            "history = TranscriptHistory(url: Self.historyURL)",
            "vocabulary = Vocabulary(url: Self.vocabularyURL)",
            "for problem in [history.loadProblem, vocabulary.loadProblem] {",
            "if let problem { log(problem) }",
            "if let line = keptAudio.recover() { log(line) }",
        ]
        let positions = order.map { launch.firstIndex(of: $0) }
        #expect(positions.allSatisfy { $0 != nil }, "launch:\n\(launch)")
        let found = positions.compactMap { $0 }
        #expect(found == found.sorted() && found.first == 0,
                "the lock first, then the log, the two reads, the problems and the recovery: \(positions)")
    }

    /// The `permissions:` line at launch, before the prompts, and the call
    /// that writes it. Audit S16 removed the first and stayed green.
    @Test("the permissions line is written at launch, before and after the prompts")
    func permissionLineWiring() throws {
        let source = try Self.mainSource()
        let launch = try Self.body(of: "func applicationDidFinishLaunching(_ notification: Notification) {", in: source)
        let before = try #require(launch.range(of: "logPermissionsIfChanged()"),
                                  "no permissions line at launch")
        let run = try #require(launch.range(of: "LaunchPermissions.run("))
        #expect(before.upperBound <= run.lowerBound, "the first line has to come before the prompts")
        #expect(launch[run.upperBound...].contains("self.logPermissionsIfChanged()"),
                "and another one after them")

        let writer = try Self.body(of: "private func logPermissionsIfChanged(microphone: MicrophoneAccess = .current,", in: source)
        #expect(writer.contains("permissionLog.lineIfChanged("))
        #expect(writer.contains("log(line)"), "the line has to reach the log:\n\(writer)")
    }

    /// The icon slashed with both permissions granted, until the first trigger
    /// (2026-10-16 08:28). The app now re-reads the two permissions while one
    /// is missing, and each change writes the `permissions:` line and redraws
    /// by the Core rule, which keeps the model's slash (`StatusIcon`). The
    /// watch stops itself in Core; what is held here is that the app starts
    /// it, reads the system with it, and redraws from what it reads.
    ///
    /// Audits A1 and A2 of part 1b: calls looked for anywhere in a body, or a
    /// line held while the condition around it was not, let sabotages through
    /// with every test green, two of them bringing back the slash of 08:28.
    /// The decisions live in Core, under test, and every binding left here is
    /// held line by line and whole, like `expectAlert`: a condition negated,
    /// branches swapped, a call deleted, an exit ahead of it or a constant in
    /// place of a system read each change a line.
    @Test("the app re-reads the permissions while one is missing, and redraws by the Core rule")
    func permissionWatchWiring() throws {
        let source = try Self.mainSource()

        let property = try Self.body(of: "private lazy var permissionWatch = PermissionWatch(", in: source)
        #expect(Self.codeLines(property) == [
            "read: { PermissionReading.current },",
            "onChange: { [weak self] reading in self?.permissionsChanged(reading) })",
        ], "the watch reads the system every second, the default, and a change reaches the app:\n\(property)")

        let changed = try Self.body(of: "private func permissionsChanged(_ reading: PermissionReading) {", in: source)
        #expect(Self.codeLines(changed) == [
            "logPermissionsIfChanged(microphone: reading.microphone, accessibility: reading.accessibilityGranted)",
            "renderResting(reading)",
        ], "a change writes the permissions line and redraws, and nothing else:\n\(changed)")

        // The signature too: its default is the system read every caller
        // but the watch relies on.
        let resting = try Self.body(of: "private func renderResting(_ permissions: PermissionReading = .current) {", in: source)
        #expect(Self.codeLines(resting) == [
            "if let visual = StatusIcon.redraw(permissions: permissions, recording: recorder.isRecording,",
            "transcribing: cycle.isTranscribing, model: modelState,",
            "failing: cycle.showsFailure) {",
            "render(visual)",
            "}",
        ], "the resting icon is what the Core rule says, drawn as it says, with the failure the cycle shows:\n\(resting)")
    }

    /// Launch, whole: the lock, the log, the audio component lookup off the
    /// main thread (`AudioComponentsTests`), the status item, the monitor and
    /// the pill, then the permissions (the line, the prompts in their order
    /// with the system reads, the redraw by the rule, the line again and the
    /// watch) and the model load ending by the Core rule. Audit M10 moved the
    /// watch into the model's failure branch, and the case of 08:28 went
    /// unwatched.
    ///
    /// Held from the first line to the last. Reaudit 2 of part 1b: with a
    /// window of lines found by an anchor, an exit or an always-false `if`
    /// written just outside it switched off the prompts, the watch or the
    /// model load, with the 296 tests green (X-AB1 to X-AB3, X-MD1, X-MD2).
    @Test("launch asks in order, redraws by the rule, watches and loads the model, held whole")
    func launchWiring() throws {
        let source = try Self.mainSource()
        let launch = try Self.body(of: "func applicationDidFinishLaunching(_ notification: Notification) {", in: source)
        #expect(Self.codeLines(launch) == [
            "guard Self.acquireInstanceLock() else {",
            "NSRunningApplication",
            ".runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? \"com.nevertype.app\")",
            ".first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }?",
            ".activate()",
            "NSApp.terminate(nil)",
            "return",
            "}",
            "let ranBefore = startLog()",
            "Task {",
            "let line = await AudioComponents.warmUp()",
            "self.log(line)",
            "}",
            "history = TranscriptHistory(url: Self.historyURL)",
            "vocabulary = Vocabulary(url: Self.vocabularyURL)",
            "for problem in [history.loadProblem, vocabulary.loadProblem] {",
            "if let problem { log(problem) }",
            "}",
            "if let line = keptAudio.recover() { log(line) }",
            "removeLegacyTranscriptFile()",
            "storeFirstPauseMedia(ranBefore: ranBefore)",
            "statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)",
            "render(.idle)",
            "menu.delegate = self",
            "statusItem.menu = menu",
            "overlay.menu = menu",
            "if let saved = HotkeyMonitor.Trigger.named(UserDefaults.standard.string(forKey: Self.triggerKey)) {",
            "setTrigger(saved)",
            "}",
            "setHandsFreeTrigger(HotkeyMonitor.Trigger.named(UserDefaults.standard.string(forKey: Self.handsFreeTriggerKey)))",
            "monitor.handsFreeEnabled = Self.handsFreeIsOn",
            "monitor.onEvent = { [weak self] event in self?.cycle.handle(event) ?? false }",
            "recorder.onLevel = { [weak self] level in self?.overlay.push(level: level) }",
            "recorder.onError = { [weak self] message in self?.cycle.recorderFailed(message) }",
            "recorder.onDiagnostic = { [weak self] message in self?.log(message) }",
            "monitor.start()",
            "overlay.showIdle()",
            "refreshHoverHint()",
            "logPermissionsIfChanged()",
            "Task { @MainActor in",
            "await LaunchPermissions.run(",
            "microphone: { MicrophoneAccess.current },",
            "accessibilityGranted: { HotkeyMonitor.hasAccessibilityPermission },",
            "requestMicrophone: { await self.microphoneRequest.ask { await self.askForMicrophone() } },",
            "requestAccessibility: { self.warnIfAccessibilityMissing() })",
            "self.renderResting()",
            "self.logPermissionsIfChanged()",
            "self.permissionWatch.start()",
            "}",
            "Task {",
            "await transcription.prepare()",
            "let status = await transcription.currentStatus()",
            "self.modelStatus = status",
            "self.log(\"model: \\(status)\")",
            "self.modelState = await ModelState.afterLoad(",
            "loaded: { await self.transcription.didLoad() },",
            "devices: { await self.transcription.deviceList() },",
            "metalActive: { await self.transcription.isMetalActive() },",
            "log: { self.log($0) })",
            "self.renderResting()",
            "}",
            "log(\"ready. trigger: \\(monitor.trigger.label) · hands-free: \\(monitor.handsFreeEnabled ? \"on\" : \"off\")\"",
            "+ \" · pill: \\(overlay.alwaysVisible ? \"always visible\" : \"only while dictating\")\"",
            "+ \" · pause media: \\(Self.pausesMedia ? \"on\" : \"off\")\")",
            "log(\"insertion: clipboard given back after \\(TextInjector.restoreDelay) s · focus checked before pasting: \\(PasteTarget.isCheckEnabled ? \"yes\" : \"no\")\")",
        ], "launch, line by line:\n\(launch)")

        // The key and the recorder's error reach the one cycle, and the cycle
        // answers to this delegate. What it does with them is
        // `DictationCycleTests`; the recorder error is `recorderErrorMidRecording`.
        let code = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        #expect(code.filter { $0.contains("DictationCycle(") } == [
            "private lazy var cycle = DictationCycle(surroundings: self)",
        ], "one cycle, answering to the delegate")

        // Every member the delegate gives the cycle, and no other: a member
        // added here is one no oracle below holds. Each body is held, line
        // by line, by the oracle of the path that uses it.
        let surroundings = try Self.body(of: "extension AppDelegate: DictationSurroundings {", in: source)
        let members = Self.codeLines(surroundings).filter { $0.hasPrefix("var ") || $0.hasPrefix("func ") }
        #expect(members == [
            "var microphoneAccess: MicrophoneAccess {",
            "var accessibilityGranted: Bool {",
            "var microphoneRequestPending: Bool {",
            "var modelLoadState: ModelState {",
            "var isRecording: Bool {",
            "var mediaPauseEnabled: Bool {",
            "var recordedSamples: [Float] {",
            "var vocabularyPrompt: String? {",
            "var triggerLabel: String {",
            "func logPermissions(microphone: MicrophoneAccess, accessibility: Bool) {",
            "func watchPermissions() {",
            "func drawIcon(_ visual: StatusVisual) {",
            "func settleIconAtRest() {",
            "func writeLog(_ line: String) {",
            "func presentAccessibilityAlert() {",
            "func askMicrophoneAgain() {",
            "func presentMicrophoneWaitingAlert() {",
            "func presentMicrophoneAlert() {",
            "func presentModelAlert() {",
            "func appsUsingTheMicrophone() async -> [String] {",
            "func presentMicrophoneStuckAlert(apps: [String]) {",
            "func startRecording() throws {",
            "func stopRecording() -> RecordingEnd? {",
            "func cancelRecording() {",
            "func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? {",
            "func pauseMedia() -> MediaPause.Start {",
            "func resumeMedia() async -> MediaPause.End {",
            "func playStartTone() {",
            "func playStopTone() {",
            "func playLatchTone() {",
            "func playDiscardTone() {",
            "func showPill() {",
            "func hidePill() {",
            "func pillTranscribing() {",
            "func pillLatched() {",
            "func pillFailed() {",
            "func pillProgress(percent: Int) {",
            "func transcribe(_ samples: [Float], prompt: String?,",
            "func applyReplacements(to text: String) -> String {",
            "func addToHistory(_ text: String) -> Bool {",
            "func insert(_ text: String) -> TextInjector.Outcome {",
            "func waitBeforeSettling() async {",
            "func pendingAudioOldestFirst() -> [URL] {",
            "func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {",
            "func pendingAudioExists(_ url: URL) -> Bool {",
            "func promotePendingAudio(_ url: URL) -> String? {",
        ], "the members the cycle is given:\n\(members)")
        // Every line of the extension is a member, a body held below, or a
        // closing brace: nothing between two members.
        #expect(Self.codeLines(surroundings).count == 46 * 3 + 2,
                "46 members of one line each, the transcription's on three:\n\(surroundings)")
    }

    /// Quitting with the model loaded ended in SIGABRT on 2026-12-22: the
    /// `exit()` that `NSApplication.terminate(_:)` calls runs ggml's Metal
    /// destructor, which aborts on the model still in GPU memory
    /// (`docs/pitfalls.md`). The handler that exits first is registered at the
    /// end of the app's life, so it runs ahead of ggml's.
    ///
    /// Held whole, with `_exit(` once in all of `Sources/`. Each of these
    /// brings the abort back, or the lost vocabulary, with every other test
    /// green: deleting the method; replacing the registration with a direct
    /// `_exit(0)`, which skips `windowWillClose` and the vocabulary window's
    /// save; moving the registration to launch, where it lands before ggml's
    /// own and runs after it.
    @Test("quitting registers the clean exit at the end of the app's life, held whole")
    func terminateWiring() throws {
        let source = try Self.mainSource()
        let terminate = try Self.body(of: "func applicationWillTerminate(_ notification: Notification) {", in: source)
        #expect(Self.codeLines(terminate) == [
            "atexit { _exit(0) }",
        ], "the end of the app's life registers the clean exit, and nothing else:\n\(terminate)")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { ["swift", "c", "h", "m"].contains($0.pathExtension) }
        #expect(files.contains { $0.lastPathComponent == "main.swift" }, "the walk reached main.swift: \(files)")
        let exits = try files.flatMap { file in
            try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") && !$0.hasPrefix("*") && $0.contains("_exit(") }
                .map { "\(file.lastPathComponent): \($0)" }
        }
        #expect(exits == ["main.swift: atexit { _exit(0) }"],
                "one _exit in the code, the one registered at the end of the app's life: \(exits)")
    }

    /// The model state is recorded in one place, the end of the load held
    /// whole in `launchWiring`. Audit A2 of part 1b: `if loaded {` turned into
    /// `if !loaded {` there slashed every working Mac with the suite green.
    @Test("the model state is recorded once, at the end of the load")
    func modelLoadWiring() throws {
        let source = try Self.mainSource()
        let assignments = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") && $0.contains("modelState =") }
        #expect(assignments == [
            "private var modelState = ModelState.loading",
            "self.modelState = await ModelState.afterLoad(",
        ], "the model state is recorded once, at the end of the load: \(assignments)")
    }

    /// The trigger, from the reads to the recording: read once, write the
    /// line, watch again, decide, and each refusal draws the slash, says why
    /// and reaches its alert or the new request, returning the refusal.
    /// Audit M11 of part 1b moved the watch into `.startRecording`; S14 to S17
    /// and D1a to D1f of part 1 cut the way to each alert.
    ///
    /// The order and the six answers moved to `DictationCycle`, and
    /// `DictationCycleTests` holds them by behavior: one read of each
    /// permission, the line and the watch before the decision on every answer,
    /// and each alert or request only after the `false` (`pressStartsRecording`
    /// to `pressDuringTranscription`, `recorderDoesNotOpen`). What stays here
    /// is that each thing the cycle reads or asks for is the app's own, held
    /// line by line, so a constant in place of a system read, or a call to the
    /// other permission's alert, changes a line.
    @Test("the trigger reads, watches, decides, and each refusal reaches its way out")
    func triggerWiring() throws {
        let source = try Self.mainSource()
        let bindings: [(String, [String])] = [
            ("var microphoneAccess: MicrophoneAccess {", ["MicrophoneAccess.current"]),
            ("var accessibilityGranted: Bool {", ["HotkeyMonitor.hasAccessibilityPermission"]),
            ("func logPermissions(microphone: MicrophoneAccess, accessibility: Bool) {",
             ["logPermissionsIfChanged(microphone: microphone, accessibility: accessibility)"]),
            ("func watchPermissions() {", ["permissionWatch.start()"]),
            ("func drawIcon(_ visual: StatusVisual) {", ["render(visual)"]),
            ("func writeLog(_ line: String) {", ["log(line)"]),
            ("func presentAccessibilityAlert() {", ["showAccessibilityRequiredAlert()"]),
            ("var modelLoadState: ModelState {", ["modelState"]),
            ("func presentModelAlert() {", ["showModelMissingAlert()"]),
            ("func appsUsingTheMicrophone() async -> [String] {", ["await MicrophoneUsers.others()"]),
            ("func presentMicrophoneStuckAlert(apps: [String]) {", ["showMicrophoneStuckAlert(apps: apps)"]),
            ("func startRecording() throws {", ["try recorder.start()"]),
            ("var mediaPauseEnabled: Bool {", ["Self.pausesMedia"]),
            ("func playStartTone() {", ["Feedback.started()"]),
            ("func showPill() {", ["overlay.show()"]),
        ]
        for (marker, lines) in bindings {
            let body = try Self.body(of: marker, in: source)
            #expect(Self.codeLines(body) == lines, "\(marker)\n\(body)")
        }
    }

    /// Every end of a dictation goes back to the icon by the Core rule. The
    /// normal icon drawn directly hid a missing permission, a model that failed
    /// to load and a missing Metal device, and on a Mac with no Metal one good
    /// dictation cleared that warning until the app was reopened (audits B3 and
    /// B7 of part 1b). The one direct draw left is launch's, before anything
    /// has been read, held in place by `launchWiring`.
    @Test("the normal icon is drawn directly only at launch")
    func idleIsDrawnOnlyAtLaunch() throws {
        let source = try Self.mainSource()
        let code = source.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        #expect(code.components(separatedBy: "render(.idle)").count - 1 == 1,
                "render(.idle) outside launch skips the rule")
        let launch = try Self.body(of: "func applicationDidFinishLaunching(_ notification: Notification) {", in: source)
        #expect(Self.codeLines(launch).contains("render(.idle)"), "launch draws the first icon:\n\(launch)")
    }

    /// The release's order (tone, stop, media, icon by the rule, the pill
    /// working, then the transcription with the samples and the prompt) is
    /// `DictationCycle`'s, held by `releaseInOrder`, `releaseWithoutAudio` and
    /// `releaseWithoutRecording` in `DictationCycleTests`. Here, that each
    /// thing it reads or asks for is the app's own, line by line.
    @Test("releasing the trigger redraws by the rule before the pill says it is working")
    func releaseWiring() throws {
        let source = try Self.mainSource()
        let bindings: [(String, [String])] = [
            ("var isRecording: Bool {", ["recorder.isRecording"]),
            ("func playStopTone() {", ["Feedback.stopped()"]),
            ("func stopRecording() -> RecordingEnd? {", ["recorder.stop()"]),
            ("func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? {",
             ["keptAudio.keep(file, as: place)"]),
            ("func resumeMedia() async -> MediaPause.End {", ["await media.recordingEnded()"]),
            ("func settleIconAtRest() {", ["settleIcon()"]),
            ("func hidePill() {", ["overlay.hide()"]),
            ("func pillTranscribing() {", ["overlay.transcribing()"]),
            ("var recordedSamples: [Float] {", ["recorder.lastSamples"]),
        ]
        for (marker, lines) in bindings {
            let body = try Self.body(of: marker, in: source)
            #expect(Self.codeLines(body) == lines, "\(marker)\n\(body)")
        }
    }

    /// From the session ending to the delivery, and the failure's slash with
    /// nothing after it: a `settleIcon()` right after it erased the slash at
    /// once (audit L3 of part 2b). The redraw comes after `finish`, because the
    /// rule draws nothing while transcribing, and before `deliver`, whose
    /// failures draw the slash that has to stay for two seconds (audit B7 of
    /// part 1b). That order is `DictationCycle`'s now, held by
    /// `successDelivers`, `emptyTextIsNotDelivered`, `insertionOutcomes` and
    /// `transcriptionFailure` in `DictationCycleTests`, where the fake writes
    /// down whether the cycle was still transcribing when the icon was
    /// redrawn. Here, that the transcription, the vocabulary, the history and
    /// the insertion the cycle asks for are the app's own.
    @Test("a finished transcription redraws by the rule, then delivers, and a failure keeps its slash")
    func transcriptionEndWiring() throws {
        let source = try Self.mainSource()
        let bindings: [(String, [String])] = [
            ("var vocabularyPrompt: String? {", ["vocabulary.prompt"]),
            ("func transcribe(_ samples: [Float], prompt: String?,", [
                "onProgress: @escaping @Sendable (Int) -> Void) async",
                "-> Result<(text: String, ms: Int), TranscriptionFailure> {",
                "await transcription.transcribe(samples, prompt: prompt, onProgress: onProgress)",
            ]),
            ("func pillProgress(percent: Int) {", ["overlay.progress(percent: percent)"]),
            ("func applyReplacements(to text: String) -> String {", ["vocabulary.apply(to: text)"]),
            ("func addToHistory(_ text: String) -> Bool {", ["history.add(text) && history.lastSaveReachedDisk"]),
            ("func insert(_ text: String) -> TextInjector.Outcome {", ["TextInjector.insert(text)"]),
        ]
        for (marker, lines) in bindings {
            let body = try Self.body(of: marker, in: source)
            #expect(Self.codeLines(body) == lines, "\(marker)\n\(body)")
        }
    }

    /// Discarding (tone, recorder cancelled, media, pill, icon by the rule,
    /// the line) is `DictationCycle`'s, held by `cancel` and `cancelWhileLatched`
    /// in `DictationCycleTests`, the latch by `latch`. Here, the app's side of
    /// both, and the four menu paths that end an orphan recording, each with
    /// its own reason. Those no longer discard: since 2026-12-21 what was said
    /// goes to the history (`menuKeepsTheRecording`, `menuWithoutRecording`),
    /// and the list holds that every one of the four goes through that call.
    @Test("discarding a recording redraws by the rule, held whole")
    func discardWiring() throws {
        let source = try Self.mainSource()
        let bindings: [(String, [String])] = [
            ("func playDiscardTone() {", ["Feedback.discarded()"]),
            ("func cancelRecording() {", ["recorder.cancel()"]),
            ("func playLatchTone() {", ["Feedback.latched()"]),
            ("func pillLatched() {", ["overlay.latch()"]),
            ("var triggerLabel: String {", ["monitor.trigger.label"]),
        ]
        for (marker, lines) in bindings {
            let body = try Self.body(of: marker, in: source)
            #expect(Self.codeLines(body) == lines, "\(marker)\n\(body)")
        }
        let orphans = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") && $0.contains("OrphanRecording(") }
        #expect(orphans == [
            "cycle.keepOrphanRecording(\"the trigger key changed while recording\")",
            "cycle.keepOrphanRecording(\"the hands-free key changed while its own gesture was in flight\")",
            "cycle.keepOrphanRecording(\"a trigger is being chosen\")",
            "cycle.keepOrphanRecording(\"hands-free switched with a recording running\")",
        ], "the four ways the menu ends an orphan recording, each keeping it: \(orphans)")
    }

    /// The one of the four menu paths with a condition. `isHoldingHandsFreeKey`
    /// is read before `monitor.handsFreeTrigger = trigger`, because the change
    /// resets the gesture and the reading after it is always false; and only
    /// in that case is the recording ended. Ending it always ("Remove
    /// hands-free key" clicked would end a locked recording the change does not
    /// touch) or reading the flag inside the `if`, after the change (the
    /// recording would run on with the monitor reset until the next tap of the
    /// trigger), both passed `discardWiring` (audit of never-type-nucleo part
    /// 2, finding 3, M2 and M3).
    @Test("changing the hands-free key ends only the recording its own gesture held, held whole")
    func handsFreeKeyWiring() throws {
        let source = try Self.mainSource()
        let marker = "private func setHandsFreeTrigger(_ trigger: HotkeyMonitor.Trigger?) {"
        let body = try Self.body(of: marker, in: source)
        #expect(Self.codeLines(body) == [
            "guard trigger != monitor.handsFreeTrigger else { return }",
            "if let trigger, trigger == monitor.trigger {",
            "UserDefaults.standard.removeObject(forKey: Self.handsFreeTriggerKey)",
            "log(\"hands-free key discarded: \\(trigger.label) is the trigger\")",
            "return",
            "}",
            "let abandonsAGesture = monitor.isHoldingHandsFreeKey",
            "monitor.handsFreeTrigger = trigger",
            "if let trigger {",
            "UserDefaults.standard.set(trigger.id, forKey: Self.handsFreeTriggerKey)",
            "log(\"hands-free key is now \\(trigger.label)\")",
            "} else {",
            "UserDefaults.standard.removeObject(forKey: Self.handsFreeTriggerKey)",
            "log(\"hands-free key removed\")",
            "}",
            "if abandonsAGesture {",
            "cycle.keepOrphanRecording(\"the hands-free key changed while its own gesture was in flight\")",
            "}",
        ], "\(marker)\n\(body)")
    }

    /// The failed pill the cycle asks for is the overlay's own state. When
    /// it shows, how long, and what ends it are `DictationCycle`'s, held by
    /// `transcriptionFailure`, `recorderDoesNotOpen`, `releaseWithoutAudio`,
    /// `insertionOutcomes` and the window tests in `DictationCycleTests`; the
    /// icon keeping the slash with it is `renderResting`, in
    /// `permissionWatchWiring`.
    @Test("the failed pill the cycle asks for is the overlay's failed state")
    func failedPillWiring() throws {
        let source = try Self.mainSource()
        let body = try Self.body(of: "func pillFailed() {", in: source)
        #expect(Self.codeLines(body) == ["overlay.failed()"], "func pillFailed() {\n\(body)")
    }

    /// No condition around the redraw: `StatusIcon.redraw` already draws nothing
    /// during a dictation, and a second copy of that rule here can drift. The
    /// wait and the redraw after it are `DictationCycle.flashIdle`, held by
    /// `slashStaysForTheWait` and `flashIdleFromTheMenu`; here, the two seconds
    /// and the redraw the app gives it, and the two menu paths that call it.
    @Test("after two seconds the slash of a failure gives way to the rule, held whole")
    func flashIdleWiring() throws {
        let source = try Self.mainSource()
        let wait = try Self.body(of: "func waitBeforeSettling() async {", in: source)
        #expect(Self.codeLines(wait) == ["try? await Task.sleep(for: .seconds(2))"], "the two seconds:\n\(wait)")
        let settle = try Self.body(of: "func settleIconAtRest() {", in: source)
        #expect(Self.codeLines(settle) == ["settleIcon()"], "the redraw after them:\n\(settle)")
        let calls = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") && $0.contains("flashIdle(") }
        #expect(calls == ["cycle.flashIdle()", "cycle.flashIdle()"],
                "the login item's refusal and the update check's: \(calls)")
    }

    /// A permission taken away during a dictation and given back: the end of
    /// the dictation draws the slash, and with nothing re-reading the icon
    /// stayed slashed with both granted until the next key press, the defect
    /// of 2026-10-16 08:28 by another door. One read for the line, the icon and
    /// the decision, and `start()` only with one missing, so nothing is read a
    /// second time with both granted. The line comes first because the watch
    /// takes this reading as its base: without it, the slash and its return
    /// stay in the log without the cause (audit L1 of part 2b).
    @Test("the end of a dictation logs and redraws from one reading, and watches when one is missing")
    func settleIconWiring() throws {
        let source = try Self.mainSource()
        let settle = try Self.body(of: "private func settleIcon() {", in: source)
        #expect(Self.codeLines(settle) == [
            "let reading = PermissionReading.current",
            "logPermissionsIfChanged(microphone: reading.microphone, accessibility: reading.accessibilityGranted)",
            "renderResting(reading)",
            "if !reading.isComplete {",
            "permissionWatch.start()",
            "}",
        ], "settling the icon:\n\(settle)")
    }

    /// Asking again, from the trigger or the menu: the request, the alert
    /// when no answer comes, then the redraw by the rule (audit L6 of part 1),
    /// the line and the watch.
    @Test("asking again for the microphone requests, alerts, redraws by the rule and watches")
    func askAgainWiring() throws {
        let source = try Self.mainSource()
        let again = try Self.body(of: "private func askAgainForMicrophone() {", in: source)
        #expect(Self.codeLines(again) == [
            "Task { @MainActor in",
            "await self.microphoneRequest.askAgain(",
            "request: { await self.askForMicrophone() },",
            "microphone: { MicrophoneAccess.current },",
            "onNoAnswer: { self.showMicrophoneWaitingAlert() })",
            "self.renderResting()",
            "self.logPermissionsIfChanged()",
            "self.permissionWatch.start()",
            "}",
        ], "asking again:\n\(again)")
        let ask = try Self.body(of: "private func askForMicrophone() async {", in: source)
        #expect(Self.codeLines(ask) == ["_ = await AVCaptureDevice.requestAccess(for: .audio)"],
                "the prompt is the microphone's:\n\(ask)")
        let menuAction = try Self.body(of: "@objc private func askForMicrophoneFromMenu() {", in: source)
        #expect(Self.codeLines(menuAction) == ["askAgainForMicrophone()"])
    }

    /// The `permissions:` line: written from the system reads unless the
    /// caller passes its own, and only when it changed.
    @Test("the permissions line is written from the system reads")
    func permissionLineWriterWiring() throws {
        let source = try Self.mainSource()
        let writer = try Self.body(of: "private func logPermissionsIfChanged(microphone: MicrophoneAccess = .current,", in: source)
        #expect(Self.codeLines(writer) == [
            "accessibility: Bool = HotkeyMonitor.hasAccessibilityPermission) {",
            "if let line = permissionLog.lineIfChanged(microphone: microphone, accessibilityGranted: accessibility) {",
            "log(line)",
            "}",
        ], "the permissions line:\n\(writer)")
    }

    /// The launch warning for Accessibility, and the alert the trigger shows:
    /// nothing in a test showed either, and a negated guard here asked for a
    /// permission already granted or never asked for the missing one.
    @Test("a missing Accessibility is warned at launch, and its alert opens its page")
    func accessibilityWarningWiring() throws {
        let source = try Self.mainSource()
        let warn = try Self.body(of: "private func warnIfAccessibilityMissing() {", in: source)
        #expect(Self.codeLines(warn) == [
            "guard !HotkeyMonitor.hasAccessibilityPermission else { return }",
            "render(.blocked)",
            "log(\"Accessibility not granted: dictation is blocked until it is enabled.\")",
            "HotkeyMonitor.requestAccessibilityPermission()",
        ], "the launch warning:\n\(warn)")
        try Self.expectAlert("private func showAccessibilityRequiredAlert() {", in: source,
                             title: "\"NeverType needs Accessibility access\"",
                             text: "\"Recording did not start. Enable NeverType in System Settings › Privacy & Security › Accessibility, then try again.\"",
                             buttons: ["\"Open System Settings\"", "\"Not Now\""],
                             shown: ["if alert.runModal() == .alertFirstButtonReturn {",
                                     "openAccessibilitySettings()",
                                     "}"])
    }

    /// The menu's two permission lines come from the system reads of the
    /// moment it opens, and only from them, and every row the layout returns
    /// becomes an item. Held whole: reaudit 2 of part 1b put an exit ahead of
    /// the loop over the rows, below the lines then held, and the menu opened
    /// empty with the suite green (X-MN1).
    @Test("the menu reads both permissions from the system when it opens, held whole")
    func menuPermissionConditionsWiring() throws {
        let source = try Self.mainSource()
        let rebuild = try Self.body(of: "private func rebuildMenu() {", in: source)
        #expect(Self.codeLines(rebuild) == [
            "menu.removeAllItems()",
            "logPermissionsIfChanged()",
            "let loginState = loginItemState",
            "let conditions = MenuLayout.Conditions(",
            "microphone: MicrophoneAccess.current,",
            "accessibilityAuthorized: HotkeyMonitor.hasAccessibilityPermission,",
            "showsDiagnostics: NSEvent.modifierFlags.contains(.option),",
            "historyCount: history.entries.count,",
            "keptFiles: keptAudio.holdsAudio(includingRecording: !(recorder.isRecording || cycle.isTranscribing))",
            "|| !history.setAsideCopies.isEmpty,",
            "pendingAudio: keptAudio.pendingAudio().count,",
            "dictating: recorder.isRecording || cycle.isTranscribing,",
            "transcribingAgain: cycle.transcribingAgain,",
            "triggerLabel: monitor.trigger.label,",
            "handsFreeEnabled: monitor.handsFreeEnabled,",
            "handsFreeKeyLabel: monitor.handsFreeTrigger?.label,",
            "startsAtLogin: loginState == .on,",
            "loginItemNeedsApproval: loginState == .needsApproval,",
            "pillAlwaysVisible: overlay.alwaysVisible,",
            "pausesMedia: Self.pausesMedia,",
            "updateCheckAvailable: UpdateCheck.isAvailable(repoRoot: Self.repoRoot))",
            "for row in MenuLayout.rows(for: conditions) {",
            "menu.addItem(item(for: row))",
            "}",
        ], "the menu rebuild, line by line:\n\(rebuild)")
    }

    /// Each row to its item, the permission ones to their own action. Held
    /// whole: reaudit 2 of part 1b pointed the Accessibility item at the
    /// Microphone page and stayed green (X-AV2).
    @Test("each menu row becomes its item, each permission item opens its own page")
    func menuItemsWiring() throws {
        let source = try Self.mainSource()
        let items = try Self.body(of: "private func item(for row: MenuLayout.Row) -> NSMenuItem {", in: source)
        #expect(Self.codeLines(items) == [
            "switch row {",
            "case .separator:",
            "return .separator()",
            "case .accessibilityMissing:",
            "return disabled(\"Accessibility: missing\")",
            "case .openAccessibilitySettings:",
            "return action(\"Open Accessibility Settings…\", #selector(openAccessibilitySettings))",
            "case .microphoneMissing:",
            "return disabled(\"Microphone: missing\")",
            "case .openMicrophoneSettings:",
            "return action(\"Open Microphone Settings…\", #selector(openMicrophoneSettings))",
            "case .askForMicrophone:",
            "return action(\"Ask for Microphone Access…\", #selector(askForMicrophoneFromMenu))",
            "case .trigger:",
            "return disabled(\"Trigger: \\(monitor.trigger.label) (hold and speak)\")",
            "case .gestureHint:",
            "return disabled(\"  double-tap locks · tap to finish · Esc discards\")",
            "case .hotkey(let trigger):",
            "let item = NSMenuItem(title: \"Hotkey: \\(trigger)\", action: nil, keyEquivalent: \"\")",
            "item.submenu = hotkeyMenu()",
            "return item",
            "case .handsFree(let enabled, let key):",
            "let title: String",
            "if !enabled {",
            "title = \"Hands-free: off\"",
            "} else if let key {",
            "title = \"Hands-free: double tap or \\(key)\"",
            "} else {",
            "title = \"Hands-free: double tap\"",
            "}",
            "let item = NSMenuItem(title: title, action: nil, keyEquivalent: \"\")",
            "item.submenu = handsFreeMenu(enabled: enabled)",
            "return item",
            "case .vocabulary:",
            "let title = MenuLayout.vocabularyTitle(terms: vocabulary.terms.count, replacements: vocabulary.replacements.count)",
            "return action(title, #selector(openVocabulary))",
            "case .pillAlwaysVisible(let enabled):",
            "let item = action(\"Always Show Pill\", #selector(togglePillAlwaysVisible))",
            "item.state = enabled ? .on : .off",
            "item.toolTip = \"Off, the pill shows only while you dictate. \"",
            "+ \"In full screen it is the only way to open this menu.\"",
            "return item",
            "case .pauseMedia(let enabled):",
            "let item = action(\"Pause Media While Dictating\", #selector(togglePauseMedia))",
            "item.state = enabled ? .on : .off",
            "item.toolTip = \"Pauses the app that is playing when you start recording and plays it again when you stop. A browser tab keeps playing.\"",
            "return item",
            "case .transcribeAgain(let count, let enabled):",
            "let title = MenuLayout.transcribeAgainTitle(count: count)",
            "return enabled ? action(title, #selector(transcribeAgain)) : disabled(title)",
            "case .transcribingAgain:",
            "return disabled(\"Transcribing Again…\")",
            "case .copyLastTranscription:",
            "let item = action(\"Copy Last Transcription\", #selector(copyLastTranscript))",
            "if let lastTranscript { item.toolTip = preview(of: lastTranscript) }",
            "return item",
            "case .history(let count):",
            "let item = NSMenuItem(title: \"History (\\(count))\", action: nil, keyEquivalent: \"\")",
            "item.submenu = historyMenu()",
            "return item",
            "case .clearHistory:",
            "return action(\"Clear History…\", #selector(clearHistory))",
            "case .model:",
            "return disabled(\"Model: \\(modelStatus)\")",
            "case .version:",
            "return disabled(\"Version: \\(Self.buildCommit)\")",
            "case .startAtLogin(let enabled):",
            "let item = action(\"Start NeverType with macOS\", #selector(toggleLoginItem))",
            "item.state = enabled ? .on : .off",
            "return item",
            "case .loginItemTurnedOff:",
            "return disabled(\"  turned off in Login Items\")",
            "case .openLoginItems:",
            "return action(\"Open Login Items…\", #selector(openLoginItemsSettings))",
            "case .checkForUpdates:",
            "return action(\"Check for Updates…\", #selector(checkForUpdates))",
            "case .quit:",
            "return action(\"Quit NeverType\", #selector(quitNeverType), keyEquivalent: \"q\")",
            "}",
        ], "the menu items, line by line:\n\(items)")
    }

    /// The two Settings pages. Reaudit 2 of part 1b sent the Accessibility
    /// one to the Microphone page and stayed green (X-AV1).
    @Test("each Settings opener opens its own privacy page")
    func settingsPagesWiring() throws {
        let source = try Self.mainSource()
        let accessibility = try Self.body(of: "@objc private func openAccessibilitySettings() {", in: source)
        #expect(Self.codeLines(accessibility) == [
            "let url = URL(string: \"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility\")!",
            "NSWorkspace.shared.open(url)",
        ], "the Accessibility page:\n\(accessibility)")
        let microphone = try Self.body(of: "@objc private func openMicrophoneSettings() {", in: source)
        #expect(Self.codeLines(microphone) == [
            "let url = URL(string: \"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone\")!",
            "NSWorkspace.shared.open(url)",
        ], "the Microphone page:\n\(microphone)")
    }

    /// Audit N2 of part 1: a call commented out counted as the call, and the
    /// sabotage S14c survived.
    @Test("a commented-out line counts neither as the call nor as the marker")
    func bodyIgnoresComments() throws {
        let source = """
        // func wired() {
        func wired() {
            // self?.showAlert()
            /// self?.showAlert()
                // self?.showAlert()
            other()
        }
        """
        let body = try Self.body(of: "func wired() {", in: source)
        #expect(!body.contains("showAlert()"), "a commented call counted:\n\(body)")
        #expect(body.contains("other()"))
    }

    /// Opening the menu is what rebuilds it, and this is the only caller.
    /// Reaudit 3 of part 1b, B11: an exit here, or an always-false `if` around
    /// the call, opened an empty menu with the suite green (Y-MU1, Y-MU2).
    @Test("opening the menu rebuilds it, held whole")
    func menuNeedsUpdateWiring() throws {
        let source = try Self.mainSource()
        let update = try Self.body(of: "func menuNeedsUpdate(_ menu: NSMenu) {", in: source)
        #expect(Self.codeLines(update) == ["rebuildMenu()"], "opening the menu:\n\(update)")
    }

    /// Every oracle here reads text, and text under `#if false`, inside a block
    /// comment or inside a multi-line string is still there to read. Reaudit 3
    /// of part 1b: launch off under `#if false`, with the suite green (Y-PP1).
    /// Part 2: the same with launch inside a raw string, `#"""` (F-RAW).
    @Test("main.swift hides no code from the oracles: no #if, no block comment, no multi-line string, no regex literal")
    func noCodeHiddenFromTheOracles() throws {
        let hidden = Self.linesHidingCode(in: try Self.mainSource())
        #expect(hidden.isEmpty, "the text-based oracles would read these as live code: \(hidden)")
    }

    /// `main.swift` is clean, so on its own it exercises none of these: audit
    /// A6 of part 2 took each one out of the filter with the suite green.
    @Test("each way of hiding code is found, wherever on the line it starts",
          arguments: [
            "#if false",
            "    #if false",
            "private func keep() {}; #if false",
            "\u{0C}#if false",
            "    /*",
            "private func keep() {} /*",
            "/*\u{0301} off",
            "private static let keep\u{0600}/* off",
            "let hidden = \"\"\"",
            "let hidden = #\"\"\"",
            "let hidden = #/",
          ])
    func hidingFormsAreFound(line: String) {
        let source = "func wired() {\n    other()\n}\n\(line)\nfunc more() {\n    other()\n}"
        #expect(Self.linesHidingCode(in: source) == [line], "in:\n\(source)")
    }

    @Test("a source with none of those forms hides nothing")
    func cleanSourceHidesNothing() {
        let source = "// a comment\nlet ratio = a / b\nlet tag = \"#tag\"\nfunc wired() {\n    other()\n}"
        #expect(Self.linesHidingCode(in: source).isEmpty)
    }

    /// The two edges of a body. Reaudit 3 of part 1b: an exit written after the
    /// `{` of the marker's own line, or an `if` opened there and closed with
    /// `}}`, switched off launch, the menu and every alert with the suite green
    /// (Y-ML1 to Y-ML10).
    @Test("a marker is its whole line, and a function ends on a line that is only its brace",
          arguments: [
            "func wired() { return\n    other()\n}",
            "func wired() { if never {\n    other()\n}}",
            "func wired() {\n    other()\n}}",
            "func wired() {\n    other()\n}; return nothing }",
            "func wired() {\n    other()",
            "func wired() {\n\tother()\n}",
            "func wired() {\n    other()\n}\nfunc wired() {\n    more()\n}",
            "func wired() { return\n    other()\n}\nstruct Decoy {\n    func wired() {\n        other()\n    }\n}",
          ])
    func bodyHoldsItsEdges(source: String) {
        #expect(throws: BodyNotFound.self, "accepted:\n\(source)") {
            try Self.body(of: "func wired() {", in: source)
        }
    }

    @Test("a part of the line is not a marker")
    func aPartialMarkerIsNotFound() {
        #expect(throws: BodyNotFound.self) {
            try Self.body(of: "func wired(", in: "func wired() {\n    other()\n}")
        }
    }

    /// A `case` ends at the next one and a property at whatever follows: only
    /// a function promises the brace, so only a function has to show it.
    @Test("a case and a property end where the next line at their level starts")
    func onlyFunctionsEndOnABrace() throws {
        let cases = "    case .a:\n        other()\n    case .b:\n        more()\n"
        #expect(try Self.body(of: "case .a:", in: cases) == "        other()")
        let property = "    private lazy var a = A(\n        b: c)\n\n    private var d = 1\n"
        #expect(Self.codeLines(try Self.body(of: "private lazy var a = A(", in: property)) == ["b: c)"])
    }

    // MARK: - Reading main.swift

    private static func mainSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/NeverType/main.swift"),
                          encoding: .utf8)
    }

    /// The lines that open a region the compiler skips while a text oracle
    /// still reads it. Searched anywhere on the line: looking only at the start
    /// let launch go off under `; #if false` or a form feed before the `#if`,
    /// and `#/` let the menu go off inside a regex literal, all with 309 tests
    /// green (audit A1 of part 2).
    ///
    /// Compared literally, not by `Character`: the compiler reads scalars, and
    /// `contains` read U+0301 after `/*`, or U+0600 before it, as one grapheme
    /// with the token and did not find it. Launch or the menu went off inside
    /// that comment with 310 tests green (reaudit 1 of part 2, N-COMBLAUNCH,
    /// N-COMBMENU, N-PREPMENU2).
    private static func linesHidingCode(in source: String) -> [String] {
        let tokens = ["#if", "#/", "/*", "\"\"\""]
        return source.components(separatedBy: "\n").filter { line in
            tokens.contains { line.range(of: $0, options: .literal) != nil }
        }
    }

    /// A body with an edge that does not hold. An error of its own, not
    /// `#require`, so a test can expect it (`bodyHoldsItsEdges`).
    private struct BodyNotFound: Error, CustomStringConvertible {
        let description: String
    }

    /// The lines after `marker`, up to the first one indented no deeper than
    /// the marker's own line: the body of a function or of a `case`.
    ///
    /// Both edges are held, because whatever sits on them is outside what a
    /// test compares (reaudit 3 of part 1b, Y-ML1 to Y-ML10). The marker is a
    /// whole line, trimmed, and appears once: nothing can follow the `{`, and
    /// the body found cannot be the wrong one. A function ends on a line that
    /// is exactly `}`. A `case` or a property has no brace of its own to end on
    /// and ends at the next line at its level.
    ///
    /// Hits are counted by `contains` and only then held to the whole line:
    /// counting only exact lines let an exit after the real function's `{` pass
    /// beside an exact copy of it in another type, an empty menu with the suite
    /// green (audit A2 of part 2, R-DECOY).
    ///
    /// Lines that are only a comment are dropped first, the marker's own
    /// included: a call commented out is not the call (audit N2 of part 1,
    /// where `// self?.showMicrophoneRequiredAlert()` kept the test green).
    private static func body(of marker: String, in source: String) throws -> String {
        let lines = source.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let hits = lines.indices.filter { lines[$0].contains(marker) }
        guard hits.count == 1, hits.allSatisfy({ lines[$0].trimmingCharacters(in: .whitespaces) == marker }) else {
            throw BodyNotFound(description: "expected \"\(marker)\" once, as a whole line, found: \(hits.map { lines[$0] })")
        }
        let start = hits[0]
        let indent = lines[start].prefix { $0 == " " }.count
        var body: [String] = []
        var closing: String?
        for line in lines[(start + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && line.prefix(while: { $0 == " " }).count <= indent {
                closing = trimmed
                break
            }
            body.append(line)
        }
        if marker.contains("func "), closing != "}" {
            throw BodyNotFound(description: "\"\(marker)\" has to end on a line that is exactly }, ended on: \(closing ?? "the end of the file")")
        }
        return body.joined(separator: "\n")
    }

    /// The code lines of a body, trimmed, blank lines dropped: what the
    /// line-by-line oracles compare.
    private static func codeLines(_ body: String) -> [String] {
        body.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A permission alert: behind the shared gate, with its title, text and
    /// buttons, shown modally, and with no way out before it is shown (audit
    /// S17 put a `return` ahead of it and stayed green).
    ///
    /// The whole body is held line by line too: audit A2 of part 1b found the
    /// branch after `runModal()` negated, or opening the other permission's
    /// page, and the gate negated, all green.
    private static func expectAlert(_ marker: String, in source: String,
                                    title: String, text: String, buttons: [String],
                                    shown: [String], logged: [String] = []) throws {
        let alert = try body(of: marker, in: source)
        let expected = ["guard permissionAlertGate.begin() else { return }",
                        "defer { permissionAlertGate.end() }"]
            + logged
            + ["NSApp.activate(ignoringOtherApps: true)",
               "let alert = NSAlert()",
               "alert.alertStyle = .warning",
               "alert.messageText = \(title)",
               "alert.informativeText = \(text)"]
            + buttons.map { "alert.addButton(withTitle: \($0))" }
            + shown
        #expect(codeLines(alert) == expected, "\(marker): the alert, line by line:\n\(alert)")
        let lines = alert.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.first == "guard permissionAlertGate.begin() else { return }",
                "\(marker): the shared gate has to come first, so two alerts never stack")
        #expect(lines.contains("defer { permissionAlertGate.end() }"))
        #expect(lines.contains("alert.messageText = \(title)"), "\(marker): title")
        #expect(lines.contains("alert.informativeText = \(text)"), "\(marker): text")
        let added = lines.filter { $0.hasPrefix("alert.addButton(withTitle: ") }
        #expect(added == buttons.map { "alert.addButton(withTitle: \($0))" }, "\(marker): buttons \(added)")
        #expect(alert.contains("alert.runModal()"), "\(marker): the alert is never shown")
        let exits = lines.dropFirst().filter { $0 == "return" || $0.hasPrefix("return ") || $0.contains("{ return }") }
        #expect(exits.isEmpty, "\(marker): a way out before the alert shows: \(exits)")
    }

    /// A missing permission is the only thing that puts unclickable text in the
    /// menu, and it earns it: with it missing the app does not dictate at all.
    @Test("even with a permission missing, Option is what adds the rest")
    func aMissingPermissionDoesNotBringTheDiagnosticsBack() {
        let rows = MenuLayout.rows(for: conditions(accessibility: false))

        #expect(!rows.contains(.model))
        #expect(!rows.contains(.version))
        #expect(!rows.contains(.trigger))
        #expect(!rows.contains(.gestureHint))
    }

    @Test("before the first transcription the whole block is gone, its separator included")
    func nothingTranscribedYet() {
        let rows = MenuLayout.rows(for: conditions(history: 0))

        #expect(rows == [
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ])
    }

    /// A "History (1)" holding the same text as the line above it is a second
    /// copy of one item, not a history.
    @Test("the history submenu appears from the second transcription on")
    func historyAppearsFromTheSecondOn() {
        let afterOne = MenuLayout.rows(for: conditions(history: 1))
        let afterTwo = MenuLayout.rows(for: conditions(history: 2))

        #expect(afterOne.contains(.copyLastTranscription))
        #expect(!afterOne.contains(.history(count: 1)))
        #expect(afterTwo.contains(.copyLastTranscription))
        #expect(afterTwo.contains(.history(count: 2)), "the count is the one that reached the layout")
    }

    /// The title is where the gesture is taught, so the key has to reach the
    /// line. A "Hotkey" that never names a key teaches nobody anything.
    @Test("the chosen key reaches the item that names it")
    func theChosenKeyReachesTheItem() {
        for label in ["Right ⌘", "Right ⌥", "Right ⌃"] {
            let rows = MenuLayout.rows(for: conditions(trigger: label))

            #expect(rows.contains(.hotkey(trigger: label)),
                    "the menu was built with \(label) chosen and the line did not carry it")
        }
    }

    /// Turned off, two taps no longer lock, and a line still promising the lock
    /// would be teaching a gesture that does nothing.
    @Test("with hands-free off the item says so, and the menu keeps its shape")
    func handsFreeOff() {
        let rows = MenuLayout.rows(for: conditions(handsFree: false))

        #expect(rows == [
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: false),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ])
    }

    /// The second key reaches the title for the same reason the first does.
    /// Off, the key is not taught: the mode does not listen to it, and the
    /// title says so instead.
    @Test("the hands-free key reaches the item that names it")
    func theHandsFreeKeyReachesTheItem() {
        let none = MenuLayout.rows(for: conditions())
        let chosen = MenuLayout.rows(for: conditions(handsFreeKey: "Right ⌥"))
        let off = MenuLayout.rows(for: conditions(handsFree: false, handsFreeKey: "Right ⌥"))

        #expect(none.contains(.handsFree(enabled: true, key: nil)))
        #expect(chosen.contains(.handsFree(enabled: true, key: "Right ⌥")),
                "the menu was built with Right ⌥ as the hands-free key and the line did not carry it")
        #expect(off.contains(.handsFree(enabled: false, key: nil)),
                "off, the title says off; the key stays with the monitor")
    }

    /// The summary under Option is the double tap's. Without the double tap it
    /// is grey text about a gesture that no longer exists, and the line above
    /// it, the trigger held and spoken into, is by then the whole cycle.
    @Test("the gesture summary leaves the diagnostics with hands-free off")
    func theGestureSummaryFollowsHandsFree() {
        let on = MenuLayout.rows(for: conditions(option: true))
        let off = MenuLayout.rows(for: conditions(option: true, handsFree: false))

        #expect(on.contains(.gestureHint))
        #expect(!off.contains(.gestureHint), "it describes the lock, and there is no lock")
        #expect(off.contains(.trigger), "hold and speak is still what the key does")
    }

    @Test("the pill visibility item carries its own checkmark")
    func pillAlwaysVisibleCheckmark() {
        #expect(MenuLayout.rows(for: conditions(pillAlwaysVisible: true))
            .contains(.pillAlwaysVisible(enabled: true)))
        #expect(MenuLayout.rows(for: conditions(pillAlwaysVisible: false))
            .contains(.pillAlwaysVisible(enabled: false)))
    }

    /// The title used to promise a position the body never looked at. The item
    /// belongs at the root because it governs the pill everywhere. A place under
    /// Hotkey would say it applies while dictating with that key. The index is
    /// what pins it.
    @Test("the pill visibility item sits at the root, right after Vocabulary")
    func pillAlwaysVisibleSitsAtTheRoot() {
        let rows = MenuLayout.rows(for: conditions())
        guard let vocabulary = rows.firstIndex(of: .vocabulary) else {
            Issue.record("no Vocabulary row: \(rows)")
            return
        }
        #expect(rows.firstIndex(of: .pillAlwaysVisible(enabled: true)) == vocabulary + 1,
                "got: \(rows)")
    }

    @Test("the pause media item carries its own checkmark")
    func pauseMediaCheckmark() {
        #expect(MenuLayout.rows(for: conditions(pausesMedia: true))
            .contains(.pauseMedia(enabled: true)))
        #expect(MenuLayout.rows(for: conditions(pausesMedia: false))
            .contains(.pauseMedia(enabled: false)))
    }

    /// It shipped under Hotkey, beside Sounds, and the author opened the menu
    /// after updating and did not find it. The index is what pins it.
    @Test("the pause media item sits at the root, right after Always Show Pill")
    func pauseMediaSitsAtTheRoot() {
        let rows = MenuLayout.rows(for: conditions())
        guard let pill = rows.firstIndex(of: .pillAlwaysVisible(enabled: true)) else {
            Issue.record("no Always Show Pill row: \(rows)")
            return
        }
        #expect(rows.firstIndex(of: .pauseMedia(enabled: true)) == pill + 1, "got: \(rows)")
    }

    @Test("the login item carries its own checkmark")
    func loginItemCheckmark() {
        #expect(MenuLayout.rows(for: conditions(startsAtLogin: true)).contains(.startAtLogin(enabled: true)))
        #expect(MenuLayout.rows(for: conditions(startsAtLogin: false)).contains(.startAtLogin(enabled: false)))
    }

    /// Turned off in System Settings, no click in this menu fixes it, so the
    /// notice and the shortcut to that pane only exist in that state.
    @Test("the Login Items notice only shows when macOS is the one holding it off")
    func loginItemNoticeOnlyWhenNeeded() {
        let refused = MenuLayout.rows(for: conditions(needsApproval: true))
        let ordinary = MenuLayout.rows(for: conditions())

        #expect(Array(refused.suffix(4)) == [
            .startAtLogin(enabled: false),
            .loginItemTurnedOff,
            .openLoginItems,
            .quit,
        ])
        #expect(!ordinary.contains(.loginItemTurnedOff))
        #expect(!ordinary.contains(.openLoginItems))
    }

    /// Quit closes the menu in every state, and nothing is ever added after it.
    @Test("Quit is the last line whatever the state")
    func quitIsAlwaysLast() {
        let states = [
            conditions(),
            conditions(history: 30),
            conditions(microphone: .denied, accessibility: false, option: true, history: 30,
                       startsAtLogin: true, needsApproval: true),
            conditions(updateCheck: true),
        ]

        for state in states {
            #expect(MenuLayout.rows(for: state).last == .quit)
        }
    }

    /// The line only makes sense with a checkout to fetch from. Without one it
    /// goes, rather than sitting there disabled: an item you cannot click is
    /// the grey text this layout exists to avoid.
    @Test("the update check sits right above Quit, and only with a checkout reachable")
    func checkForUpdatesNeedsACheckout() {
        let without = MenuLayout.rows(for: conditions())
        #expect(!without.contains(.checkForUpdates))

        let with = MenuLayout.rows(for: conditions(updateCheck: true))
        #expect(Array(with.suffix(3)) == [.startAtLogin(enabled: false), .checkForUpdates, .quit])

        let withNotice = MenuLayout.rows(for: conditions(startsAtLogin: true, needsApproval: true, updateCheck: true))
        #expect(Array(withNotice.suffix(3)) == [.openLoginItems, .checkForUpdates, .quit],
                "the Login Items notice keeps its place under the login item; the check stays next to Quit")
    }

    /// The menu used to say "1 terms, 1 replacements": the counts were
    /// pasted into a plural in `main.swift`, where no test could read the
    /// result (never-type-nucleo part 2b).
    @Test("the vocabulary title counts each kind in the singular or the plural, and is bare when empty",
          arguments: [
            (0, 0, "Vocabulary…"),
            (1, 0, "Vocabulary (1 term, 0 replacements)…"),
            (0, 1, "Vocabulary (0 terms, 1 replacement)…"),
            (1, 1, "Vocabulary (1 term, 1 replacement)…"),
            (2, 1, "Vocabulary (2 terms, 1 replacement)…"),
            (1, 2, "Vocabulary (1 term, 2 replacements)…"),
            (12, 30, "Vocabulary (12 terms, 30 replacements)…"),
          ])
    func vocabularyTitle(terms: Int, replacements: Int, title: String) {
        #expect(MenuLayout.vocabularyTitle(terms: terms, replacements: replacements) == title)
    }

    // MARK: - Clear History (never-type-nucleo part 3)

    /// It lived in the History submenu, which only appears from the second
    /// transcription, so a failed audio in `pending/` or a lone `last.wav`
    /// had no way out of the disk.
    @Test("Clear History sits at the root under the history block, whenever anything is kept",
          arguments: [
            (0, true, [MenuLayout.Row.separator, .clearHistory]),
            (1, false, [MenuLayout.Row.separator, .copyLastTranscription, .clearHistory]),
            (1, true, [MenuLayout.Row.separator, .copyLastTranscription, .clearHistory]),
            (2, false, [MenuLayout.Row.separator, .copyLastTranscription, .history(count: 2), .clearHistory]),
          ])
    func clearHistoryAtTheRoot(history: Int, kept: Bool, block: [MenuLayout.Row]) {
        let rows = MenuLayout.rows(for: conditions(history: history, kept: kept))
        #expect(rows == [
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
        ] + block + [
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ], "\(rows)")
    }

    @Test("with nothing kept and nothing transcribed there is nothing to clear")
    func nothingToClear() {
        #expect(!MenuLayout.rows(for: conditions(history: 0, kept: false)).contains(.clearHistory))
    }

    @Test("the question counts the transcriptions and the audio that never became text",
          arguments: [
            (1, 0, "This deletes 1 transcription, along with any audio NeverType kept. It cannot be undone."),
            (30, 0, "This deletes 30 transcriptions, along with any audio NeverType kept. It cannot be undone."),
            (1, 1, "This deletes 1 transcription and 1 recording that was never transcribed, along with any other audio NeverType kept. It cannot be undone."),
            (2, 3, "This deletes 2 transcriptions and 3 recordings that were never transcribed, along with any other audio NeverType kept. It cannot be undone."),
            (0, 1, "This deletes 1 recording that was never transcribed, along with any other audio NeverType kept. It cannot be undone."),
            (0, 4, "This deletes 4 recordings that were never transcribed, along with any other audio NeverType kept. It cannot be undone."),
            (0, 0, "This deletes the copy of what you said that is still on disk: the audio of the last dictation, or a history that could not be read. It cannot be undone."),
          ])
    func clearQuestion(transcriptions: Int, pending: Int, text: String) {
        #expect(MenuLayout.clearQuestion(transcriptions: transcriptions, pendingAudio: pending) == text)
    }

    @Test("the question that comes back says why, before the numbers",
          arguments: [
            (1, 0, "The history changed while this was open. This deletes 1 transcription, along with any audio NeverType kept. It cannot be undone."),
            (30, 2, "The history changed while this was open. This deletes 30 transcriptions and 2 recordings that were never transcribed, along with any other audio NeverType kept. It cannot be undone."),
            (0, 0, "The history changed while this was open. This deletes the copy of what you said that is still on disk: the audio of the last dictation, or a history that could not be read. It cannot be undone."),
          ])
    func clearQuestionChanged(transcriptions: Int, pending: Int, text: String) {
        #expect(MenuLayout.clearQuestion(transcriptions: transcriptions, pendingAudio: pending, changed: true) == text)
    }

    // MARK: - Clear History deletes only what the question showed

    /// A dictation that ends with the question open changes the lists. Until
    /// 2026-12-22 the question counted before the alert and the deletion
    /// read again after "Delete": the question showed N and N+1 went, the
    /// extra one sometimes the only copy of audio that never became text
    /// (audit 3, D1).
    private static func entry(_ n: Int) -> TranscriptEntry {
        TranscriptEntry(text: "dictation \(n)", date: Date(timeIntervalSince1970: TimeInterval(n)))
    }

    private static func pending(_ name: String) -> URL {
        URL(fileURLWithPath: "/nowhere/NeverType/pending/\(name).wav")
    }

    private static func reading(_ entries: ClosedRange<Int>?, _ pending: [String] = []) -> MenuLayout.ClearReading {
        MenuLayout.ClearReading(transcriptions: entries.map { $0.reversed().map(entry) } ?? [],
                                pendingAudio: pending.map(Self.pending))
    }

    /// Plays the disk and the person: each read takes the next reading (the
    /// last one repeats), each question takes the next answer. Answers what
    /// was confirmed, every question asked and how many reads there were.
    private static func run(readings: [MenuLayout.ClearReading], answers: [Bool])
        -> (confirmed: MenuLayout.ClearReading?, asked: [String], reads: Int) {
        var reads = 0
        var asked: [String] = []
        let confirmed = MenuLayout.confirmClear(
            read: {
                defer { reads += 1 }
                return readings[min(reads, readings.count - 1)]
            },
            ask: { question in
                asked.append(question)
                return asked.count <= answers.count ? answers[asked.count - 1] : false
            })
        return (confirmed, asked, reads)
    }

    private static func question(_ r: MenuLayout.ClearReading, changed: Bool = false) -> String {
        MenuLayout.clearQuestion(transcriptions: r.transcriptions.count, pendingAudio: r.pendingAudio.count,
                                 changed: changed)
    }

    @Test("nothing changes behind the question: one question, and what it showed is confirmed")
    func clearNothingChanges() {
        let shown = Self.reading(1...3, ["20261221-211305"])
        let run = Self.run(readings: [shown], answers: [true])
        #expect(run.confirmed == shown)
        #expect(run.asked == [Self.question(shown)])
    }

    @Test("a transcription enters behind the question: it comes back with the new numbers, and that is what goes")
    func clearTranscriptionEnters() {
        let shown = Self.reading(1...3)
        let after = Self.reading(1...4)
        let run = Self.run(readings: [shown, after], answers: [true, true])
        #expect(run.confirmed == after)
        #expect(run.asked == [Self.question(shown), Self.question(after, changed: true)])
        #expect(run.asked.last?.contains("4 transcriptions") == true)
    }

    @Test("audio enters pending/ behind the question: it comes back with the new numbers, and that is what goes")
    func clearPendingAudioEnters() {
        let shown = Self.reading(1...2)
        let after = Self.reading(1...2, ["20261222-014500"])
        let run = Self.run(readings: [shown, after], answers: [true, true])
        #expect(run.confirmed == after)
        #expect(run.asked == [Self.question(shown), Self.question(after, changed: true)])
        #expect(run.asked.last?.contains("1 recording that was never transcribed") == true)
    }

    /// The cap of 30 keeps the count still while the list moves: a count
    /// would let the new transcription go without being asked about.
    @Test("the list changes and the count does not: the question still comes back")
    func clearSameCountOtherList() {
        let shown = Self.reading(1...TranscriptHistory.limit, ["20261221-211305"])
        let after = Self.reading(2...(TranscriptHistory.limit + 1), ["20261221-211305"])
        #expect(shown.transcriptions.count == after.transcriptions.count)
        let run = Self.run(readings: [shown, after], answers: [true, true])
        #expect(run.confirmed == after)
        #expect(run.asked == [Self.question(shown), Self.question(after, changed: true)])
    }

    @Test("the list changes twice: it comes back each time, and the last one shown is what goes")
    func clearChangesTwice() {
        let first = Self.reading(1...2)
        let second = Self.reading(1...3)
        let third = Self.reading(1...3, ["20261222-014500"])
        let run = Self.run(readings: [first, second, third], answers: [true, true, true])
        #expect(run.confirmed == third)
        #expect(run.asked == [Self.question(first), Self.question(second, changed: true),
                              Self.question(third, changed: true)])
    }

    @Test("Cancel on the first question deletes nothing")
    func clearCancelFirst() {
        let run = Self.run(readings: [Self.reading(1...3)], answers: [false])
        #expect(run.confirmed == nil)
        #expect(run.asked.count == 1)
    }

    @Test("Cancel on the question that came back deletes nothing")
    func clearCancelSecond() {
        let shown = Self.reading(1...3)
        let after = Self.reading(1...4)
        let run = Self.run(readings: [shown, after], answers: [true, false])
        #expect(run.confirmed == nil)
        #expect(run.asked == [Self.question(shown), Self.question(after, changed: true)])
    }

    @Test("what could not be deleted is named the way it is found in the folder")
    func leftoverNames() {
        let folder = URL(fileURLWithPath: "/nowhere/NeverType")
        let names = MenuLayout.leftoverNames([
            folder.appendingPathComponent("last.wav"),
            folder.appendingPathComponent("pending/20261221-211305.wav"),
            URL(fileURLWithPath: "/elsewhere/historico.json"),
        ], in: folder)
        #expect(names == ["last.wav", "pending/20261221-211305.wav", "historico.json"])
        #expect(MenuLayout.leftoverText(names)
                == "These files are still on disk: last.wav, pending/20261221-211305.wav, historico.json. "
                + "They are in ~/Library/Application Support/NeverType/, and can be deleted by hand.")
    }

    /// The question is one click from the root, so it is held whole: the
    /// shared gate first, Delete and Cancel, Esc on Cancel, and only Delete
    /// answers yes.
    @Test("Clear History asks behind the shared gate, with Delete and Cancel, held whole")
    func clearQuestionWiring() throws {
        let source = try Self.mainSource()
        let ask = try Self.body(of: "private func askToClear(_ question: String) -> Bool {", in: source)
        #expect(Self.codeLines(ask) == [
            "guard permissionAlertGate.begin() else { return false }",
            "defer { permissionAlertGate.end() }",
            "NSApp.activate(ignoringOtherApps: true)",
            "let alert = NSAlert()",
            "alert.alertStyle = .warning",
            "alert.messageText = \"Clear History?\"",
            "alert.informativeText = question",
            "alert.addButton(withTitle: \"Delete\").hasDestructiveAction = true",
            "alert.addButton(withTitle: \"Cancel\").keyEquivalent = \"\\u{1b}\"",
            "return alert.runModal() == .alertFirstButtonReturn",
        ], "the question, line by line:\n\(ask)")
    }

    /// The order is the guarantee: the question asked until what it showed
    /// is still on disk, the dictation read after it, the samples forgotten, every copy deleted
    /// with a `recording.wav` in use spared, and what is left named in the
    /// log and in an alert the question's gate no longer holds.
    @Test("Clear History deletes every copy but the dictation in progress, and says what is left, held whole")
    func clearHistoryWiring() throws {
        let source = try Self.mainSource()
        let clear = try Self.body(of: "@objc private func clearHistory() {", in: source)
        #expect(Self.codeLines(clear) == [
            "guard let confirmed = MenuLayout.confirmClear(",
            "read: { MenuLayout.ClearReading(transcriptions: history.entries, pendingAudio: keptAudio.pendingAudio()) },",
            "ask: { askToClear($0) }",
            ") else {",
            "log(\"clear history: not confirmed, nothing deleted\")",
            "return",
            "}",
            "let dictating = recorder.isRecording || cycle.isTranscribing",
            "recorder.forgetLastSamples()",
            "let left = history.clear() + keptAudio.clear(includingRecording: !dictating)",
            "guard !left.isEmpty else {",
            "log(\"history cleared: \\(confirmed.transcriptions.count) transcriptions and \"",
            "+ \"\\(confirmed.pendingAudio.count) audio files not yet transcribed\"",
            "+ (dictating ? \"; the dictation in progress is kept\" : \"\"))",
            "return",
            "}",
            "let names = MenuLayout.leftoverNames(left, in: keptAudio.folder)",
            "log(\"history cleared, but these could not be deleted: \\(names.joined(separator: \", \"))\")",
            "showClearLeftoversAlert(names)",
        ], "Clear History, line by line:\n\(clear)")

        try Self.expectAlert("private func showClearLeftoversAlert(_ names: [String]) {", in: source,
                             title: "\"Some files could not be deleted\"",
                             text: "MenuLayout.leftoverText(names)",
                             buttons: ["\"OK\""],
                             shown: ["_ = alert.runModal()"])

        // The submenu lists the history and nothing else now.
        let submenu = try Self.body(of: "private func historyMenu() -> NSMenu {", in: source)
        #expect(!submenu.contains("clearHistory"), "Clear History left the submenu:\n\(submenu)")
        let code = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        #expect(code.filter { $0.contains("#selector(clearHistory)") } == [
            "return action(\"Clear History…\", #selector(clearHistory))",
        ], "one item reaches Clear History")
    }

    /// The recorder writes where the kept audio reads, and makes room through
    /// it before each dictation opens the file.
    @Test("the recorder writes to the kept audio's recording.wav, and asks it for room")
    func recorderWiring() throws {
        let source = try Self.mainSource()
        let code = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        #expect(code.filter { $0.contains("KeptAudio(") } == [
            "private let keptAudio = KeptAudio(folder: appFolderURL())",
        ])
        let recorder = try Self.body(of: "private lazy var recorder = AudioRecorder(destination: keptAudio.recordingURL,", in: source)
        #expect(Self.codeLines(recorder) == ["makeRoom: { [kept = keptAudio] in kept.makeRoom() })"], "\(recorder)")
        #expect(code.filter { $0.contains("AudioRecorder(") } == [
            "private lazy var recorder = AudioRecorder(destination: keptAudio.recordingURL,",
        ])
    }

    // MARK: - Transcribe Again (never-type-nucleo part 3b)

    @Test("with audio in pending/ the line sits above Copy Last Transcription, with the count",
          arguments: [
            (0, [MenuLayout.Row.separator, .transcribeAgain(count: 2, enabled: true), .clearHistory]),
            (1, [MenuLayout.Row.separator, .transcribeAgain(count: 2, enabled: true), .copyLastTranscription, .clearHistory]),
            (3, [MenuLayout.Row.separator, .transcribeAgain(count: 2, enabled: true), .copyLastTranscription,
                 .history(count: 3), .clearHistory]),
          ])
    func transcribeAgainRow(history: Int, block: [MenuLayout.Row]) {
        let rows = MenuLayout.rows(for: conditions(history: history, kept: true, pending: 2))
        #expect(rows == [
            .hotkey(trigger: "Right ⌘"),
            .handsFree(enabled: true),
            .vocabulary,
            .pillAlwaysVisible(enabled: true),
            .pauseMedia(enabled: true),
        ] + block + [
            .separator,
            .startAtLogin(enabled: false),
            .quit,
        ], "\(rows)")
    }

    @Test("with nothing in pending/ there is no line to transcribe again")
    func noTranscribeAgainRow() {
        let rows = MenuLayout.rows(for: conditions(history: 3, kept: true, pending: 0))
        #expect(!rows.contains { if case .transcribeAgain = $0 { return true }; return $0 == .transcribingAgain }, "\(rows)")
    }

    @Test("during a dictation the line is there and greyed")
    func transcribeAgainDuringADictation() {
        let rows = MenuLayout.rows(for: conditions(history: 1, kept: true, pending: 1, dictating: true))
        #expect(rows.contains(.transcribeAgain(count: 1, enabled: false)), "\(rows)")
        #expect(!rows.contains(.transcribeAgain(count: 1, enabled: true)))
    }

    /// The file running is still in `pending/`, and a deleted one may leave
    /// none: the line says the queue runs either way.
    @Test("while the queue runs the line says so, greyed, in the same place, even during a dictation",
          arguments: [(0, false), (2, false), (2, true)])
    func transcribingAgainRow(pending: Int, dictating: Bool) {
        let rows = MenuLayout.rows(for: conditions(history: 1, kept: pending > 0, pending: pending,
                                                   dictating: dictating, again: true))
        #expect(Array(rows[5...7]) == [.separator, .transcribingAgain, .copyLastTranscription], "\(rows)")
        #expect(!rows.contains { if case .transcribeAgain = $0 { return true }; return false })
    }

    @Test("the title carries the count", arguments: [(1, "Transcribe Again (1)"), (12, "Transcribe Again (12)")])
    func transcribeAgainTitle(count: Int, title: String) {
        #expect(MenuLayout.transcribeAgainTitle(count: count) == title)
    }

    /// Reaudit R1 of part 3: with "Transcribe Again", `pending/` shrinks too,
    /// so the count can stay with the list changed under the question.
    @Test("pending/ changes and its count does not: the question still comes back")
    func clearSamePendingCountOtherList() {
        let shown = Self.reading(1...2, ["20261221-211305", "20261221-211306"])
        let after = Self.reading(1...2, ["20261221-211306", "20261222-014500"])
        #expect(shown.pendingAudio.count == after.pendingAudio.count)
        let run = Self.run(readings: [shown, after], answers: [true, true])
        #expect(run.confirmed == after)
        #expect(run.asked == [Self.question(shown), Self.question(after, changed: true)])
    }

    /// The click only hands over: the refusals, the model alert and the queue
    /// are the cycle's, under test. Nothing else calls it, so nothing repeats
    /// on its own: not at launch, not on a timer.
    @Test("the line's click reaches the cycle, and only the click does")
    func transcribeAgainWiring() throws {
        let source = try Self.mainSource()
        let click = try Self.body(of: "@objc private func transcribeAgain() {", in: source)
        #expect(Self.codeLines(click) == ["cycle.transcribeAgain()"], "the click:\n\(click)")
        let code = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        #expect(code.filter { $0.contains("transcribeAgain()") } == [
            "@objc private func transcribeAgain() {",
            "cycle.transcribeAgain()",
        ], "one caller")
        #expect(code.filter { $0.contains("#selector(transcribeAgain)") } == [
            "return enabled ? action(title, #selector(transcribeAgain)) : disabled(title)",
        ], "one item reaches it")

        let members: [(String, [String])] = [
            ("func pendingAudioOldestFirst() -> [URL] {", ["keptAudio.pendingOldestFirst()"]),
            ("func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {",
             ["await keptAudio.samples(of: url)"]),
            ("func pendingAudioExists(_ url: URL) -> Bool {", ["FileManager.default.fileExists(atPath: url.path)"]),
            ("func promotePendingAudio(_ url: URL) -> String? {", ["keptAudio.promote(url)"]),
        ]
        for (marker, lines) in members {
            let body = try Self.body(of: marker, in: source)
            #expect(Self.codeLines(body) == lines, "\(marker)\n\(body)")
        }
    }
}
