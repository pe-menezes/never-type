import Foundation

/// Why a transcription failed, carried to the cycle instead of a `nil`.
///
/// `Result` requires the failure to conform to `Error`; a String does not.
public struct TranscriptionFailure: Error {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

/// What the dictation cycle asks of the app.
///
/// Each member is a read of the system or an act, with no decision inside:
/// the decisions are the cycle's, under test. The cycle lived in `main.swift`,
/// which the tests could only read as text, and a call moved inside it stayed
/// green unless a line oracle happened to hold that line. The app implements
/// this in an extension that only forwards, held line by line in
/// `MenuLayoutTests`, and a fake in `DictationCycleTests` writes down every
/// call in the order it arrives.
///
/// The two seconds of a failure's slash come in here too
/// (`waitBeforeSettling`), the way `PermissionWatch` takes its interval, so no
/// test waits on a clock.
@MainActor
public protocol DictationSurroundings: AnyObject {
    // Reads, from the system or the app's parts, at the moment they are asked.
    var microphoneAccess: MicrophoneAccess { get }
    var accessibilityGranted: Bool { get }
    var microphoneRequestPending: Bool { get }
    var isRecording: Bool { get }
    var mediaPauseEnabled: Bool { get }
    var recordedSamples: [Float] { get }
    var vocabularyPrompt: String? { get }
    var triggerLabel: String { get }

    // The permissions and the icon.
    func logPermissions(microphone: MicrophoneAccess, accessibility: Bool)
    func watchPermissions()
    func drawIcon(_ visual: StatusVisual)
    /// The icon at rest by `StatusIcon.redraw`, from a fresh reading.
    func settleIconAtRest()
    func writeLog(_ line: String)

    // The ways out of a refused key press.
    func presentAccessibilityAlert()
    func askMicrophoneAgain()
    func presentMicrophoneWaitingAlert()
    func presentMicrophoneAlert()

    // The recorder and the media.
    func startRecording() throws
    func stopRecording() -> URL?
    func cancelRecording()
    func pauseMedia() -> MediaPause.Start
    func resumeMedia() async -> MediaPause.End

    // The tones and the pill.
    func playStartTone()
    func playStopTone()
    func playLatchTone()
    func playDiscardTone()
    func showPill()
    func hidePill()
    func pillTranscribing()
    func pillLatched()
    func pillProgress(percent: Int)

    // The transcription and the text.
    func transcribe(_ samples: [Float], prompt: String?,
                    onProgress: @escaping @Sendable (Int) -> Void) async
        -> Result<(text: String, ms: Int), TranscriptionFailure>
    func applyReplacements(to text: String) -> String
    func addToHistory(_ text: String)
    func insert(_ text: String) -> TextInjector.Outcome
    /// How long a failure's slash stays before the icon goes back to the
    /// rule: two seconds in the app.
    func waitBeforeSettling() async
}

/// Record, transcribe, deliver, and every way a dictation fails.
///
/// The order of each path is what the person hears and sees dozens of times a
/// day, and each one carries the reason it is in that order, from the audit or
/// the defect that set it. The session lives here, so a late progress report
/// or a result from an older inference never reaches the pill or the text.
@MainActor
public final class DictationCycle {
    /// Strong: the app owns the cycle and lives as long as the process.
    private let surroundings: any DictationSurroundings
    private var transcriptionSession = TranscriptionSession()

    public init(surroundings: any DictationSurroundings) {
        self.surroundings = surroundings
    }

    /// Read by the icon rule and by the update check, which refuses to put an
    /// alert in front of a dictation.
    public var isTranscribing: Bool { transcriptionSession.isTranscribing }

