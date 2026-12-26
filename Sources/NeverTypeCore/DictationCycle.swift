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
/// this in an extension that only forwards, each body held line by line by a
/// text oracle (`MenuLayoutTests`, and `MediaPauseTests` for the two media
/// members), and a fake in `DictationCycleTests` writes down every call in the
/// order it arrives.
///
/// The two seconds of a short warning come in here too
/// (`waitBeforeSettling`), the way `PermissionWatch` takes its interval, so no
/// test waits on a clock.
@MainActor
public protocol DictationSurroundings: AnyObject {
    // Reads, from the system or the app's parts, at the moment they are asked.
    var microphoneAccess: MicrophoneAccess { get }
    var accessibilityGranted: Bool { get }
    var microphoneRequestPending: Bool { get }
    /// How the model load ended, `.loading` until it does.
    var modelLoadState: ModelState { get }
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
    func presentModelAlert()
    /// The other apps with the microphone open (`MicrophoneUsers.others`).
    func appsUsingTheMicrophone() async -> [String]
    func presentMicrophoneStuckAlert(apps: [String])

    // The recorder and the media.
    func startRecording() throws
    /// How the recording ended, nil when nothing was recording.
    func stopRecording() -> RecordingEnd?
    func cancelRecording()
    /// Takes this dictation's `recording.wav` to `last.wav` or `pending/`
    /// (`KeptAudio.keep`), and answers the line for the log.
    func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String?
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
    /// The pill says a dictation failed, on screen whatever "Always Show
    /// Pill" says (`PillVisibility`).
    func pillFailed()
    func pillProgress(percent: Int)

    // The transcription and the text.
    func transcribe(_ samples: [Float], prompt: String?,
                    onProgress: @escaping @Sendable (Int) -> Void) async
        -> Result<(text: String, ms: Int), TranscriptionFailure>
    func applyReplacements(to text: String) -> String
    /// Puts the text in the history, and answers whether the history with it
    /// reached the disk (`TranscriptHistory.lastSaveReachedDisk`).
    func addToHistory(_ text: String) -> Bool
    func insert(_ text: String) -> TextInjector.Outcome
    /// How long a short warning stays before it goes back to rest: a failure
    /// on the icon and the pill, or a refusal from the menu on the icon only.
    /// Two seconds in the app.
    func waitBeforeSettling() async

    // "Transcribe Again": the audio in `pending/` (`KeptAudio`).
    /// The queue, oldest first (`KeptAudio.pendingOldestFirst`).
    func pendingAudioOldestFirst() -> [URL]
    /// The samples of one file, read off the main thread
    /// (`KeptAudio.samples(of:)`), or why it cannot be read.
    func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure>
    /// Whether the file is still on disk: "Clear History…" can delete it
    /// while it is transcribed.
    func pendingAudioExists(_ url: URL) -> Bool
    /// The file to `last.wav` (`KeptAudio.promote`), and the line for the
    /// log when that fails.
    func promotePendingAudio(_ url: URL) -> String?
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

    /// Where a finished recording's text goes.
    private enum Destination {
        /// Where the cursor is, from a release of the key.
        case cursor
        /// Only the history: the menu ended the recording, and the cursor
        /// is wherever the menu left the focus, not where the person spoke to.
        case historyOnly
    }

    /// Set by `.latched`, so a cancel can say which key did it: locked, only
    /// Esc cancels (`HotkeyMonitor`), and the event does not say which key
    /// came. Before, a locked recording thrown away with Esc logged "regular
    /// key pressed during the hold".
    private var latched = false

    /// Set by `recorderFailed`, and by the release when the recorder says
    /// something went wrong, and read when the text comes back empty, at the
    /// delivery: an empty text after a recorder error is a failure, however
    /// short, and the error may arrive after the release.
    private var recorderErrored = false

    /// A failure that stays on the icon and the pill until a dictation starts
    /// recording: the transcription failed, the recorder did not open, or it
    /// gave no recording back. Nothing else puts it away, so a redraw at rest
    /// reads it through `showsFailure` and keeps the slash.
    private var standingFailure = false

