import AppKit
import AVFoundation
import NeverTypeCore

/// The app's folder, `~/Library/Application Support/NeverType/`. A dictation is
/// not transcribed from here: it uses the samples kept in memory
/// (`recorder.lastSamples`). The WAV is the dictation's backup copy, kept until
/// it becomes text (`KeptAudio`, since 2026-12-21; before, a dictation whose
/// transcription failed was lost). "Transcribe Again" is the one reader of
/// audio here, the files in `pending/` (since 2026-12-22).
///
/// What stays on disk is more than one copy of what you said, and this comment
/// once claimed otherwise (backlog D4). In this folder there are:
///
/// - `recording.wav`: the dictation recording or being transcribed. One left
///   with no dictation, by a crash or a rename that failed, goes to `pending/`.
/// - `last.wav`: the audio of the last dictation that became text or came back
///   empty, replaced by the next one. A cancelled dictation leaves the one
///   before. "Clear History" deletes it (since 2026-08-29; before that it was
///   left behind).
/// - `pending/<date>.wav`: the audio of each dictation whose transcription
///   failed, and of one the app died in, kept until "Transcribe Again" turns
///   it into text or the person deletes it with "Clear History".
/// - `historico.json` — the last 30 transcriptions, in plain text
///   (`TranscriptHistory`). "Clear History" deletes it.
/// - `nevertype.log` — session diagnostics, truncated on every launch. Keeps the
///   time and size of each transcription, never the text (see `log(_:)`).
/// - `vocabulario.json` — the terms and replacements the user entered.
/// - `historico.unreadable-<date>.json`, `vocabulario.unreadable-<date>.json`:
///   a history or vocabulary that existed and could not be read at launch, set
///   aside before anything was saved over it (`UnreadableFile`). "Clear
///   History" deletes the history's; the vocabulary's stay until removed by hand.
/// - `.instance.lock`: empty, held with `flock` while the app runs so a second
///   copy quits (`acquireInstanceLock`).
/// - `ultima-transcricao.txt`, from the previous version, is deleted on launch.
///
/// Off disk: the text goes through the clipboard to be pasted (restored
/// afterwards, marked as concealed for clipboard managers); what the user copies
/// from the menu goes without the mark (`copy(_:)`).
private func appFolderURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("NeverType")
}

/// Owner of the model, loaded once and kept warm.
///
/// It is an `actor` and not a serial queue on purpose: the whisper.cpp context
/// must be used serially, and an actor makes the compiler guarantee that. A
/// serial queue would depend on me remembering to always dispatch through it.
/// The failure type, `TranscriptionFailure`, lives in Core with the cycle that
/// reads it.
actor TranscriptionService {
    private var transcriber: Transcriber?
    private(set) var status: String = "model not loaded yet"
    private(set) var metalActive = false
    private(set) var loadedOK = false
    private(set) var devices = ""

    func isMetalActive() -> Bool { metalActive }
    func didLoad() -> Bool { loadedOK }
    func deviceList() -> String { devices }

    /// Loads and warms up. Called once, at launch.
    func prepare() {
        let started = Date()
        do {
            let t = try Transcriber()
            let loaded = Int(Date().timeIntervalSince(started) * 1000)
            t.warmedUp = t.warmUp()
            let warmed = Int(Date().timeIntervalSince(started) * 1000)
            transcriber = t
            let warmedOK = t.warmedUp
            let gpu = t.usesMetal ? "Metal" : "CPU (SLOW)"
            status = "\(gpu) · load \(loaded) ms · warm-up \(warmed - loaded) ms"
                + (warmedOK ? "" : " (WARM-UP FAILED)")
            metalActive = t.usesMetal
            devices = t.backend
            loadedOK = true
        } catch {
            status = "\(error)"
        }
    }

    /// Returns the real error instead of `nil`.
    ///
    /// The previous version used `try?` and the delegate reported the *model
    /// load* status as if it were the cause: with the model loaded and whisper
    /// returning an error code, the user read "transcription unavailable:
    /// Metal · load 168 ms" — a message that describes health, not failure.
    func transcribe(_ samples: [Float], prompt: String? = nil,
                    onProgress: (@Sendable (Int) -> Void)? = nil) -> Result<(text: String, ms: Int), TranscriptionFailure> {
        guard let transcriber else { return .failure(TranscriptionFailure(reason: status)) }
        let started = Date()
        do {
            let text = try transcriber.transcribe(samples, prompt: prompt, onProgress: onProgress)
            return .success((text, Int(Date().timeIntervalSince(started) * 1000)))
        } catch {
            return .failure(TranscriptionFailure(reason: "\(error)"))
        }
    }

    func currentStatus() -> String { status }
}

/// Audible feedback for dictation actions.
///
/// The pill is draggable and may be in a corner you are not looking at — and
/// even when you are, confirming by sound is faster than checking by color.
///
/// The tones are generated, not picked from the system's: `Tink` and `Pop` are
/// alerts, designed to be noticed. Here the sound confirms an action the user
/// just took on purpose, so it needs to be the opposite of that.
///
/// The notes go down when something ends and up when something starts or locks
/// — the direction carries the meaning, so you can tell what happened without
/// learning which sound is which.
@MainActor
enum Feedback {
    private static let key = "somDasAcoes"

    /// On by default, and switchable off from the menu. A sound that cannot be
    /// turned off is a defect for anyone working in a shared room.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Generated once. Rebuilding the WAV on every dictation would redo ~7.5 KB
    /// (start and stop: 0.085 s × 44,100 Hz × 2 bytes) or ~11.5 KB (latch and
    /// discard: two notes of 0.065 s) of arithmetic for nothing.
    private static let start   = sound(Tone.wav([330], seconds: 0.085))
    private static let stop    = sound(Tone.wav([262], seconds: 0.085))
    private static let latch   = sound(Tone.wav([294, 392], seconds: 0.065))
    private static let discard = sound(Tone.wav([262, 196], seconds: 0.065))

    /// Recording started.
    ///
    /// The tone enters the audio through the speaker and comes back through the
    /// microphone, in the first ~85 ms of the recording (the duration of
    /// `start`). It is a short sine, not speech, and the bet is that Whisper
    /// ignores it — not measured (backlog I3); that is why it is short and quiet.
    static func started()   { play(start) }
    static func stopped()   { play(stop) }
    static func latched()   { play(latch) }
    static func discarded() { play(discard) }

    private static func sound(_ data: Data) -> NSSound? {
        let sound = NSSound(data: data)
        sound?.volume = 0.18
        return sound
    }