    /// Returns whether a `.pressed` event started recording. The monitor uses a
    /// refusal to reset its own latch before the release can arm hands-free.
    @discardableResult
    public func handle(_ event: HotkeyMonitor.Event) -> Bool {
        switch event {
        case .pressed:
            // Read once for both uses, so the log line and the decision agree.
            let microphone = surroundings.microphoneAccess
            let accessibility = surroundings.accessibilityGranted
            surroundings.logPermissions(microphone: microphone, accessibility: accessibility)
            // A permission taken away after the watch stopped: watch again, so
            // the slash this trigger draws goes away once it is back.
            surroundings.watchPermissions()
            switch DictationAttempt.decide(
                microphone: microphone,
                accessibilityAuthorized: accessibility,
                isTranscribing: transcriptionSession.isTranscribing,
                microphoneRequestPending: surroundings.microphoneRequestPending
            ) {
            case .waitForTranscription:
                surroundings.writeLog("transcription in progress: wait for the result before recording again")
                return false
            case .showAccessibilityWarning:
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("Accessibility not granted: recording blocked before capturing audio")
                // Return the rejection before entering AppKit's nested modal loop.
                // The monitor resets its latch synchronously from this result;
                // only the next main-actor turn is allowed to present the alert.
                Task { @MainActor [weak self] in
                    self?.surroundings.presentAccessibilityAlert()
                }
                return false
            case .requestMicrophoneAccess:
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("microphone not answered yet: recording did not start, asking again")
                // The system prompt is the only place this answer can be given.
                // Asked after returning, for the same reason as the alert above.
                Task { @MainActor [weak self] in
                    self?.surroundings.askMicrophoneAgain()
                }
                return false
            case .showMicrophoneWaitingAlert:
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("microphone request still open: recording did not start")
                Task { @MainActor [weak self] in
                    self?.surroundings.presentMicrophoneWaitingAlert()
                }
                return false
            case .showMicrophoneWarning:
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("microphone \(microphone.rawValue): recording blocked before capturing audio")
                Task { @MainActor [weak self] in
                    self?.surroundings.presentMicrophoneAlert()
                }
                return false
            case .startRecording:
                break
            }
            do {
                try surroundings.startRecording()
                // After the microphone opened, so a recording that failed to
                // start leaves the music alone.
                if surroundings.mediaPauseEnabled { logMediaStart(surroundings.pauseMedia()) }
                surroundings.playStartTone()
                surroundings.drawIcon(.recording)
                surroundings.showPill()
                return true
            } catch {
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("failed to start recording: \(error)")
                return false
            }
        case .released:
            guard surroundings.isRecording else { return false }
            surroundings.playStopTone()
            let url = surroundings.stopRecording()
            resumeMedia()
            surroundings.settleIconAtRest()
            guard url != nil else {
                surroundings.hidePill()
                return false
            }
            // The pill stays on screen saying "working" until the text comes
            // out. Before, it went back to idle here, and the app spent the
            // whole transcription with no sign of what was happening.
            surroundings.pillTranscribing()
            let samples = surroundings.recordedSamples
            guard let session = transcriptionSession.begin() else { return false }
            surroundings.writeLog("recorded: \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / 16_000)) s)")
            Task {
                // The closure is called on the actor's thread, so the hop to
                // main is written out and checked by the compiler instead of
                // being assumed. Same shape as `AudioRecorder.onLevel`.
                let report: @Sendable (Int) -> Void = { percent in
                    Task { @MainActor in
                        guard self.transcriptionSession.accepts(session) else { return }
                        self.surroundings.pillProgress(percent: percent)
                    }
                }
                let result = await self.surroundings.transcribe(samples, prompt: self.surroundings.vocabularyPrompt,
                                                                onProgress: report)
                guard self.transcriptionSession.finish(session) else { return }
                switch result {
                case .success(let result):
                    // The replacements run here, on the finished text: they are
                    // deterministic and do not go through the model.
                    let corrected = self.surroundings.applyReplacements(to: result.text)
                    // Time and size, never the text. Until 2026-08-29 these lines
                    // wrote the whole transcription to `nevertype.log` — a copy
                    // on disk that no doc mentioned and that "Clear History"
                    // does not delete. The "transcribed in N ms" prefix stays:
                    // it is what the backlog's latency measurement reads.
                    var line = "transcribed in \(result.ms) ms: \(result.text.count) chars"
                    if corrected != result.text {
                        line += ", \(corrected.count) after replacements"
                    }
                    self.surroundings.writeLog(line)
                    self.surroundings.hidePill()
                    // After `finish`, because the rule draws nothing while
                    // transcribing. Before `deliver`, whose failures draw the
                    // two-second slash. Without it, a slash that arrived during
                    // the transcription was lost (audit B7 of part 1b).
                    self.surroundings.settleIconAtRest()
                    self.deliver(corrected)
                case .failure(let failure):
                    // Visible signal: without this the dictation vanished in
                    // silence: the icon is already back at rest, the app has
                    // no window, and stderr goes nowhere when opened from Finder.
                    // Nothing redraws after it, so the slash stays until the
                    // next dictation (audit L3 of part 2b).
                    self.surroundings.writeLog("TRANSCRIPTION FAILED: \(failure.reason)")
                    self.surroundings.hidePill()
                    self.surroundings.drawIcon(.blocked)
                }
            }
            return true
        case .latched:
            // The recording has been running since the first tap; here only
            // what keeps it alive changes — the state machine, not the key.
            surroundings.playLatchTone()
            surroundings.pillLatched()
            surroundings.writeLog("hands-free locked. Tap \(surroundings.triggerLabel) to transcribe, Esc to discard.")
            return true
        case .cancelled:
            discardRecording(reason: "regular key pressed during the hold")
            return true
        }
    }

    /// The recorder failed in the middle of a recording. Without this, the
    /// error died in a stderr that goes nowhere when the app is opened from
    /// Finder. The recording is not ended here: `isRecording` only falls in
    /// `stop()` and `cancel()`, so the release still finishes it.
    public func recorderFailed(_ message: String) {
        surroundings.hidePill()
        surroundings.drawIcon(.blocked)
        surroundings.writeLog(message)
    }