    /// The short warning that owns the icon's slash and the one that owns the
    /// pill's failure, each by its number. The end of a wait puts back only
    /// what its own warning still owns: a `Task` from an older wait used to
    /// redraw over the slash of a newer failure (audit of never-type-nucleo
    /// part 1, finding 1). A new recording or a standing failure takes both
    /// away from whatever wait is running.
    private var iconWarning: Int?
    private var pillWarning: Int?
    private var lastWarning = 0

    /// "Transcribe Again" has a session of its own, beside the dictation's.
    private var retrySession = TranscriptionSession()
    /// Whether the pill, the icon and the failure that stays are the
    /// queue's. Set when it starts, and taken by a dictation that starts
    /// recording or whose recorder fails to open: from then on the queue's
    /// progress and end touch nothing the person sees, and never erase a
    /// newer failure.
    private var retryOwnsDisplay = false
    /// The file of the queue running, by number, so a late progress report
    /// of a file already done does not move the pill.
    private var retryFile = 0

    public init(surroundings: any DictationSurroundings) {
        self.surroundings = surroundings
    }

    /// Read by the icon rule and by the update check, which refuses to put an
    /// alert in front of a dictation.
    public var isTranscribing: Bool { transcriptionSession.isTranscribing }

    /// Whether a failure is on show, for `StatusIcon.redraw`: the end of the
    /// model load, the permission watch and an older wait each redrew the
    /// normal icon over a transcription that had failed, while the pill said
    /// otherwise.
    public var showsFailure: Bool { standingFailure || iconWarning != nil }

    /// Whether "Transcribe Again" is running its queue. Not `isTranscribing`,
    /// which refuses the key, silences the icon rule and holds the update
    /// check, and goes on speaking of the dictation alone: with one session
    /// for both, the release of a dictation made during the queue fell in
    /// the `guard` of `transcriptionSession.begin()` in `finishRecording`,
    /// and the speech was gone with no line and the pill stuck (audit of
    /// part 2).
    public var transcribingAgain: Bool { retrySession.isTranscribing }