    private static func play(_ sound: NSSound?) {
        guard isEnabled, let sound else { return }
        // Rewind: `play()` on a sound that is still playing does not restart it,
        // and two dictations in a row would lose the second sound.
        sound.stop()
        sound.play()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Created in applicationDidFinishLaunching, not here.
    //
    // The delegate's constructor runs before `setActivationPolicy(.accessory)`,
    // and changing the activation policy after an item already exists in the
    // menu bar gets the item discarded. The app stays alive, the object answers
    // `isVisible = true` and `frame.width = 30`, and still nothing is drawn.
    private var statusItem: NSStatusItem!
    private let monitor = HotkeyMonitor()
    /// One permission alert at a time, whichever permission it is about.
    private var permissionAlertGate = PresentationGate()
    /// Only the last `permissions:` line written, so the log does not repeat
    /// it on every key press. Never read to decide anything: every reading
    /// that goes into it is queried from the system at that moment.
    private var permissionLog = PermissionLog()
    /// Whether this process has a microphone request open, so a trigger can
    /// say it is waiting instead of joining it in silence. About the request,
    /// never the permission, which is still read from the system every time.
    private let microphoneRequest = MicrophoneRequest()
    /// Re-reads both permissions while one is missing. macOS says nothing when
    /// one is turned on in System Settings, and on 2026-10-16 the icon stayed
    /// slashed with both granted until the first trigger. Stops by itself
    /// once both are granted (`PermissionWatch`).
    private lazy var permissionWatch = PermissionWatch(
        read: { PermissionReading.current },
        onChange: { [weak self] reading in self?.permissionsChanged(reading) })
    /// How the model load ended. App state, not system state: nothing outside
    /// the process changes it, and the resting icon needs it so a permission
    /// granted never hides a model that failed (audit L6 of part 1).
    private var modelState = ModelState.loading
    /// The names and passages of the audio on disk. Making it reads nothing:
    /// the recovery of a `recording.wav` runs at launch, after the lock.
    private let keptAudio = KeptAudio(folder: appFolderURL())
    /// An older `recording.wav` in the way goes to `pending/` before each
    /// dictation opens the file, and one that cannot move is never written over.
    private lazy var recorder = AudioRecorder(destination: keptAudio.recordingURL,
                                              makeRoom: { [kept = keptAudio] in kept.makeRoom() })
    private let media = MediaPause()
    private let menu = NSMenu()
    private let overlay = RecordingOverlay()
    private let transcription = TranscriptionService()
    /// Record, transcribe, deliver and fail, in Core and under test: this
    /// delegate only answers what it asks (`DictationSurroundings`, at the end
    /// of this file). Lazy because it is handed `self`.
    private lazy var cycle = DictationCycle(surroundings: self)
    /// A second click while the first still fetches would answer one question
    /// with two alerts in a row.
    private var updateCheckInProgress = false
    private var modelStatus = "loading model…"

    /// The last transcription, kept for the menu.
    ///
    /// Resolves a tension in the spec: it says to restore the pasteboard after
    /// pasting (polite) and also not to lose the transcription if there is
    /// nowhere to paste. Together they contradict each other — restoring erases
    /// the text. Since 2026-08-30 the app does query the Accessibility API
    /// before pasting (`PasteTarget`), and that answers a different question:
    /// whether the focused element takes text, never whether the ⌘V landed.
    ///
    /// So: always restore the pasteboard, and the text stays reachable from
    /// here. Nothing is lost, and nobody's clipboard is hijacked.
    /// No longer a variable: the last one is the first in the history, and
    /// having both would create two sources of truth for the same text.
    private var lastTranscript: String? { history.last?.text }

    /// Read in `applicationDidFinishLaunching`, after the instance lock, and
    /// never before: both read the person's file when they are made, and set
    /// aside one they cannot read. As values of the delegate they were made
    /// before the lock, so two copies launched together both read a file that
    /// could not be read, one set it aside, the other's rename failed, and that
    /// copy saved nothing until it was reopened (`UnreadableFile.Load.blocked`).
    /// Nothing uses them before launch ends.
    private var vocabulary: Vocabulary!
    private lazy var vocabularyWindow = VocabularyWindow(vocabulary: vocabulary)
    private let capturePanel = TriggerCapturePanel()

    /// Read after the instance lock, like `vocabulary`, and for the same reason.
    private var history: TranscriptHistory!

    private static var historyURL: URL {
        logURL.deletingLastPathComponent().appendingPathComponent("historico.json")
    }

    private static var vocabularyURL: URL {
        logURL.deletingLastPathComponent().appendingPathComponent("vocabulario.json")
    }

    private static var legacyTranscriptURL: URL {
        logURL.deletingLastPathComponent().appendingPathComponent("ultima-transcricao.txt")
    }

    /// The previous version's file held the last transcription and would now
    /// never be updated again. Leaving it on disk would abandon a copy of what
    /// the user said in a file the app does not use and they do not know exists.
    private func removeLegacyTranscriptFile() {
        try? FileManager.default.removeItem(at: Self.legacyTranscriptURL)
    }

    /// Queried from the system every time, same as the permissions
    /// (`MicrophoneAccess.current`, `PermissionReading.current`).
    ///
    /// The user turns the app off in System Settings › Login Items without the
    /// app finding out. A checkmark kept in a variable would start lying from
    /// then on — and the menu is rebuilt on every open precisely so it never
    /// shows stale state.
    private var loginItemState: LoginItem.State { LoginItem.current() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A single instance, with an atomic lock.
        //
        // The previous version queried `NSRunningApplication` and decided — two
        // steps, and the LaunchServices registration is asynchronous. In
        // simultaneous launches both instances read zero and both survived: the
        // audit reproduced it 3 out of 3. The effect is not cosmetic — two
        // global key monitors turn one dictation into two recordings, two
        // transcriptions and two ⌘V, and that is 1.1 GB of model in memory.
        //
        // `flock` solves it in one indivisible step: whoever grabs it, runs.
        guard Self.acquireInstanceLock() else {
            NSRunningApplication
                .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.nevertype.app")
                .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }?
                .activate()
            NSApp.terminate(nil)
            return
        }

        let ranBefore = startLog()
        // The audio component list, asked for here so the first dictation
        // does not wait for it on the main thread: on 2026-12-22 that wait
        // was 1,527 ms from the key to the microphone, and the start of the
        // speech was lost (`AudioComponents`). After the log, so the line is
        // in this session's; the launch does not wait for it.
        Task {
            let line = await AudioComponents.warmUp()
            self.log(line)
        }
        // After the lock, so only the copy that runs reads them and sets a
        // file aside, and after the log, so a file set aside or left untouched
        // says so in this session's log. The line carries file names and the
        // error, never the contents (`UnreadableFile.load`).
        history = TranscriptHistory(url: Self.historyURL)
        vocabulary = Vocabulary(url: Self.vocabularyURL)
        for problem in [history.loadProblem, vocabulary.loadProblem] {
            if let problem { log(problem) }
        }
        // After the lock, because a second copy would take the first's
        // recording in progress, and after the log, so the line is in this
        // session's. Nothing is transcribed here: an audio that brings the app
        // down would bring it down at every launch.
        if let line = keptAudio.recover() { log(line) }
        removeLegacyTranscriptFile()
        storeFirstPauseMedia(ranBefore: ranBefore)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        render(.idle)
        // The menu rebuilds itself when opened (menuNeedsUpdate), so it never
        // shows stale state.
        menu.delegate = self
        statusItem.menu = menu
        // The same object, so a click on the orb opens the menu that was just
        // rebuilt. It is the only way to reach the menu in full screen, where
        // macOS hides the menu bar and the icon with it.
        overlay.menu = menu

        if let saved = HotkeyMonitor.Trigger.named(UserDefaults.standard.string(forKey: Self.triggerKey)) {
            setTrigger(saved)
        }
        setHandsFreeTrigger(HotkeyMonitor.Trigger.named(UserDefaults.standard.string(forKey: Self.handsFreeTriggerKey)))
        monitor.handsFreeEnabled = Self.handsFreeIsOn
        monitor.onEvent = { [weak self] event in self?.cycle.handle(event) ?? false }
        recorder.onLevel = { [weak self] level in self?.overlay.push(level: level) }
        recorder.onError = { [weak self] message in self?.cycle.recorderFailed(message) }
        recorder.onDiagnostic = { [weak self] message in self?.log(message) }
        monitor.start()
        // On screen unless the person turned it off: an accessory app that
        // dies changes nothing visually, so the idle pill is the only sign that
        // it is still alive. `PillVisibility` decides, and names what turning
        // it off gives up.
        overlay.showIdle()
        // After the orb exists, since one of the two hints lives on it.
        refreshHoverHint()

        // The microphone answer first, and only then Accessibility. Both
        // prompts used to start on two consecutive lines, the first without
        // waiting; Accessibility opens System Settings on top of everything,
        // and on 2026-10-15 a person installing through an agent saw that one
        // and never the microphone prompt. `LaunchPermissions` holds the order.
        logPermissionsIfChanged()
        Task { @MainActor in
            await LaunchPermissions.run(
                microphone: { MicrophoneAccess.current },
                accessibilityGranted: { HotkeyMonitor.hasAccessibilityPermission },
                requestMicrophone: { await self.microphoneRequest.ask { await self.askForMicrophone() } },
                requestAccessibility: { self.warnIfAccessibilityMissing() })
            self.renderResting()
            self.logPermissionsIfChanged()
            // After the prompts, so the watch never stands in for them: the
            // Accessibility prompt returns at once and the person is still in
            // System Settings when this runs.
            self.permissionWatch.start()
        }

        // Load and warm up off the main thread: it is hundreds of MB and a
        // throwaway inference. Blocking here would freeze the menu bar.
        Task {
            await transcription.prepare()
            let status = await transcription.currentStatus()
            self.modelStatus = status
            self.log("model: \(status)")
            // The state, and the icon from it, by the Core rule, which asks
            // Metal only of a loaded model: with the branches here, `.ready`
            // and `.noMetal` swapped (audit A1 of part 1b) and `if loaded {`
            // negated (audit A2) stayed green.
            self.modelState = await ModelState.afterLoad(
                loaded: { await self.transcription.didLoad() },
                devices: { await self.transcription.deviceList() },
                metalActive: { await self.transcription.isMetalActive() },
                log: { self.log($0) })
            self.renderResting()
        }
        // The pill is on this line because `nevertype.log` is truncated at
        // every launch: with the preference off and only the toggle's own line
        // to go by, a report of "the orb disappeared" after a relaunch cannot
        // be told from the one where it came back off screen.
        log("ready. trigger: \(monitor.trigger.label) · hands-free: \(monitor.handsFreeEnabled ? "on" : "off")"
            + " · pill: \(overlay.alwaysVisible ? "always visible" : "only while dictating")"
            + " · pause media: \(Self.pausesMedia ? "on" : "off")")
        // The two insertion preferences have no menu item, so this line is how
        // you confirm that a `defaults write` took effect. Effective values, not
        // what is stored: both are read through the rule that bounds them.
        log("insertion: clipboard given back after \(TextInjector.restoreDelay) s · focus checked before pasting: \(PasteTarget.isCheckEnabled ? "yes" : "no")")
    }