    /// Ends a recording whose gesture the monitor has just thrown away.
    ///
    /// Switching the key or hands-free resets the state machine, and the
    /// recording that gesture had started would go on with nothing able to stop
    /// it: hands-free holds no key to release, and the reset already took the
    /// state a tap would have finished. Reachable from the menu, which is open
    /// during a hands-free recording precisely when somebody locked by accident
    /// and is looking for the way out. Not watched happening: the app was built,
    /// installed and exercised by hand on 2026-09-01, and switching hands-free
    /// off in the middle of a recording is the path nobody walked in that pass.
    public func endOrphanRecording(_ reason: String) {
        guard surroundings.isRecording else { return }
        discardRecording(reason: reason)
    }

    /// Back to the icon at rest after signaling a problem, so the app does not
    /// stay stuck in an error state because of one dictation, and a slash with
    /// another cause stays (audit B3 of part 1b). The rule already draws
    /// nothing during a dictation, so that condition does not repeat here.
    /// Not awaited by the caller: the menu calls it too.
    public func flashIdle() {
        Task { @MainActor in
            await self.surroundings.waitBeforeSettling()
            self.surroundings.settleIconAtRest()
        }
    }

    /// Throws the running recording away: the tone, the pill and the icon all
    /// go back to rest, and the audio is not transcribed.
    private func discardRecording(reason: String) {
        surroundings.playDiscardTone()
        surroundings.cancelRecording()
        resumeMedia()
        surroundings.hidePill()
        surroundings.settleIconAtRest()
        surroundings.writeLog("cancelled: \(reason)")
    }

    private func logMediaStart(_ start: MediaPause.Start) {
        switch start {
        case .nothingPlaying: break
        case .paused(let apps): surroundings.writeLog("media: paused (\(apps.count) app\(apps.count == 1 ? "" : "s") playing)")
        case .keptPaused: surroundings.writeLog("media: still paused from the previous recording")
        case .commandFailed: surroundings.writeLog("media: PAUSE FAILED: MediaRemote refused the command or is missing")
        }
    }

    /// Plays the music again once the recording is over, kept or discarded.
    ///
    /// Not awaited by the caller: the wait for the player's quiet is up to
    /// 3.5 s (`MediaPause`), and the transcription does not queue behind it.
    /// Called with the preference off too, so music paused before the switch
    /// is not left paused.
    private func resumeMedia() {
        Task { @MainActor in
            switch await surroundings.resumeMedia() {
            case .nothingToResume, .superseded: break
            case .resumed: surroundings.writeLog("media: resumed")
            // The one reading that says the pause did nothing: if MediaRemote
            // stops reaching other apps in a later macOS, this is the line.
            case .stillPlaying(let apps):
                surroundings.writeLog("media: \(apps.count) app\(apps.count == 1 ? "" : "s") kept playing through the pause; not sending play")
            case .commandFailed: surroundings.writeLog("media: PLAY FAILED: MediaRemote refused the command")
            }
        }
    }

    /// Puts the text where the cursor is.
    private func deliver(_ text: String) {
        guard !text.isEmpty else {
            surroundings.writeLog("empty transcription — nothing to insert")
            return
        }
        surroundings.addToHistory(text)

        switch surroundings.insert(text) {
        case .inserted:
            break
        case .blockedBySecureInput:
            // `IsSecureEventInputEnabled()` is a session-wide flag, not "password
            // field in focus": some process turned secure input on — a password
            // field is the common case, but any app can turn it on, including in
            // the background, and some forget to turn it off. While it is on the
            // app does not post the ⌘V (whether refusing is right is under
            // discussion in backlog D3); the text stays on the clipboard and in
            // the menu.
            surroundings.writeLog("secure input is on for this session — did not paste. Some process turned it on (a password field in focus is the common case, but some apps leave it on). The text is on the clipboard and in the menu, under \"Copy Last Transcription\".")
            surroundings.drawIcon(.blocked)
            flashIdle()
        case .noEditableField(let role):
            // The same three signals as any other insertion failure: the 2 s
            // slash, the line here, and the text reachable from the menu (it
            // went into the history above). The message names the way out,
            // because this is the path that can be wrong on an app nobody here
            // has tried: if it refuses where you can type, the key turns the
            // check off and the app goes back to pasting blindly.
            surroundings.writeLog("the focused element takes no text (\(role)). Did not paste, so the ⌘V would not become a shortcut in the app in front. The text is on the clipboard and in the menu, under \"Copy Last Transcription\". To turn this check off: defaults write com.nevertype.app \(PasteTarget.checkKey) -bool false")
            surroundings.drawIcon(.blocked)
            flashIdle()
        case .failed(let reason):
            surroundings.writeLog("could not insert: \(reason). The text is in the menu.")
            surroundings.drawIcon(.blocked)
            flashIdle()
        }
    }
}