    /// From the menu's "Transcribe Again": the audio in `pending/`, oldest
    /// first, one at a time, into the history and never pasted. Nothing
    /// calls it on its own: no retry at launch, no limit, no deadline, and
    /// deleting is the person's (decided on 2026-12-21, "the audio stays on
    /// the Mac until it becomes text").
    ///
    /// The menu greys the line during a dictation and while the queue runs,
    /// and the click asks both again, because a menu already open is not
    /// redrawn. With no model, the key's alert.
    public func transcribeAgain() {
        guard !surroundings.isRecording, !transcriptionSession.isTranscribing else {
            surroundings.writeLog("transcribe again: ignored, a dictation is in progress")
            return
        }
        guard !retrySession.isTranscribing else {
            surroundings.writeLog("transcribe again: ignored, it is already running")
            return
        }
        // The shape of the key's refusal (`DictationAttempt`): a model still
        // loading is waited for by the transcription itself.
        guard surroundings.modelLoadState != .notLoaded else {
            surroundings.drawIcon(.blocked)
            surroundings.writeLog("model not loaded: transcribe again did not start")
            Task { @MainActor [weak self] in
                self?.surroundings.presentModelAlert()
            }
            return
        }
        let queue = surroundings.pendingAudioOldestFirst()
        guard !queue.isEmpty else {
            surroundings.writeLog("transcribe again: nothing in pending/")
            return
        }
        guard let session = retrySession.begin() else { return }
        // It starts the way a dictation starts: the failure that stays and
        // the short warnings on show go, and the pill and the icon are the
        // queue's until a dictation takes them.
        standingFailure = false
        iconWarning = nil
        pillWarning = nil
        retryOwnsDisplay = true
        surroundings.settleIconAtRest()
        surroundings.pillTranscribing()
        surroundings.writeLog("transcribe again: \(queue.count) audio file\(queue.count == 1 ? "" : "s") in pending/, oldest first")
        Task { @MainActor in
            await self.runAgain(queue, session: session)
        }
    }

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
                microphoneRequestPending: surroundings.microphoneRequestPending,
                model: surroundings.modelLoadState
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
            case .showModelWarning:
                // The shape of a permission refusal, and like one it leaves
                // the pill and any failure on show alone: the alert is on
                // screen, and a refused press is not a new dictation.
                surroundings.drawIcon(.blocked)
                surroundings.writeLog("model not loaded: recording did not start")
                Task { @MainActor [weak self] in
                    self?.surroundings.presentModelAlert()
                }
                return false
            case .startRecording:
                break
            }
            do {
                try surroundings.startRecording()
                // Only a recording that started ends the failures on show: a
                // press refused for a permission is not a new dictation.
                standingFailure = false
                iconWarning = nil
                pillWarning = nil
                // The dictation comes first: the pill is its own from here.
                retryOwnsDisplay = false
                latched = false
                recorderErrored = false
                // After the microphone opened, so a recording that failed to
                // start leaves the music alone.
                if surroundings.mediaPauseEnabled { logMediaStart(surroundings.pauseMedia()) }
                surroundings.playStartTone()
                surroundings.drawIcon(.recording)
                surroundings.showPill()
                return true
            } catch {
                // Its failure is newer than anything the queue would show.
                retryOwnsDisplay = false
                failUntilTheNextRecording()
                surroundings.writeLog("failed to start recording: \(error)")
                if case AudioError.microphoneNotAnswering = error { explainStuckMicrophone() }
                return false
            }
        case .released:
            guard surroundings.isRecording else { return false }
            return finishRecording(to: .cursor)
        case .latched:
            // The recording has been running since the first tap; here only
            // what keeps it alive changes — the state machine, not the key.
            latched = true
            surroundings.playLatchTone()
            surroundings.pillLatched()
            surroundings.writeLog("hands-free locked. Tap \(surroundings.triggerLabel) to transcribe, Esc to discard.")
            return true
        case .cancelled:
            discardRecording(reason: latched ? "Esc pressed in hands-free" : "regular key pressed during the hold")
            return true
        }
    }

    /// The recorder failed in the middle of a recording. Without this, the
    /// error died in a stderr that goes nowhere when the app is opened from
    /// Finder. The recording is not ended here: `isRecording` only falls in
    /// `stop()` and `cancel()`, so the release still finishes it, and the
    /// release's redraw by the rule takes the slash away.
    ///
    /// The pill is left saying it records, because the microphone is still
    /// open: it used to go back to rest here, with the capture running.
    public func recorderFailed(_ message: String) {
        recorderErrored = true
        surroundings.drawIcon(.blocked)
        surroundings.writeLog(message)
    }

    /// Ends a recording whose gesture the monitor has just thrown away, and
    /// keeps what was said.
    ///
    /// Switching the key or hands-free resets the state machine, and the
    /// recording that gesture had started would go on with nothing able to stop
    /// it: hands-free holds no key to release, and the reset already took the
    /// state a tap would have finished. Reachable from the menu, which is open
    /// during a hands-free recording precisely when somebody locked by accident
    /// and is looking for the way out.
    ///
    /// It used to throw the recording away, and the person lost what they had
    /// said by touching the menu (decided on 2026-12-21: transcribe it and keep
    /// it). The text goes to the history only: the menu took the focus, so a
    /// ⌘V would land wherever the menu left it. The recorder stops here, so the
    /// menu's change holds at once and the transcription runs behind it.
    public func keepOrphanRecording(_ reason: String) {
        guard surroundings.isRecording else { return }
        surroundings.writeLog("recording ended from the menu (\(reason)): transcribing it into the history, without pasting")
        finishRecording(to: .historyOnly)
    }

    /// Back to the icon at rest after a refusal from the menu, so the app does
    /// not stay stuck in an error state, and a slash with another cause stays
    /// (audit B3 of part 1b). The menu draws the slash; this owns it for the
    /// two seconds. Not awaited by the caller.
    public func flashIdle() {
        warnBriefly(pill: false)
    }

    /// Stop, transcribe and deliver, from a release or from the menu: the same
    /// order either way, so the failures on the way are the same too.
    @discardableResult
    private func finishRecording(to destination: Destination) -> Bool {
        surroundings.playStopTone()
        let stopped = surroundings.stopRecording()
        latched = false
        resumeMedia()
        surroundings.settleIconAtRest()
        // Memory comes before the disk (2026-12-21): with samples, a dictation
        // is transcribed whatever happened to its file. `stop()` used to give
        // nothing back when the file failed, and the dictation was dropped
        // with every sample in memory. What is left for this line is an error
        // with no sample at all, and its error follows through
        // `recorderFailed`. Before part 2, the pill went back to rest here and
        // the dictation vanished with no sign of it.
        guard let end = stopped, !(end.errored && end.samples == 0) else {
            failUntilTheNextRecording()
            var line = "the recorder gave no recording back: nothing to transcribe, and its error follows"
            if let file = stopped?.file, let kept = surroundings.keepRecording(file, as: .pending) {
                line += "; " + kept
            }
            surroundings.writeLog(line)
            return false
        }
        if end.errored { recorderErrored = true }
        // The pill stays on screen saying "working" until the text comes
        // out. Before, it went back to idle here, and the app spent the
        // whole transcription with no sign of what was happening.
        surroundings.pillTranscribing()
        let samples = surroundings.recordedSamples
        guard let session = transcriptionSession.begin() else { return false }
        surroundings.writeLog("recorded: \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / AudioSpec.sampleRate)) s)")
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
                self.deliver(corrected, to: destination, samples: samples.count, file: end.file)
            case .failure(let failure):
                // Visible signal: without this the dictation vanished in
                // silence: the icon is already back at rest, the app has
                // no window, and stderr goes nowhere when opened from Finder.
                // It stays until the next recording, through any redraw at
                // rest, because `showsFailure` keeps the rule's slash.
                // The audio goes to `pending/` first, so the line can say
                // under which name it waits to become text.
                let kept = self.surroundings.keepRecording(end.file, as: .pending)
                self.surroundings.writeLog("TRANSCRIPTION FAILED: \(failure.reason)" + (kept.map { "; " + $0 } ?? ""))
                self.failUntilTheNextRecording()
            }
        }
        return true
    }

    /// Throws the running recording away: the tone, the pill and the icon all
    /// go back to rest, and the audio is not transcribed.
    ///
    /// A cancelled press is not a dictation. The key can be a modifier (Right
    /// ⌘ by default), and a shortcut with it starts recording and cancels when
    /// the other key arrives: the press took the pill from the queue for good,
    /// it left the screen with the file still running, and the rest waited for
    /// a click with nothing dictated. With the queue still running, the pill
    /// goes back to it, in "transcribing". A file that ended during the press
    /// already stopped the queue, and the rest waits, as before.
    private func discardRecording(reason: String) {
        latched = false
        surroundings.playDiscardTone()
        surroundings.cancelRecording()
        resumeMedia()
        if retrySession.isTranscribing {
            retryOwnsDisplay = true
            surroundings.pillTranscribing()
        } else {
            surroundings.hidePill()
        }
        surroundings.settleIconAtRest()
        surroundings.writeLog("cancelled: \(reason)")
    }

    /// Why the queue stopped before its end.
    private enum AgainStop {
        case dictation
        case deleted
        case historyFull
    }

    /// The queue of "Transcribe Again", one file at a time. A dictation that
    /// starts in the middle lets the file running end, since the whisper
    /// context does one transcription at a time and `Transcriber` cannot
    /// abort, and the rest waits for another click.
    private func runAgain(_ queue: [URL], session: UUID) async {
        var became = 0
        var empty = 0
        var emptyOfASecond = false
        var failed: [URL] = []
        var tried = 0
        var stop: AgainStop?
        files: for url in queue {
            guard retryOwnsDisplay else {
                stop = .dictation
                break
            }
            // The history keeps `limit` texts: past that, the first texts of
            // this click would leave it while their audio had already become
            // `last.wav` and been replaced by the next. Counted in texts that
            // went in, not files tried, or audio that always fails at the
            // front would keep the queue from ever reaching the rest.
            guard became < TranscriptHistory.limit else {
                stop = .historyFull
                break
            }
            tried += 1
            // The ring only goes forward between two zeros, and the zero comes
            // when the pill enters "transcribing": entered once, at the click,
            // it stayed full from the second file on. The first file entered
            // it with the click.
            if tried > 1 { surroundings.pillTranscribing() }
            retryFile += 1
            let file = retryFile
            let name = "pending/" + url.lastPathComponent
            let samples: [Float]
            switch await surroundings.loadPendingAudio(url) {
            case .failure(let failure):
                // Finding L4 of part 3: a header cut by a power loss reaches
                // `pending/` with no audio. It stays, the person deletes it.
                // The line does not say so: a file deleted before the read
                // fails here too, and the summary counts what stays.
                surroundings.writeLog("transcribe again: \(name) could not be read (\(failure.reason))")
                failed.append(url)
                continue files
            case .success(let read):
                samples = read
            }
            // A dictation that started during the read: this file has not
            // reached the model, and handed over now it would make the
            // dictation's text wait for it.
            guard retryOwnsDisplay else {
                tried -= 1
                stop = .dictation
                break files
            }
            surroundings.writeLog("transcribing again \(name): \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / AudioSpec.sampleRate)) s)")
            let report: @Sendable (Int) -> Void = { percent in
                Task { @MainActor in
                    guard self.retryOwnsDisplay, self.retryFile == file, self.retrySession.accepts(session) else { return }
                    self.surroundings.pillProgress(percent: percent)
                }
            }
            let result = await surroundings.transcribe(samples, prompt: surroundings.vocabularyPrompt, onProgress: report)
            switch result {
            case .failure(let failure):
                surroundings.writeLog("TRANSCRIPTION FAILED again for \(name): \(failure.reason); it stays in pending/")
                failed.append(url)
            case .success(let result):
                let corrected = surroundings.applyReplacements(to: result.text)
                var line = "transcribed again in \(result.ms) ms: \(result.text.count) chars"
                if corrected != result.text { line += ", \(corrected.count) after replacements" }
                surroundings.writeLog(line)
                // Read on disk right before the history, in the same turn,
                // with no suspension until the history and the rename: an
                // audio the person deleted while it was transcribed does not
                // come back as text.
                guard surroundings.pendingAudioExists(url) else {
                    surroundings.writeLog("\(name) was deleted while it was transcribed again: its text was dropped, and the queue stops")
                    stop = .deleted
                    break files
                }
                // Spaces only are empty here, because the history keeps none
                // of them: a replacement that deletes a word can leave a space.
                if corrected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Empty becomes `last.wav` too, as a dictation's does, or
                    // the line would stay in the menu for good. From a second
                    // on it is the dictation's two-second failure.
                    surroundings.writeLog("\(name) came back empty: nothing for the history")
                    empty += 1
                    if Double(samples.count) >= AudioSpec.sampleRate { emptyOfASecond = true }
                } else {
                    became += 1
                    // Only once the history with the text is on disk (part
                    // 3's order). A write that failed, or a blocked history,
                    // left the text in memory alone, and the next file
                    // replaced its audio in `last.wav`: on quitting, both were
                    // gone. The text stays in the menu, the audio in
                    // `pending/`: one copy too many, never one too few, as a
                    // `promote` that fails.
                    guard surroundings.addToHistory(corrected) else {
                        surroundings.writeLog("transcribe again: the history could not be saved to disk, so \(name) stays in pending/; its text is in the menu")
                        continue files
                    }
                }
                if let line = surroundings.promotePendingAudio(url) { surroundings.writeLog(line) }
            }
        }
        retrySession.finish(session)
        // What failed and is still on disk: "Clear History…" may have taken
        // it, and a failure with nothing behind it would stay for nothing.
        let stays = failed.filter { surroundings.pendingAudioExists($0) }
        var summary = "transcribe again: \(became) became text, \(empty) came back empty, \(stays.count) failed and stay in pending/"
        if let stop {
            // Only what is still on disk waits: with "Clear History…" in the
            // middle, nothing was left, and the line said otherwise.
            let waiting = queue.dropFirst(tried).filter { surroundings.pendingAudioExists($0) }.count
            if waiting > 0 {
                let why: String
                switch stop {
                // Not "started": a recorder that never opened stops it too.
                case .dictation: why = "a dictation came first"
                case .deleted: why = "an audio was deleted"
                case .historyFull: why = "the history keeps \(TranscriptHistory.limit) texts and this click made that many"
                }
                summary += "; \(waiting) not tried, because \(why): \(waiting == 1 ? "it waits" : "they wait") for another click"
            }
        }
        surroundings.writeLog(summary)
        guard retryOwnsDisplay else { return }
        retryOwnsDisplay = false
        if !stays.isEmpty {
            failUntilTheNextRecording()
        } else if emptyOfASecond {
            failBriefly()
        } else {
            surroundings.hidePill()
            surroundings.settleIconAtRest()
        }
    }

    /// The slash says that it failed and nothing of the way out, which is in
    /// another app: a stuck microphone is only freed when everybody lets go.
    private func explainStuckMicrophone() {
        Task { @MainActor [weak self] in
            guard let apps = await self?.surroundings.appsUsingTheMicrophone() else { return }
            self?.surroundings.writeLog("microphone open in: \(apps.isEmpty ? "no other app" : apps.joined(separator: ", "))")
            self?.surroundings.presentMicrophoneStuckAlert(apps: apps)
        }
    }

    /// The slash and the failed pill, kept until a dictation starts recording.
    /// It replaces any short warning running, so an older wait cannot end it.
    private func failUntilTheNextRecording() {
        standingFailure = true
        iconWarning = nil
        pillWarning = nil
        surroundings.drawIcon(.blocked)
        surroundings.pillFailed()
    }

    /// Owns the icon's slash, and the pill's failure with `pill`, for two
    /// seconds, then puts back only what this warning still owns.
    private func warnBriefly(pill: Bool) {
        lastWarning += 1
        let warning = lastWarning
        iconWarning = warning
        if pill { pillWarning = warning }
        Task { @MainActor in
            await self.surroundings.waitBeforeSettling()
            if self.iconWarning == warning {
                self.iconWarning = nil
                self.surroundings.settleIconAtRest()
            }
            if self.pillWarning == warning {
                self.pillWarning = nil
                self.surroundings.hidePill()
            }
        }
    }

    /// A failure the person sees for two seconds on the icon and the pill.
    private func failBriefly() {
        surroundings.drawIcon(.blocked)
        surroundings.pillFailed()
        warnBriefly(pill: true)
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

    /// Takes the audio where it goes, and writes the line it answers.
    private func keepAudio(_ file: RecordingEnd.File, as place: KeptAudio.Place) {
        if let line = surroundings.keepRecording(file, as: place) { surroundings.writeLog(line) }
    }

    /// Puts the text where it goes: the cursor, or only the history. The audio
    /// becomes `last.wav` only once the text is in the history and delivered:
    /// if the app dies before that, it is still `recording.wav`, and the next
    /// launch keeps it in `pending/`.
    private func deliver(_ text: String, to destination: Destination, samples: Int, file: RecordingEnd.File) {
        guard !text.isEmpty else {
            surroundings.writeLog("empty transcription — nothing to insert")
            keepAudio(file, as: .last)
            // From a second of audio on, an empty text is a failure: the app
            // cannot tell speech that was lost from silence, and whoever spoke
            // needs to know nothing came out. Under a second is a tap or a key
            // held by mistake, and stays at rest.
            // Counted in samples, so a test needs no clock.
            //
            // The recorder's flag is read here, not copied at the release: the
            // error of a block `stop()` still drains arrives through a `Task`
            // after the release returned, and a copy made then missed it, so a
            // short dictation that came back empty ended at rest (finding 1 of
            // the never-type-nucleo part 2 audit). No dictation starts during a
            // transcription, so the flag is still this dictation's.
            if Double(samples) >= AudioSpec.sampleRate || recorderErrored {
                failBriefly()
            }
            return
        }
        // The answer is the queue's: this text is pasted too, and the
        // dictation's audio follows part 3's rule.
        _ = surroundings.addToHistory(text)

        guard destination == .cursor else {
            keepAudio(file, as: .last)
            surroundings.writeLog("the text went to the history without pasting, because the menu ended the recording. Copy it from the menu, under \"Copy Last Transcription\".")
            return
        }

        let outcome = surroundings.insert(text)
        keepAudio(file, as: .last)
        switch outcome {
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
            failBriefly()
        case .noEditableField(let role):
            // The same three signals as any other insertion failure: the 2 s
            // failure, the line here, and the text reachable from the menu (it
            // went into the history above). The message names the way out,
            // because this is the path that can be wrong on an app nobody here
            // has tried: if it refuses where you can type, the key turns the
            // check off and the app goes back to pasting blindly.
            surroundings.writeLog("the focused element takes no text (\(role)). Did not paste, so the ⌘V would not become a shortcut in the app in front. The text is on the clipboard and in the menu, under \"Copy Last Transcription\". To turn this check off: defaults write com.nevertype.app \(PasteTarget.checkKey) -bool false")
            failBriefly()
        case .failed(let reason):
            surroundings.writeLog("could not insert: \(reason). The text is in the menu.")
            failBriefly()
        }
    }
}