    // MARK: - Visual states

    /// The three states live in Core (`StatusVisual`), so the icon at rest
    /// is mapped there, under test (audit A1 of part 1b inverted the mapping
    /// here and stayed green).
    private typealias Visual = StatusVisual

    private func render(_ state: Visual) {
        guard let button = statusItem.button else {
            log("NO BUTTON on the status item — nowhere to draw the icon")
            return
        }
        let style: BrandMark.StatusStyle
        let accessibilityValue: String
        switch state {
        // Shape carries the state at menu bar scale. The brand is idle, a live
        // waveform is recording, and the slashed brand means attention needed.
        case .idle:
            style = .idle
            accessibilityValue = "Ready"
        case .recording:
            style = .recording
            accessibilityValue = "Listening"
        case .blocked:
            style = .blocked
            accessibilityValue = "Needs attention"
        }
        // Template images let macOS keep the custom mark legible on every menu
        // bar background. The approved identity is monochrome in every state.
        let image = BrandMark.statusImage(style)
        button.image = image
        button.contentTintColor = nil
        button.title = ""
        button.setAccessibilityLabel("NeverType")
        button.setAccessibilityValue(accessibilityValue)
        log("icon → \(style.logName) (monochrome), template=\(image.isTemplate), width=\(button.frame.width)")
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// A menu line cannot hold a whole dictation; the full text goes in the
    /// tooltip and reaches the pasteboard on click.
    private func preview(of text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 44 ? String(flat.prefix(44)) + "…" : flat
    }

    @objc private func copyFromHistory(_ sender: NSMenuItem) {
        guard history.entries.indices.contains(sender.tag) else { return }
        copy(history.entries[sender.tag].text)
    }

    private static let triggerKey = "trigger"
    private static let handsFreeKey = "handsFree"
    private static let handsFreeTriggerKey = "handsFreeTrigger"

    /// On by default, because locking with two taps is what the app has always
    /// done. A preference arriving to turn a working gesture off would be a
    /// change nobody asked for. Same shape as the sounds toggle: absent means
    /// on, and only an explicit `false` turns it off.
    private static var handsFreeIsOn: Bool {
        UserDefaults.standard.object(forKey: handsFreeKey) as? Bool ?? true
    }

    /// What the pointer gets for standing still on the icon or on the orb.
    ///
    /// The menu teaches the gesture now, and reading a menu means having already
    /// found that there is a menu. This line is the one that reaches somebody
    /// who has never clicked either of the two, and it costs no line in the menu.
    private var hoverHint: String {
        "NeverType. Hold \(monitor.trigger.label) to dictate. Click for the menu."
    }

    private func refreshHoverHint() {
        statusItem.button?.toolTip = hoverHint
        overlay.hint = hoverHint
    }

    /// The commit this binary was built from, stamped by `build-app.sh`.
    ///
    /// Lives in the menu so the question "which version do I have?" has an
    /// answer without a terminal — and it is the same value `update.sh`
    /// compares to decide whether there is work to do.
    private static var buildCommit: String {
        Bundle.main.object(forInfoDictionaryKey: "NeverTypeCommit") as? String ?? "unknown"
    }

    /// The checkout this binary was built from, stamped by `build-app.sh` next
    /// to the commit. Nil for a build without the stamp. Read on every use and
    /// never kept, since whether the checkout is still there is asked again at
    /// each menu rebuild (`UpdateCheck.isAvailable`).
    private static var repoRoot: String? {
        let path = Bundle.main.object(forInfoDictionaryKey: "NeverTypeRepoRoot") as? String
        return (path?.isEmpty == false) ? path : nil
    }

    @objc private func openVocabulary() {
        vocabularyWindow.show()
    }

    @objc private func chooseTrigger(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let option = HotkeyMonitor.Trigger.named(id) else { return }
        setTrigger(option)
    }

    /// The one place the trigger changes. The three quick picks, the capture
    /// panel and the launch restore all come through here, so the title, the
    /// submenu and the tooltip cannot disagree about the key in use: a second
    /// path would leave the tooltip naming the wrong key with no sign of it.
    ///
    /// The key already chosen is left alone. Picking it again would rewrite the
    /// same value and, through `keepOrphanRecording`, end a hands-free
    /// recording that nothing about the app had changed.
    private func setTrigger(_ trigger: HotkeyMonitor.Trigger) {
        guard trigger != monitor.trigger else { return }
        let handsFreeKey = monitor.handsFreeTrigger
        monitor.trigger = trigger
        UserDefaults.standard.set(trigger.id, forKey: Self.triggerKey)
        // The monitor clears the hands-free key when the two coincide. What is
        // on disk has to follow, and the person has to hear about it.
        if handsFreeKey != nil, monitor.handsFreeTrigger == nil {
            UserDefaults.standard.removeObject(forKey: Self.handsFreeTriggerKey)
            log("hands-free key removed: it is now the trigger")
        }
        cycle.keepOrphanRecording("the trigger key changed while recording")
        refreshHoverHint()
        log("trigger is now \(trigger.label)")
    }

    /// The one place the hands-free key changes: the panel, the Remove item
    /// and the launch restore all come through here. Nil means none.
    private func setHandsFreeTrigger(_ trigger: HotkeyMonitor.Trigger?) {
        guard trigger != monitor.handsFreeTrigger else { return }
        // The panel already refuses the trigger for this role. A saved value
        // edited by hand could still name it, and one press cannot mean both.
        // The value goes with the refusal: left on disk it would say the same
        // thing at every launch, and become live the day the trigger changes.
        if let trigger, trigger == monitor.trigger {
            UserDefaults.standard.removeObject(forKey: Self.handsFreeTriggerKey)
            log("hands-free key discarded: \(trigger.label) is the trigger")
            return
        }
        // Read before the change: the monitor only abandons a gesture that is
        // holding this key, and that is the only case with a recording left
        // with no way to end it.
        let abandonsAGesture = monitor.isHoldingHandsFreeKey
        monitor.handsFreeTrigger = trigger
        if let trigger {
            UserDefaults.standard.set(trigger.id, forKey: Self.handsFreeTriggerKey)
            log("hands-free key is now \(trigger.label)")
        } else {
            UserDefaults.standard.removeObject(forKey: Self.handsFreeTriggerKey)
            log("hands-free key removed")
        }
        if abandonsAGesture {
            cycle.keepOrphanRecording("the hands-free key changed while its own gesture was in flight")
        }
    }

    /// Opens the capture panel with the trigger switched off. Pressing the
    /// current key to choose it again would otherwise start a dictation, so the
    /// monitor is stopped for as long as the panel is open, and whatever
    /// gesture was in flight goes with it, the same as a switch from the
    /// submenu. `onClosed` switches it back on from every way out of the panel.
    ///
    /// A recording in progress ends here, hands-free included, and what was
    /// said goes to the history: with the monitor stopped, no key could finish
    /// it or discard it, so leaving it running would leave the microphone open
    /// with no way out. `docs/reference.md` says so next to the panel.
    private func openCapturePanel(purpose: TriggerCapture.Purpose,
                                  onChosen: @escaping (HotkeyMonitor.Trigger) -> Void) {
        cycle.keepOrphanRecording("a trigger is being chosen")
        monitor.stop()
        log("capture panel open: trigger monitor off")
        capturePanel.show(
            purpose: purpose,
            onChosen: onChosen,
            onClosed: { [weak self] in
                self?.monitor.start()
                self?.log("capture panel closed: trigger monitor back on")
            })
    }

    @objc private func chooseOtherTrigger() {
        openCapturePanel(purpose: .pushToTalk) { [weak self] trigger in
            self?.setTrigger(trigger)
        }
    }

    @objc private func chooseHandsFreeTrigger() {
        openCapturePanel(purpose: .handsFree(pushToTalk: monitor.trigger)) { [weak self] trigger in
            self?.setHandsFreeTrigger(trigger)
        }
    }

    @objc private func removeHandsFreeTrigger() {
        setHandsFreeTrigger(nil)
    }

    @objc private func toggleHandsFree() {
        monitor.handsFreeEnabled.toggle()
        UserDefaults.standard.set(monitor.handsFreeEnabled, forKey: Self.handsFreeKey)
        cycle.keepOrphanRecording("hands-free switched with a recording running")
        log("hands-free: \(monitor.handsFreeEnabled ? "on" : "off")")
    }

    private static let pauseMediaKey = "pauseMedia"

    /// Absent reads as off, the behavior every install had before the switch.
    ///
    /// The first launch of a build that has the switch stores a value
    /// (`storeFirstPauseMedia`), so absent only lasts if that never ran. The
    /// PR had the switch on for everyone, and an update that starts pausing
    /// the music breaks the habit of whoever already dictates over it. Some
    /// call the music going on a quality. The reach is partial too: a browser
    /// tab keeps playing (`MediaPause.playingApps()`, numbers in
    /// `docs/reference.md`).
    private static var pausesMedia: Bool {
        UserDefaults.standard.object(forKey: pauseMediaKey) as? Bool ?? false
    }

    /// Stores the switch's first value, once (`MediaPause.firstValue`). The
    /// line lands only in the first launch's log, since the log is truncated
    /// on every launch.
    private func storeFirstPauseMedia(ranBefore: Bool) {
        let stored = UserDefaults.standard.object(forKey: Self.pauseMediaKey) as? Bool
        guard let first = MediaPause.firstValue(stored: stored, ranBefore: ranBefore) else { return }
        UserDefaults.standard.set(first, forKey: Self.pauseMediaKey)
        log("pause media while dictating: " + (first
            ? "on, a new install (no log from an earlier launch)"
            : "off, kept for an install that ran before the switch existed"))
    }

    @objc private func togglePauseMedia() {
        UserDefaults.standard.set(!Self.pausesMedia, forKey: Self.pauseMediaKey)
        log("pause media while dictating: \(Self.pausesMedia ? "on" : "off")")
    }

    @objc private func toggleSound() {
        Feedback.isEnabled.toggle()
        log("sounds: \(Feedback.isEnabled ? "on" : "off")")
    }

    /// "Icon" is the menu bar item's word everywhere else in this codebase,
    /// and `render(_:)` already logs `icon → idle`. The floating panel is the
    /// pill, in the log line as in the menu title.
    @objc private func togglePillAlwaysVisible() {
        overlay.alwaysVisible.toggle()
        log("pill: \(overlay.alwaysVisible ? "always visible" : "shown only while dictating")")
    }

    /// One click from the root of the menu since 2026-12-21, so it asks
    /// first, with how much goes. Behind the gate of the other alerts, and
    /// done with it before the alert of what is left, so that one is never
    /// silenced by the question.
    private func askToClear(_ question: String) -> Bool {
        guard permissionAlertGate.begin() else { return false }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear History?"
        alert.informativeText = question
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Deletes every copy of what the person said: the transcriptions, the
    /// set-aside histories, `last.wav`, the audio in `pending/` and a
    /// `recording.wav` no dictation is using. Until 2026-08-29 this item deleted
    /// only the text and left `last.wav` behind, and until 2026-12-21 a file it
    /// could not delete stayed in silence.
    @objc private func clearHistory() {
        // The question comes back while the lists move behind it, and the
        // deletion below runs in this same turn, with no suspension, so what
        // goes is what was confirmed (`MenuLayout.confirmClear`).
        guard let confirmed = MenuLayout.confirmClear(
            read: { MenuLayout.ClearReading(transcriptions: history.entries, pendingAudio: keptAudio.pendingAudio()) },
            ask: { askToClear($0) }
        ) else {
            log("clear history: not confirmed, nothing deleted")
            return
        }
        // Read after the question, which a dictation can start behind. In
        // hands-free mode the menu opens with a recording in progress, and its
        // file and samples are the dictation the person is making.
        let dictating = recorder.isRecording || cycle.isTranscribing
        recorder.forgetLastSamples()
        let left = history.clear() + keptAudio.clear(includingRecording: !dictating)
        guard !left.isEmpty else {
            log("history cleared: \(confirmed.transcriptions.count) transcriptions and "
                + "\(confirmed.pendingAudio.count) audio files not yet transcribed"
                + (dictating ? "; the dictation in progress is kept" : ""))
            return
        }
        let names = MenuLayout.leftoverNames(left, in: keptAudio.folder)
        log("history cleared, but these could not be deleted: \(names.joined(separator: ", "))")
        showClearLeftoversAlert(names)
    }

    /// What "Clear History" could not delete, by name: it used to stay in
    /// silence, with the person believing it was gone.
    private func showClearLeftoversAlert(_ names: [String]) {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some files could not be deleted"
        alert.informativeText = MenuLayout.leftoverText(names)
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The audio in `pending/` back to the model. The decisions, the
    /// refusals and the queue are the cycle's, under test; nothing else calls
    /// this, so nothing repeats on its own.
    @objc private func transcribeAgain() {
        cycle.transcribeAgain()
    }

    @objc private func copyLastTranscript() {
        guard let lastTranscript else { return }
        copy(lastTranscript)
        log("last transcription copied")
    }

    // MARK: - Permissions

    /// Shows the system prompt and returns once it is answered.
    ///
    /// Only meaningful while the answer is not determined: denied or restricted,
    /// macOS returns at once without showing anything. The callers check first.
    private func askForMicrophone() async {
        // The async API, not the closure one.
        //
        // A closure written inside a `@MainActor` method **inherits** that
        // isolation by inference, and Swift inserts a runtime check. The TCC
        // callback arrives on a background queue, the check fails and the
        // process dies — that is what crashed the app twice. Swapping the body
        // for `Task { @MainActor in }` did not fix it: the check trips in the
        // outer closure, before reaching the body.
        //
        // With `await` there is no closure to inherit isolation, and resumption
        // happens on the main actor by construction.
        _ = await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// The trigger and the menu item with the microphone never answered: asks
    /// again, and when no answer comes within the wait, the request comes back
    /// still unanswered, or a request was already open, says so (audits D1 and
    /// N3). `MicrophoneRequest` holds the rule.
    private func askAgainForMicrophone() {
        Task { @MainActor in
            await self.microphoneRequest.askAgain(
                request: { await self.askForMicrophone() },
                microphone: { MicrophoneAccess.current },
                onNoAnswer: { self.showMicrophoneWaitingAlert() })
            // By the rule, never the microphone alone: the normal icon used to
            // be drawn here over a model that failed to load (audit L6).
            self.renderResting()
            self.logPermissionsIfChanged()
            self.permissionWatch.start()
        }
    }

    /// A reading from the watch that differs from the one before: the line in
    /// the log, and the icon redrawn.
    private func permissionsChanged(_ reading: PermissionReading) {
        logPermissionsIfChanged(microphone: reading.microphone, accessibility: reading.accessibilityGranted)
        renderResting(reading)
    }

    /// The icon at rest, by `StatusIcon.redraw`: slashed while a permission is
    /// missing, the model failed to load, there is no Metal or a failure is on
    /// show (`cycle.showsFailure`: the one the pill shows, or the two seconds
    /// of a refusal from the menu, which slashes only the icon), and nothing
    /// drawn while dictating, because the end of a dictation redraws through
    /// `settleIcon`. The normal
    /// icon used to be drawn directly at the end of a dictation, and that hid
    /// the other causes (audits B3 and B7 of part 1b). The decision is the
    /// Core's, under test; this only draws it (audit A1).
    private func renderResting(_ permissions: PermissionReading = .current) {
        if let visual = StatusIcon.redraw(permissions: permissions, recording: recorder.isRecording,
                                          transcribing: cycle.isTranscribing, model: modelState,
                                          failing: cycle.showsFailure) {
            render(visual)
        }
    }

    /// The icon at the end of a dictation or of a failure's two seconds, and
    /// the watch when a permission is missing. The watch only starts at launch,
    /// on a trigger and on asking again, so a permission taken away during a
    /// dictation and given back would leave the slash with both granted until
    /// the next key press, the defect of 2026-10-16 08:28 by another door.
    ///
    /// The line comes first because the watch takes this reading as its base,
    /// so it never hands the loss over as a change: without the line, the slash
    /// and its return stay in the log without the cause (audit L1 of part 2b).
    ///
    /// Not inside `renderResting`: the model load calls that, and a load ending
    /// has no reason to start the watch. With both granted this is the one
    /// read, because `start()` reads again.
    private func settleIcon() {
        let reading = PermissionReading.current
        logPermissionsIfChanged(microphone: reading.microphone, accessibility: reading.accessibilityGranted)
        renderResting(reading)
        if !reading.isComplete {
            permissionWatch.start()
        }
    }

    /// Writes the `permissions:` line when a reading differs from the last one
    /// written: at launch, after each prompt is answered, on each trigger, at
    /// the end of a dictation and each time the menu opens, and every second
    /// while a permission is missing (`permissionWatch`), so a switch turned on
    /// in System Settings shows up about a second later.
    private func logPermissionsIfChanged(microphone: MicrophoneAccess = .current,
                                         accessibility: Bool = HotkeyMonitor.hasAccessibilityPermission) {
        if let line = permissionLog.lineIfChanged(microphone: microphone, accessibilityGranted: accessibility) {
            log(line)
        }
    }

    /// Without Accessibility, the global monitors may still receive the modifier
    /// event, but the synthetic paste cannot be posted. Checking only at launch
    /// allowed a full recording and transcription to finish before apparently
    /// doing nothing. The trigger now checks again; this launch warning remains
    /// the first chance to explain what is missing.
    private func warnIfAccessibilityMissing() {
        guard !HotkeyMonitor.hasAccessibilityPermission else { return }
        render(.blocked)
        log("Accessibility not granted: dictation is blocked until it is enabled.")
        HotkeyMonitor.requestAccessibilityPermission()
    }

    /// A trigger is an attempted action, so a changed icon or a menu line is not
    /// enough feedback. This alert says that recording did not start and offers
    /// the exact repair path instead of letting the user discover the permission
    /// only after reading diagnostics elsewhere.
    private func showAccessibilityRequiredAlert() {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "NeverType needs Accessibility access"
        alert.informativeText = "Recording did not start. Enable NeverType in System Settings › Privacy & Security › Accessibility, then try again."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            openAccessibilitySettings()
        }
    }

    /// The same alert for the microphone, once macOS will no longer show its
    /// own prompt (denied or restricted). Before, the trigger only changed the
    /// icon and wrote a log line, and a person whose prompt never appeared had
    /// a key that did nothing (2026-10-15).
    private func showMicrophoneRequiredAlert() {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "NeverType needs Microphone access"
        alert.informativeText = "Recording did not start. Enable NeverType in System Settings › Privacy & Security › Microphone, then try again."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            openMicrophoneSettings()
        }
    }

    /// The app's own word when the microphone request it made is still open,
    /// did not come back within the wait (audit D1), or came back with no
    /// answer (audit N3). Before, the trigger only changed the icon, and a
    /// prompt that never appeared looked like a dead key. One button: there is
    /// no page to open, because the Microphone list may not hold the app yet
    /// and has no + button.
    private func showMicrophoneWaitingAlert() {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        log("microphone: waiting alert shown")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "NeverType is waiting for the microphone answer"
        alert.informativeText = "Recording did not start. The macOS prompt may be behind other windows. If there is none, quit NeverType and open it again: it asks at launch."
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    /// The key with no model: recording did not start, here is the reason the
    /// load gave, and the way out, which ends with reopening because the model
    /// loads only at launch. Before 2026-12-21 the key recorded and the
    /// failure only came after the person had spoken. One button: there is no
    /// page to open. `modelStatus` is written before `modelState` at the end
    /// of the load, so with `.notLoaded` it already holds the reason.
    private func showModelMissingAlert() {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "NeverType could not load its model"
        alert.informativeText = DictationAttempt.modelWarningText(reason: modelStatus)
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    /// The microphone did not answer in time (`MicrophoneStart`), and the way
    /// out is in the app that holds it. Before 2026-12-26 the key froze
    /// NeverType for 10 s and left only a slash, so the person quit and
    /// reopened it, which changes nothing. One button: there is no page to
    /// open.
    private func showMicrophoneStuckAlert(apps: [String]) {
        guard permissionAlertGate.begin() else { return }
        defer { permissionAlertGate.end() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The microphone is not answering"
        alert.informativeText = MicrophoneUsers.stuckText(apps: apps)
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    // MARK: - Menu

    /// Rebuilt from scratch on every opening, from the state of that moment.
    ///
    /// Which lines exist is decided by `MenuLayout`, which knows no AppKit; this
    /// method only turns each line into an `NSMenuItem`.
    private func rebuildMenu() {
        menu.removeAllItems()
        logPermissionsIfChanged()
        let loginState = loginItemState
        let conditions = MenuLayout.Conditions(
            microphone: MicrophoneAccess.current,
            accessibilityAuthorized: HotkeyMonitor.hasAccessibilityPermission,
            // Read here, in the rebuild, because this is the one moment the
            // contents are decided. Holding Option after the menu is already
            // open changes nothing, and `docs/reference.md` says so.
            //
            // The alternative, `isAlternate` with a `keyEquivalentModifierMask`,
            // does follow the key live, and it swaps items in pairs: each hidden
            // line would need a visible line in its place, which is the wall of
            // text this menu just stopped opening with.
            showsDiagnostics: NSEvent.modifierFlags.contains(.option),
            historyCount: history.entries.count,
            // A `recording.wav` counts only with no dictation using it.
            keptFiles: keptAudio.holdsAudio(includingRecording: !(recorder.isRecording || cycle.isTranscribing))
                || !history.setAsideCopies.isEmpty,
            pendingAudio: keptAudio.pendingAudio().count,
            dictating: recorder.isRecording || cycle.isTranscribing,
            transcribingAgain: cycle.transcribingAgain,
            triggerLabel: monitor.trigger.label,
            handsFreeEnabled: monitor.handsFreeEnabled,
            handsFreeKeyLabel: monitor.handsFreeTrigger?.label,
            startsAtLogin: loginState == .on,
            loginItemNeedsApproval: loginState == .needsApproval,
            pillAlwaysVisible: overlay.alwaysVisible,
            pausesMedia: Self.pausesMedia,
            updateCheckAvailable: UpdateCheck.isAvailable(repoRoot: Self.repoRoot))

        for row in MenuLayout.rows(for: conditions) {
            menu.addItem(item(for: row))
        }
    }

    private func item(for row: MenuLayout.Row) -> NSMenuItem {
        switch row {
        case .separator:
            return .separator()

        case .accessibilityMissing:
            return disabled("Accessibility: missing")

        case .openAccessibilitySettings:
            return action("Open Accessibility Settings…", #selector(openAccessibilitySettings))

        case .microphoneMissing:
            return disabled("Microphone: missing")

        case .openMicrophoneSettings:
            return action("Open Microphone Settings…", #selector(openMicrophoneSettings))

        case .askForMicrophone:
            return action("Ask for Microphone Access…", #selector(askForMicrophoneFromMenu))

        case .trigger:
            return disabled("Trigger: \(monitor.trigger.label) (hold and speak)")

        case .gestureHint:
            return disabled("  double-tap locks · tap to finish · Esc discards")

        // The title names the key in use, so the line teaches the gesture to
        // whoever opened the menu for something else entirely.
        case .hotkey(let trigger):
            let item = NSMenuItem(title: "Hotkey: \(trigger)", action: nil, keyEquivalent: "")
            item.submenu = hotkeyMenu()
            return item

        // Off, the title stops advertising a gesture that no longer locks. On,
        // it names the second key when there is one: until 2026-09-04 it kept
        // saying "double tap" with a key chosen, and the key was only found by
        // opening the submenu.
        case .handsFree(let enabled, let key):
            let title: String
            if !enabled {
                title = "Hands-free: off"
            } else if let key {
                title = "Hands-free: double tap or \(key)"
            } else {
                title = "Hands-free: double tap"
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = handsFreeMenu(enabled: enabled)
            return item

        case .vocabulary:
            let title = MenuLayout.vocabularyTitle(terms: vocabulary.terms.count, replacements: vocabulary.replacements.count)
            return action(title, #selector(openVocabulary))

        case .pillAlwaysVisible(let enabled):
            let item = action("Always Show Pill", #selector(togglePillAlwaysVisible))
            item.state = enabled ? .on : .off
            // The trade-off is not visible from the title, and in full screen
            // it is the difference between having a menu and not having one.
            item.toolTip = "Off, the pill shows only while you dictate. "
                + "In full screen it is the only way to open this menu."
            return item

        case .pauseMedia(let enabled):
            let item = action("Pause Media While Dictating", #selector(togglePauseMedia))
            item.state = enabled ? .on : .off
            item.toolTip = "Pauses the app that is playing when you start recording and plays it again when you stop. A browser tab keeps playing."
            return item

        // Greyed during a dictation: an item with no action is drawn
        // disabled by the menu's automatic enabling, which `isEnabled` alone
        // does not beat. The click asks again anyway (`DictationCycle`).
        case .transcribeAgain(let count, let enabled):
            let title = MenuLayout.transcribeAgainTitle(count: count)
            return enabled ? action(title, #selector(transcribeAgain)) : disabled(title)

        case .transcribingAgain:
            return disabled("Transcribing Again…")

        case .copyLastTranscription:
            let item = action("Copy Last Transcription", #selector(copyLastTranscript))
            if let lastTranscript { item.toolTip = preview(of: lastTranscript) }
            return item

        case .history(let count):
            let item = NSMenuItem(title: "History (\(count))", action: nil, keyEquivalent: "")
            item.submenu = historyMenu()
            return item

        case .clearHistory:
            return action("Clear History…", #selector(clearHistory))

        case .model:
            return disabled("Model: \(modelStatus)")

        case .version:
            return disabled("Version: \(Self.buildCommit)")

        case .startAtLogin(let enabled):
            let item = action("Start NeverType with macOS", #selector(toggleLoginItem))
            item.state = enabled ? .on : .off
            return item

        // The item speaks this app's language; the notice speaks Apple's, which
        // is what the user will search for when looking for where to turn it back on.
        case .loginItemTurnedOff:
            return disabled("  turned off in Login Items")

        case .openLoginItems:
            return action("Open Login Items…", #selector(openLoginItemsSettings))

        case .checkForUpdates:
            return action("Check for Updates…", #selector(checkForUpdates))

        case .quit:
            // The app's own selector instead of `terminate:`, which is what
            // macOS 26 recognizes as the standard Quit command and draws a
            // symbol next to. It was the only icon in the whole menu, and a menu
            // with one icon looks like a menu missing fifteen. Routing through
            // this app's method leaves AppKit no standard command to recognize.
            // Confirmed in use on 2026-09-01: the build that was approved came
            // up with no icon anywhere in the menu.
            return action("Quit NeverType", #selector(quitNeverType), keyEquivalent: "q")
        }
    }

    private func hotkeyMenu() -> NSMenu {
        let keyMenu = NSMenu()
        for option in HotkeyMonitor.Trigger.menuChoices(current: monitor.trigger) {
            let line = action(option.label, #selector(chooseTrigger(_:)))
            line.state = option == monitor.trigger ? .on : .off
            line.representedObject = option.id
            keyMenu.addItem(line)
        }
        keyMenu.addItem(.separator())
        keyMenu.addItem(action("Other key or mouse button…", #selector(chooseOtherTrigger)))
        keyMenu.addItem(.separator())
        let soundItem = action("Sounds", #selector(toggleSound))
        soundItem.state = Feedback.isEnabled ? .on : .off
        keyMenu.addItem(soundItem)
        return keyMenu
    }

    /// The whole hands-free cycle, one submenu deep.
    ///
    /// Grey text is allowed down here. This submenu is opened on purpose, by
    /// somebody looking for what the item means. The menu above it opens for
    /// anyone copying a transcription, which is where a wall of text was the
    /// verdict.
    ///
    /// The switch comes first, ahead of what cannot be clicked, and its
    /// checkmark is already the answer to "is this on?".
    private func handsFreeMenu(enabled: Bool) -> NSMenu {
        let submenu = NSMenu()
        let toggle = action("Hands-free", #selector(toggleHandsFree))
        toggle.state = enabled ? .on : .off
        submenu.addItem(toggle)
        submenu.addItem(.separator())
        if enabled {
            submenu.addItem(disabled("Double-tap \(monitor.trigger.label) to lock"))
            submenu.addItem(disabled("Tap once to finish · Esc discards"))
            submenu.addItem(disabled("Typing does not cancel while locked"))
            submenu.addItem(.separator())
            // The second key, a toggle: one tap locks, the next finishes. Off,
            // these items go with the mode, since a key that locks with the
            // mode off would contradict the line the submenu shows then.
            if let key = monitor.handsFreeTrigger {
                submenu.addItem(disabled("Tap \(key.label) to lock, tap again to finish"))
                submenu.addItem(action("Change hands-free key…", #selector(chooseHandsFreeTrigger)))
                submenu.addItem(action("Remove hands-free key", #selector(removeHandsFreeTrigger)))
            } else {
                submenu.addItem(action("Choose a hands-free key…", #selector(chooseHandsFreeTrigger)))
            }
        } else {
            submenu.addItem(disabled("\(monitor.trigger.label) only records while held"))
        }
        return submenu
    }

    private func historyMenu() -> NSMenu {
        let submenu = NSMenu()
        for (index, entry) in history.entries.enumerated() {
            let line = action("\(Self.clock.string(from: entry.date))  \(preview(of: entry.text))",
                              #selector(copyFromHistory(_:)))
            line.tag = index
            line.toolTip = entry.text
            submenu.addItem(line)
        }
        return submenu
    }

    /// Every clickable item carries its own target.
    ///
    /// Not for tidiness: the menu is also opened from the orb, whose panel is
    /// non-activating, and an item with no target has to find its action by
    /// walking a responder chain that starts somewhere else. With the target
    /// set, the item calls this object and the click lands the same from both
    /// places.
    private func action(_ title: String, _ selector: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func quitNeverType() {
        NSApp.terminate(nil)
    }

    /// Ends the process with `exit(0)` once AppKit is done with it.
    ///
    /// `terminate(_:)` ends in `exit()`, which runs ggml's Metal destructor,
    /// and that one aborts while the model is still in GPU memory: every quit
    /// with the model loaded was logged as SIGABRT (2026-12-22, see
    /// `docs/pitfalls.md`). `exit()` handlers run last registered first, and
    /// ggml's is queued when the model loads, so registering at launch would
    /// put this one behind it; here, at the end of the app's life, it runs
    /// first. Calling `_exit` directly in this method also exits clean, but
    /// AppKit sends `windowWillClose` after this method, and the vocabulary
    /// window saves there.
    func applicationWillTerminate(_ notification: Notification) {
        atexit { _exit(0) }
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openMicrophoneSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }

    /// Never answered, the Microphone page may not list the app, so the item
    /// asks again instead (audit B2).
    @objc private func askForMicrophoneFromMenu() {
        askAgainForMicrophone()
    }

    @objc private func toggleLoginItem() {
        let outcome = loginItemState == .on ? LoginItem.disable() : LoginItem.enable()
        switch outcome {
        case .changed(let state):
            log("open at login: \(state)")
        case .refused(let reason):
            // Visible signal, not just log. The menu has already closed when
            // this happens, the app has no window, and stderr goes nowhere when
            // it is opened from Finder: without the icon, the refusal would not
            // reach the user.
            log("could not change 'open at login': \(reason)")
            render(.blocked)
            cycle.flashIdle()
        }
    }

    @objc private func openLoginItemsSettings() {
        LoginItem.openSettings()
    }

    // MARK: - Check for Updates

    /// The one click that reaches the network: `git fetch` on the checkout,
    /// then an alert with the answer. Nothing calls this but the menu item, on
    /// purpose. PR #14 ran the same check daily and at launch, on by default;
    /// `.vibeflow/decisions.md` (2026-09-18) has why the click is the only way.
    @objc private func checkForUpdates() {
        guard let repoRoot = Self.repoRoot else {
            log("check for updates: no checkout stamped in this build")
            return
        }
        guard !updateCheckInProgress else {
            log("check for updates: ignored, a check is still running")
            return
        }
        // The alert is modal and takes the focus. Mid-dictation, the ⌘V would
        // land on the alert instead of the app the person was speaking into.
        // The same refusal as the login item's, with a slash that stays until
        // the recording or the transcription ends.
        guard !recorder.isRecording, !cycle.isTranscribing else {
            log("check for updates: ignored, dictation in progress")
            render(.blocked)
            cycle.flashIdle()
            return
        }
        updateCheckInProgress = true
        log("check for updates: fetching \(repoRoot)")
        Task { @MainActor in
            let outcome = await UpdateCheck.check(repoRoot: repoRoot, installed: Self.buildCommit)
            // The enum's own description: commits and git's words, never text
            // the person dictated.
            self.log("check for updates: \(outcome)")
            // The click refused to start mid-dictation, but the fetch takes up
            // to 30 s and a dictation can begin inside it. The alert activates
            // the app and takes the focus, so presenting it now would put it in
            // front of the window the text is about to be pasted into and the
            // ⌘V would land on the alert. The rule and the bound are in
            // `UpdateCheck.presentation`; this only waits.
            var waited: Duration = .zero
            while true {
                let dictating = self.recorder.isRecording
                    || self.cycle.isTranscribing
                let next = UpdateCheck.presentation(dictating: dictating, waited: waited)
                if next == .show { break }
                if next == .giveUp {
                    self.log("check for updates: dictation still running after "
                        + "\(UpdateCheck.presentationWait); the answer was dropped")
                    self.updateCheckInProgress = false
                    return
                }
                try? await Task.sleep(for: UpdateCheck.presentationPoll)
                waited += UpdateCheck.presentationPoll
            }
            self.present(outcome, repoRoot: repoRoot)
            // Cleared after the alert, not before it. Cleared before, a click
            // while the alert was up started a second fetch and queued a
            // second alert behind the first. Seen on 2026-09-18, in the hand
            // test of the first installed build.
            self.updateCheckInProgress = false
        }
    }

    /// Modal and in front, like the Accessibility alert: the person clicked
    /// and is waiting for the answer. "Update Now" hands the rest to Terminal,
    /// which is where `update.sh` was written to run and the one window that
    /// outlives `install.sh` quitting this app.
    private func present(_ outcome: UpdateCheck.Outcome, repoRoot: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        switch outcome {
        case .noUpstream, .gitFailed: alert.alertStyle = .warning
        case .upToDate, .reinstallNeeded, .behind: alert.alertStyle = .informational
        }
        alert.messageText = outcome.title
        alert.informativeText = outcome.detail(
            updateScript: UpdateCheck.updateScriptPath(repoRoot: repoRoot))
        guard outcome.offersUpdate else {
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }
        alert.addButton(withTitle: "Update Now")
        alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else {
            log("check for updates: later")
            return
        }
        log("check for updates: opening Terminal on scripts/update.sh")
        Task { @MainActor in
            guard let failure = await UpdateCheck.openUpdateScript(repoRoot: repoRoot) else { return }
            // The failure names the command to run by hand; it goes to the
            // alert and to the log, since the menu has long closed by now.
            self.log("check for updates: \(failure)")
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could not open Terminal"
            alert.informativeText = failure
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    /// The app's diary.
    ///
    /// Writes to stderr and to a file. Opened from Finder, the app's stderr goes
    /// nowhere — which is why three bugs in a row (the discarded icon, the crash
    /// on the permission and the black icon on a black background) had to be
    /// diagnosed by looking at the screen instead of reading a log.
    /// Truncated on every launch: it is diagnostics for the current session, not
    /// history.
    ///
    /// Never receives transcription, history or vocabulary text: the file stays
    /// on disk and "Clear History" does not touch it, so any text here would be
    /// a copy of what the user said beyond their reach. Only time, size and state.
    private func log(_ message: String) {
        let line = "nevertype: \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        guard let handle = try? FileHandle(forWritingTo: Self.logURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// Kept open for the life of the process: closing releases the lock.
    private nonisolated(unsafe) static var instanceLock: CInt = -1

    private static func acquireInstanceLock() -> Bool {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(".instance.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        // If the lock cannot be opened, better to let the app run than to hang
        // because of a file.
        guard fd >= 0 else { return true }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        instanceLock = fd
        return true
    }

    static let logURL = appFolderURL().appendingPathComponent("nevertype.log")

    /// Creates the log, or truncates the previous launch's, and answers
    /// whether there was one.
    ///
    /// The answer is the proof that NeverType ran on this Mac before, read
    /// here because the truncation below erases it: every launch since the
    /// app took this name (2026-08-29) creates the file, and nothing in the
    /// app or its scripts deletes it, "Clear History" included. The folder
    /// proves nothing. The lock above creates it on this launch, and
    /// `install.sh` creates it with the model before the first one. The
    /// pause-media switch reads the answer (`storeFirstPauseMedia`).
    private func startLog() -> Bool {
        let existed = FileManager.default.fileExists(atPath: Self.logURL.path)
        try? FileManager.default.createDirectory(
            at: Self.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Self.logURL.path, contents: nil)
        return existed
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    /// The orb rests above every window and a menu does not, so it steps down
    /// while one is open. The reason, with the three window levels, is in
    /// `RecordingOverlay.menuOpenLevel`.
    func menuWillOpen(_ menu: NSMenu) {
        overlay.menuOpened()
    }

    func menuDidClose(_ menu: NSMenu) {
        overlay.menuClosed()
    }
}

/// What the dictation cycle asks of the app, each member one read or one act
/// and no decision: the order and the branches are `DictationCycle`'s, under
/// test. Every member is held line by line by a text oracle, in
/// `MenuLayoutTests` and, for the two media members, `MediaPauseTests`, so a
/// member that starts deciding changes a line.
extension AppDelegate: DictationSurroundings {
    var microphoneAccess: MicrophoneAccess {
        MicrophoneAccess.current
    }

    var accessibilityGranted: Bool {
        HotkeyMonitor.hasAccessibilityPermission
    }

    var microphoneRequestPending: Bool {
        microphoneRequest.isPending
    }

    var modelLoadState: ModelState {
        modelState
    }

    var isRecording: Bool {
        recorder.isRecording
    }

    var mediaPauseEnabled: Bool {
        Self.pausesMedia
    }

    var recordedSamples: [Float] {
        recorder.lastSamples
    }

    var vocabularyPrompt: String? {
        vocabulary.prompt
    }

    var triggerLabel: String {
        monitor.trigger.label
    }

    func logPermissions(microphone: MicrophoneAccess, accessibility: Bool) {
        logPermissionsIfChanged(microphone: microphone, accessibility: accessibility)
    }

    func watchPermissions() {
        permissionWatch.start()
    }

    func drawIcon(_ visual: StatusVisual) {
        render(visual)
    }

    func settleIconAtRest() {
        settleIcon()
    }

    func writeLog(_ line: String) {
        log(line)
    }

    func presentAccessibilityAlert() {
        showAccessibilityRequiredAlert()
    }

    func askMicrophoneAgain() {
        askAgainForMicrophone()
    }

    func presentMicrophoneWaitingAlert() {
        showMicrophoneWaitingAlert()
    }

    func presentMicrophoneAlert() {
        showMicrophoneRequiredAlert()
    }

    func presentModelAlert() {
        showModelMissingAlert()
    }

    func appsUsingTheMicrophone() async -> [String] {
        await MicrophoneUsers.others()
    }

    func presentMicrophoneStuckAlert(apps: [String]) {
        showMicrophoneStuckAlert(apps: apps)
    }

    func startRecording() throws {
        try recorder.start()
    }

    func stopRecording() -> RecordingEnd? {
        recorder.stop()
    }

    func cancelRecording() {
        recorder.cancel()
    }

    func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? {
        keptAudio.keep(file, as: place)
    }

    func pauseMedia() -> MediaPause.Start {
        media.recordingStarted()
    }

    func resumeMedia() async -> MediaPause.End {
        await media.recordingEnded()
    }

    func playStartTone() {
        Feedback.started()
    }

    func playStopTone() {
        Feedback.stopped()
    }

    func playLatchTone() {
        Feedback.latched()
    }

    func playDiscardTone() {
        Feedback.discarded()
    }

    func showPill() {
        overlay.show()
    }

    func hidePill() {
        overlay.hide()
    }

    func pillTranscribing() {
        overlay.transcribing()
    }

    func pillLatched() {
        overlay.latch()
    }

    func pillFailed() {
        overlay.failed()
    }

    func pillProgress(percent: Int) {
        overlay.progress(percent: percent)
    }

    func transcribe(_ samples: [Float], prompt: String?,
                    onProgress: @escaping @Sendable (Int) -> Void) async
        -> Result<(text: String, ms: Int), TranscriptionFailure> {
        await transcription.transcribe(samples, prompt: prompt, onProgress: onProgress)
    }

    func applyReplacements(to text: String) -> String {
        vocabulary.apply(to: text)
    }

    /// Whether the text is in the history on disk: an empty text, a failed
    /// write and a blocked history all answer false.
    func addToHistory(_ text: String) -> Bool {
        history.add(text) && history.lastSaveReachedDisk
    }

    func insert(_ text: String) -> TextInjector.Outcome {
        TextInjector.insert(text)
    }

    /// The two seconds of a short warning: a failure on the icon and the
    /// pill, or a refusal from the menu on the icon only.
    func waitBeforeSettling() async {
        try? await Task.sleep(for: .seconds(2))
    }

    func pendingAudioOldestFirst() -> [URL] {
        keptAudio.pendingOldestFirst()
    }

    /// Off the main thread: `samples(of:)` is async and isolated to no actor.
    func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {
        await keptAudio.samples(of: url)
    }

    func pendingAudioExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func promotePendingAudio(_ url: URL) -> String? {
        keptAudio.promote(url)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// Accessory: no Dock icon. Lives in the menu bar. The windows are the pill (an
// `NSPanel`, in RecordingOverlay), the vocabulary one (VocabularyWindow) and
// the panel that captures a key (TriggerCapturePanel).
app.setActivationPolicy(.accessory)
app.run()
