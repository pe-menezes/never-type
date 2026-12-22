import Foundation
import Testing
@testable import NeverTypeCore

/// The dictation cycle: the key, the recording, the transcription, the text
/// and every way out of them.
///
/// It lived in `main.swift`, where the tests could only read it as text: an
/// oracle per line held the order, and the behavior was checked by hand. Here
/// a fake app writes down every read and every act in the order they arrive,
/// and each test compares the whole list, never the presence of one item, so
/// a call moved, added or dropped changes what is compared.
///
/// Nothing here waits on a clock. The two seconds of a failure's slash come in
/// through the app (`waitBeforeSettling`), the same way `PermissionWatch` takes
/// its interval, and the fake answers at once unless the test holds it.
@Suite("Dictation cycle")
struct DictationCycleTests {

    private enum Tone: Equatable {
        case started, stopped, latched, discarded
    }

    /// One read or one act of the app, as the cycle asked for it.
    /// `returned` is written by the test, at the moment `handle` returns, so
    /// the list shows what came before the answer to the monitor and what
    /// came after it.
    private enum Call: Equatable {
        case readMicrophone
        case readAccessibility
        case readRequestPending
        case readModel
        case readRecording
        case readMediaPause
        case readSamples
        case readPrompt
        case readTriggerLabel
        case logPermissions(MicrophoneAccess, Bool)
        case watchPermissions
        case draw(StatusVisual)
        /// With whether the cycle was still transcribing when asked: the rule
        /// draws nothing while transcribing, so a redraw ahead of the end of
        /// the session would draw nothing. And with the failure the rule
        /// reads from the cycle, the one that keeps the slash on any redraw.
        case settleIcon(transcribing: Bool, failing: Bool = false)
        case log(String)
        case accessibilityAlert
        case askMicrophoneAgain
        case microphoneWaitingAlert
        case microphoneAlert
        case modelAlert
        case startRecording
        case stopRecording
        case cancelRecording
        case keep(RecordingEnd.File, KeptAudio.Place)
        case pauseMedia
        case resumeMedia
        case tone(Tone)
        case showPill
        case hidePill
        case pillTranscribing
        case pillLatched
        case pillFailed
        case pillProgress(Int)
        case transcribe([Float], prompt: String?)
        case applyReplacements(String)
        case addToHistory(String)
        case insert(String)
        case waitBeforeSettling
        case returned(Bool)
    }

    private struct OpenFailed: Error, CustomStringConvertible {
        var description: String { "the input device is gone" }
    }

    @MainActor
    private final class FakeApp: DictationSurroundings {
        var calls: [Call] = []
        weak var cycle: DictationCycle?

        var microphone: MicrophoneAccess = .authorized
        var accessibility = true
        var requestPending = false
        var model: ModelState = .ready
        var recording = false
        var pauseEnabled = false
        var samples: [Float] = [Float](repeating: 0, count: 24_000)
        var prompt: String? = "NeverType, whisper"
        var label = "Right ⌘"
        var startError: Error?
        var stopEnd: RecordingEnd? = RecordingEnd(file: .complete, errored: false, samples: 24_000)
        /// What `keepRecording` answers, by place: nothing to say for
        /// `last.wav` when it goes well, the name for `pending/`.
        var keptLines: [KeptAudio.Place: String] = [.pending: "audio kept as pending/20261221-211305.wav"]
        var pauseAnswer: MediaPause.Start = .nothingPlaying
        var resumeAnswer: MediaPause.End = .nothingToResume
        var answer: Result<(text: String, ms: Int), TranscriptionFailure> = .success(("sample text", 120))
        var replacements: (String) -> String = { $0 }
        var insertOutcome: TextInjector.Outcome = .inserted
        /// Every progress callback the cycle handed over, one per session. The
        /// test calls them itself, once it knows where the cycle is.
        var progressReports: [@Sendable (Int) -> Void] = []

        /// Off, the transcription answers at once: a test that expects none
        /// fails on the list instead of hanging on a continuation nobody
        /// resumes (`docs/pitfalls.md`, `.timeLimit`).
        var holdsTranscription = false
        var pendingTranscription: CheckedContinuation<Void, Never>?
        /// On, every wait stays open until the test ends it, several at once
        /// if the cycle starts several: `endWait(_:)` ends one by the order
        /// they started in.
        var holdsFlash = false
        var pendingFlashes: [CheckedContinuation<Void, Never>?] = []

        var microphoneAccess: MicrophoneAccess { calls.append(.readMicrophone); return microphone }
        var accessibilityGranted: Bool { calls.append(.readAccessibility); return accessibility }
        var microphoneRequestPending: Bool { calls.append(.readRequestPending); return requestPending }
        var modelLoadState: ModelState { calls.append(.readModel); return model }
        var isRecording: Bool { calls.append(.readRecording); return recording }
        var mediaPauseEnabled: Bool { calls.append(.readMediaPause); return pauseEnabled }
        var recordedSamples: [Float] { calls.append(.readSamples); return samples }
        var vocabularyPrompt: String? { calls.append(.readPrompt); return prompt }
        var triggerLabel: String { calls.append(.readTriggerLabel); return label }

        func logPermissions(microphone: MicrophoneAccess, accessibility: Bool) {
            calls.append(.logPermissions(microphone, accessibility))
        }
        func watchPermissions() { calls.append(.watchPermissions) }
        func drawIcon(_ visual: StatusVisual) { calls.append(.draw(visual)) }
        func settleIconAtRest() {
            calls.append(.settleIcon(transcribing: cycle?.isTranscribing ?? false,
                                     failing: cycle?.showsFailure ?? false))
        }
        func writeLog(_ line: String) { calls.append(.log(line)) }
        func presentAccessibilityAlert() { calls.append(.accessibilityAlert) }
        func askMicrophoneAgain() { calls.append(.askMicrophoneAgain) }
        func presentMicrophoneWaitingAlert() { calls.append(.microphoneWaitingAlert) }
        func presentMicrophoneAlert() { calls.append(.microphoneAlert) }
        func presentModelAlert() { calls.append(.modelAlert) }

        func startRecording() throws {
            calls.append(.startRecording)
            if let startError { throw startError }
            recording = true
        }
        func stopRecording() -> RecordingEnd? {
            calls.append(.stopRecording)
            recording = false
            return stopEnd
        }
        func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? {
            calls.append(.keep(file, place))
            return keptLines[place]
        }
        func cancelRecording() {
            calls.append(.cancelRecording)
            recording = false
        }
        func pauseMedia() -> MediaPause.Start {
            calls.append(.pauseMedia)
            return pauseAnswer
        }
        func resumeMedia() async -> MediaPause.End {
            calls.append(.resumeMedia)
            return resumeAnswer
        }

        func playStartTone() { calls.append(.tone(.started)) }
        func playStopTone() { calls.append(.tone(.stopped)) }
        func playLatchTone() { calls.append(.tone(.latched)) }
        func playDiscardTone() { calls.append(.tone(.discarded)) }

        func showPill() { calls.append(.showPill) }
        func hidePill() { calls.append(.hidePill) }
        func pillTranscribing() { calls.append(.pillTranscribing) }
        func pillLatched() { calls.append(.pillLatched) }
        func pillFailed() { calls.append(.pillFailed) }
        func pillProgress(percent: Int) { calls.append(.pillProgress(percent)) }

        func transcribe(_ samples: [Float], prompt: String?,
                        onProgress: @escaping @Sendable (Int) -> Void) async
            -> Result<(text: String, ms: Int), TranscriptionFailure> {
            calls.append(.transcribe(samples, prompt: prompt))
            progressReports.append(onProgress)
            if holdsTranscription {
                await withCheckedContinuation { pendingTranscription = $0 }
            }
            return answer
        }
        func applyReplacements(to text: String) -> String {
            calls.append(.applyReplacements(text))
            return replacements(text)
        }
        func addToHistory(_ text: String) { calls.append(.addToHistory(text)) }
        func insert(_ text: String) -> TextInjector.Outcome {
            calls.append(.insert(text))
            return insertOutcome
        }
        func waitBeforeSettling() async {
            calls.append(.waitBeforeSettling)
            if holdsFlash {
                await withCheckedContinuation { pendingFlashes.append($0) }
            }
        }

        /// Ends the wait that started `index`-th, counted from zero.
        func endWait(_ index: Int) {
            pendingFlashes[index]?.resume()
            pendingFlashes[index] = nil
        }

        /// Lets a held transcription answer, if one is held.
        func answerTranscription() {
            pendingTranscription?.resume()
            pendingTranscription = nil
        }
    }

    // MARK: - Helpers

    @MainActor
    private func make() -> (DictationCycle, FakeApp) {
        let app = FakeApp()
        let cycle = DictationCycle(surroundings: app)
        app.cycle = cycle
        return (cycle, app)
    }

    /// Calls `handle` and writes down the moment it returned.
    @MainActor
    @discardableResult
    private func send(_ event: HotkeyMonitor.Event, to cycle: DictationCycle, _ app: FakeApp) -> Bool {
        let answer = cycle.handle(event)
        app.calls.append(.returned(answer))
        return answer
    }

    /// A bound on turns, never on time.
    @MainActor
    private func turns(until condition: () -> Bool) async {
        var turns = 0
        while !condition() && turns < 10_000 {
            await Task.yield()
            turns += 1
        }
    }

    /// Enough turns for whatever the cycle left queued to run, so a call that
    /// should not come has had its chance to.
    @MainActor
    private func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// What every key press does before the decision, in this order.
    private func readsBeforeDeciding(_ microphone: MicrophoneAccess, _ accessibility: Bool) -> [Call] {
        [.readMicrophone, .readAccessibility, .logPermissions(microphone, accessibility),
         .watchPermissions, .readRequestPending, .readModel]
    }

    /// A release whose transcription the test holds, with the list cleared
    /// afterwards: the cycle is transcribing from here on.
    @MainActor
    private func holdATranscription(_ cycle: DictationCycle, _ app: FakeApp) async throws {
        app.recording = true
        app.holdsTranscription = true
        send(.released, to: cycle, app)
        await turns { app.pendingTranscription != nil }
        try #require(app.pendingTranscription != nil, "the transcription never started: \(app.calls)")
        app.calls = []
    }

    /// The calls of a release that records and transcribes, from the reads
    /// to the transcription, with `rest` after it.
    private func release(samples: [Float], prompt: String?, then rest: [Call]) -> [Call] {
        [.readRecording, .tone(.stopped), .stopRecording, .settleIcon(transcribing: false),
         .pillTranscribing, .readSamples,
         .log("recorded: \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / 16_000)) s)"),
         .returned(true),
         .resumeMedia,
         .readPrompt, .transcribe(samples, prompt: prompt)] + rest
    }

    /// The calls of a recording the menu ends: the line with the reason, then
    /// the release's own order, with no answer to the monitor because no key
    /// asked, and `rest` after the transcription.
    private func endedByTheMenu(_ reason: String, samples: [Float], prompt: String?,
                                then rest: [Call]) -> [Call] {
        [.readRecording,
         .log("recording ended from the menu (\(reason)): transcribing it into the history, without pasting"),
         .tone(.stopped), .stopRecording, .settleIcon(transcribing: false),
         .pillTranscribing, .readSamples,
         .log("recorded: \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / 16_000)) s)"),
         .resumeMedia,
         .readPrompt, .transcribe(samples, prompt: prompt)] + rest
    }

    /// The last line of a text the menu's recording kept.
    private static let keptLine = "the text went to the history without pasting, because the menu ended the recording. Copy it from the menu, under \"Copy Last Transcription\"."

    /// A failure shown for two seconds, from the slash to the rest: the pill
    /// says it too, and both go back once the wait ends.
    private static let briefFailure: [Call] = [
        .draw(.blocked), .pillFailed, .waitBeforeSettling, .settleIcon(transcribing: false), .hidePill,
    ]

    /// One second of audio, counted in samples, never by a clock.
    private static let oneSecond = Int(AudioSpec.sampleRate)

    // MARK: - a. The key, by each answer of the decision

    @Test("a press with both permissions records, and only that answer returns true")
    @MainActor
    func pressStartsRecording() async {
        let (cycle, app) = make()
        #expect(send(.pressed, to: cycle, app))
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording, .readMediaPause, .tone(.started), .draw(.recording), .showPill,
            .returned(true),
        ], "\(app.calls)")
    }

    @Test("without Accessibility: slash and line, false, and only then the alert")
    @MainActor
    func pressWithoutAccessibility() async {
        let (cycle, app) = make()
        app.accessibility = false
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.accessibilityAlert) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, false) + [
            .draw(.blocked),
            .log("Accessibility not granted: recording blocked before capturing audio"),
            .returned(false),
            .accessibilityAlert,
        ], "\(app.calls)")
    }

    @Test("a microphone never answered: slash and line, false, and only then the new request")
    @MainActor
    func pressWithUnansweredMicrophone() async {
        let (cycle, app) = make()
        app.microphone = .notDetermined
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.askMicrophoneAgain) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.notDetermined, true) + [
            .draw(.blocked),
            .log("microphone not answered yet: recording did not start, asking again"),
            .returned(false),
            .askMicrophoneAgain,
        ], "\(app.calls)")
    }

    @Test("a microphone request in flight: slash and line, false, and only then the waiting alert")
    @MainActor
    func pressWithRequestInFlight() async {
        let (cycle, app) = make()
        app.microphone = .notDetermined
        app.requestPending = true
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.microphoneWaitingAlert) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.notDetermined, true) + [
            .draw(.blocked),
            .log("microphone request still open: recording did not start"),
            .returned(false),
            .microphoneWaitingAlert,
        ], "\(app.calls)")
    }

    @Test("a refused microphone: slash and line with its state, false, and only then its alert",
          arguments: [MicrophoneAccess.denied, .restricted])
    @MainActor
    func pressWithRefusedMicrophone(access: MicrophoneAccess) async {
        let (cycle, app) = make()
        app.microphone = access
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.microphoneAlert) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(access, true) + [
            .draw(.blocked),
            .log("microphone \(access.rawValue): recording blocked before capturing audio"),
            .returned(false),
            .microphoneAlert,
        ], "\(app.calls)")
    }

    @Test("a press during the transcription only says to wait, and returns false")
    @MainActor
    func pressDuringTranscription() async throws {
        let (cycle, app) = make()
        try await holdATranscription(cycle, app)
        #expect(!send(.pressed, to: cycle, app))
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .log("transcription in progress: wait for the result before recording again"),
            .returned(false),
        ], "\(app.calls)")
        app.answerTranscription()
    }

    /// Decided on 2026-12-21 (never-type-nucleo part 2b): without a model the
    /// key used to record, and the person only learned it had been for nothing
    /// once the transcription failed. The shape of a permission refusal: the
    /// slash, the line, `false` to the monitor, and the alert on the next
    /// turn, so the monitor resets its latch before AppKit's modal loop runs.
    /// The pill is left alone, as for a permission: the alert is on screen.
    @Test("a model that did not load: slash and line, false, and only then its alert, with the pill left alone")
    @MainActor
    func pressWithoutModel() async {
        let (cycle, app) = make()
        app.model = .notLoaded
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.modelAlert) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .draw(.blocked),
            .log("model not loaded: recording did not start"),
            .returned(false),
            .modelAlert,
        ], "\(app.calls)")
    }

    /// Still loading, the model may be there by the release; without Metal it
    /// is slow and works. Both record exactly as with a ready model.
    @Test("a model still loading or without Metal records as before",
          arguments: [ModelState.loading, .noMetal])
    @MainActor
    func pressWithModelLoadingOrOnTheCPU(model: ModelState) async {
        let (cycle, app) = make()
        app.model = model
        #expect(send(.pressed, to: cycle, app))
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording, .readMediaPause, .tone(.started), .draw(.recording), .showPill,
            .returned(true),
        ], "\(model): \(app.calls)")
    }

    /// A permission missing comes first: its alert has a way out that works
    /// now, and the model's would say to reopen, which fixes no permission.
    @Test("without a model and without Accessibility, the Accessibility alert alone")
    @MainActor
    func pressWithoutModelNorAccessibility() async {
        let (cycle, app) = make()
        app.model = .notLoaded
        app.accessibility = false
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.accessibilityAlert) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, false) + [
            .draw(.blocked),
            .log("Accessibility not granted: recording blocked before capturing audio"),
            .returned(false),
            .accessibilityAlert,
        ], "\(app.calls)")
    }

    /// A key refused for the model is not a new dictation, so a failure on
    /// show stays on show, the same as for a permission refusal (sabotage
    /// C12 of the part 2 audit).
    @Test("a press refused for the model leaves a failure on show where it is")
    @MainActor
    func pressWithoutModelKeepsTheFailure() async throws {
        let (cycle, app) = make()
        app.recording = true
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        try #require(cycle.showsFailure, "\(app.calls)")

        app.calls = []
        app.model = .notLoaded
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.modelAlert) }
        await drain()
        #expect(cycle.showsFailure, "a refused press is not a new dictation")
        #expect(!app.calls.contains(.hidePill) && !app.calls.contains(.showPill), "\(app.calls)")
    }

    // MARK: - b. A recorder that does not open

    @Test("a recorder that does not open: slash, the pill failed, the error, false, and no tone or pause")
    @MainActor
    func recorderDoesNotOpen() async {
        let (cycle, app) = make()
        app.startError = OpenFailed()
        app.pauseEnabled = true
        #expect(!send(.pressed, to: cycle, app))
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording,
            .draw(.blocked), .pillFailed,
            .log("failed to start recording: the input device is gone"),
            .returned(false),
        ], "\(app.calls)")
        #expect(cycle.showsFailure, "the failure stays until a dictation records")
    }

    @Test("the failure of a recorder that did not open stays until a press records")
    @MainActor
    func recorderFailureStaysUntilARecording() async {
        let (cycle, app) = make()
        app.startError = OpenFailed()
        send(.pressed, to: cycle, app)
        await drain()
        // A press refused by a permission is not a dictation that records.
        app.startError = nil
        app.accessibility = false
        send(.pressed, to: cycle, app)
        await drain()
        #expect(cycle.showsFailure, "a refused press put the failure away")
        app.accessibility = true
        app.calls = []
        #expect(send(.pressed, to: cycle, app))
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording, .readMediaPause, .tone(.started), .draw(.recording), .showPill,
            .returned(true),
        ], "\(app.calls)")
        #expect(!cycle.showsFailure, "the press that records ends the failure")
    }

    // MARK: - c. The media pause

    @Test("with the preference on, the pause comes after the recorder opens, with its line",
          arguments: [
            (MediaPause.Start.nothingPlaying, nil),
            (.paused([101]), "media: paused (1 app playing)"),
            (.paused([101, 102]), "media: paused (2 apps playing)"),
            (.keptPaused, "media: still paused from the previous recording"),
            (.commandFailed, "media: PAUSE FAILED: MediaRemote refused the command or is missing"),
          ] as [(MediaPause.Start, String?)])
    @MainActor
    func mediaPausedAfterOpening(start: MediaPause.Start, line: String?) async {
        let (cycle, app) = make()
        app.pauseEnabled = true
        app.pauseAnswer = start
        #expect(send(.pressed, to: cycle, app))
        await drain()
        let logged: [Call] = line.map { [.log($0)] } ?? []
        let opened: [Call] = [.startRecording, .readMediaPause, .pauseMedia]
        let started: [Call] = [.tone(.started), .draw(.recording), .showPill, .returned(true)]
        let expected: [Call] = readsBeforeDeciding(.authorized, true) + opened + logged + started
        #expect(app.calls == expected, "\(app.calls)")
    }

    @Test("the end of the pause logs each answer, after the discard and with the preference off",
          arguments: [
            (MediaPause.End.nothingToResume, nil),
            (.superseded, nil),
            (.resumed, "media: resumed"),
            (.stillPlaying([101]), "media: 1 app kept playing through the pause; not sending play"),
            (.stillPlaying([101, 102]), "media: 2 apps kept playing through the pause; not sending play"),
            (.commandFailed, "media: PLAY FAILED: MediaRemote refused the command"),
          ] as [(MediaPause.End, String?)])
    @MainActor
    func mediaResumedWithItsLine(end: MediaPause.End, line: String?) async {
        let (cycle, app) = make()
        app.recording = true
        app.resumeAnswer = end
        #expect(send(.cancelled, to: cycle, app))
        await drain()
        let logged: [Call] = line.map { [.log($0)] } ?? []
        #expect(app.calls == [
            .tone(.discarded), .cancelRecording, .hidePill,
            .settleIcon(transcribing: false), .log("cancelled: regular key pressed during the hold"),
            .returned(true),
            .resumeMedia,
        ] + logged, "\(app.calls)")
    }

    // MARK: - d. The release

    @Test("a release with nothing recording does nothing and returns false")
    @MainActor
    func releaseWithoutRecording() async {
        let (cycle, app) = make()
        #expect(!send(.released, to: cycle, app))
        await drain()
        #expect(app.calls == [.readRecording, .returned(false)], "\(app.calls)")
    }

    @Test("a release in today's order: tone, stop, media, icon, pill working, then the transcription")
    @MainActor
    func releaseInOrder() async {
        let (cycle, app) = make()
        app.recording = true
        #expect(send(.released, to: cycle, app))
        await turns { app.calls.contains(.insert("sample text")) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ]), "\(app.calls)")
    }

    @Test("a recorder that gives no recording back: slash, the pill failed, its line, and nothing transcribed")
    @MainActor
    func releaseWithoutAudio() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = RecordingEnd(file: .none, errored: true, samples: 0)
        app.keptLines[.pending] = "the audio could not be kept: this dictation had no recording file"
        #expect(!send(.released, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .readRecording, .tone(.stopped), .stopRecording, .settleIcon(transcribing: false),
            .draw(.blocked), .pillFailed, .keep(.none, .pending),
            .log("the recorder gave no recording back: nothing to transcribe, and its error follows; "
                 + "the audio could not be kept: this dictation had no recording file"),
            .returned(false), .resumeMedia,
        ], "\(app.calls)")
        #expect(!cycle.isTranscribing)
        #expect(cycle.showsFailure, "the failure stays until a dictation records")
    }

    // MARK: - d2. Memory before the disk (never-type-nucleo part 3)

    /// `stop()` used to give nothing back when the file failed, and the
    /// dictation was dropped with every sample in memory.
    @Test("a file that failed with samples in memory is transcribed and delivered, and its audio kept as last.wav")
    @MainActor
    func fileFailedButSamplesKept() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = RecordingEnd(file: .incomplete, errored: true, samples: 24_000)
        #expect(send(.released, to: cycle, app))
        await turns { app.calls.contains(.keep(.incomplete, .last)) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.incomplete, .last),
        ]), "\(app.calls)")
        #expect(!cycle.showsFailure, "the text came out: what the file did is in the log")
    }

    /// The recorder's own word that something went wrong counts at the
    /// release, before any `recorderFailed` arrives.
    @Test("an error the recorder reports at the release makes a short empty text a failure")
    @MainActor
    func erroredEndMakesShortEmptyAFailure() async {
        let (cycle, app) = make()
        app.recording = true
        app.samples = [Float](repeating: 0, count: 8_000)
        app.stopEnd = RecordingEnd(file: .none, errored: true, samples: 8_000)
        app.answer = .success(("", 95))
        send(.released, to: cycle, app)
        await turns { app.calls.last == .hidePill && app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.none, .last),
        ] + Self.briefFailure), "\(app.calls)")
    }

    @Test("a recorder that answers nothing at all fails like one with no sample, and keeps nothing")
    @MainActor
    func stopAnswersNothing() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = nil
        #expect(!send(.released, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .readRecording, .tone(.stopped), .stopRecording, .settleIcon(transcribing: false),
            .draw(.blocked), .pillFailed,
            .log("the recorder gave no recording back: nothing to transcribe, and its error follows"),
            .returned(false), .resumeMedia,
        ], "\(app.calls)")
        #expect(cycle.showsFailure)
    }

    /// With samples and no error, an empty end is a tap: it is transcribed as before.
    @Test("no sample and no error is transcribed as before, not a recorder failure")
    @MainActor
    func noSampleNoError() async {
        let (cycle, app) = make()
        app.recording = true
        app.samples = []
        app.stopEnd = RecordingEnd(file: .complete, errored: false, samples: 0)
        app.answer = .success(("", 3))
        #expect(send(.released, to: cycle, app))
        await turns { app.calls.contains(.keep(.complete, .last)) }
        await drain()
        #expect(app.calls == release(samples: [], prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 3 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ]), "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("a failed transcription with no file says the audio could not be kept, in the failure's line")
    @MainActor
    func failureWithoutFile() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = RecordingEnd(file: .none, errored: true, samples: 24_000)
        app.keptLines[.pending] = "the audio could not be kept: this dictation had no recording file"
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .keep(.none, .pending),
            .log("TRANSCRIPTION FAILED: whisper returned -3; the audio could not be kept: this dictation had no recording file"),
            .draw(.blocked), .pillFailed,
        ]), "\(app.calls)")
    }

    @Test("an incomplete file that fails to transcribe goes to pending/, and the line says incomplete")
    @MainActor
    func failureWithIncompleteFile() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = RecordingEnd(file: .incomplete, errored: true, samples: 24_000)
        app.keptLines[.pending] = "audio kept as pending/20261221-211305.wav, incomplete: the file failed during the recording"
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .keep(.incomplete, .pending),
            .log("TRANSCRIPTION FAILED: whisper returned -3; audio kept as pending/20261221-211305.wav, incomplete: the file failed during the recording"),
            .draw(.blocked), .pillFailed,
        ]), "\(app.calls)")
    }

    /// A rename that fails is a line in the log, and nothing the person sees
    /// changes: the text came out.
    @Test("a rename to last.wav that fails is only a line, after the delivery")
    @MainActor
    func lastRenameFailsQuietly() async {
        let (cycle, app) = make()
        app.recording = true
        app.keptLines[.last] = "could not rename recording.wav to last.wav (NSPOSIXErrorDomain 13): it stays as recording.wav, and the next dictation moves it to pending/"
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.keep(.complete, .last)) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
            .log("could not rename recording.wav to last.wav (NSPOSIXErrorDomain 13): it stays as recording.wav, and the next dictation moves it to pending/"),
        ]), "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    // MARK: - e. Success

    @Test("success ends the session, applies the replacements, logs time and size, and only then delivers")
    @MainActor
    func successDelivers() async {
        let (cycle, app) = make()
        app.recording = true
        app.prompt = nil
        app.replacements = { _ in "Sample text, fixed" }
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.insert("Sample text, fixed")) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: nil, then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars, 18 after replacements"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("Sample text, fixed"), .insert("Sample text, fixed"), .keep(.complete, .last),
        ]), "\(app.calls)")
        let lines = app.calls.compactMap { call -> String? in
            if case .log(let line) = call { return line } else { return nil }
        }
        #expect(!lines.contains { $0.contains("sample text") || $0.contains("Sample text") },
                "the text reached the log: \(lines)")
        #expect(!cycle.isTranscribing)
    }

    // MARK: - f. Empty text

    @Test("an empty transcription under a second writes only its line: no history, no insertion, no failure",
          arguments: [1, 8_000, 15_999])
    @MainActor
    func emptyTextIsNotDelivered(samples: Int) async {
        let (cycle, app) = make()
        app.recording = true
        app.samples = [Float](repeating: 0, count: samples)
        app.answer = .success(("", 95))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.log("empty transcription — nothing to insert")) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ]), "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("an empty transcription of a second or more is a failure for two seconds, counted in samples",
          arguments: [16_000, 24_000])
    @MainActor
    func emptyTextOfASecondFails(samples: Int) async {
        let (cycle, app) = make()
        app.recording = true
        app.samples = [Float](repeating: 0, count: samples)
        app.answer = .success(("", 95))
        send(.released, to: cycle, app)
        await turns { app.calls.last == .hidePill && app.calls.contains(.pillFailed) }
        await drain()
        #expect(samples >= Self.oneSecond)
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ] + Self.briefFailure), "\(app.calls)")
        #expect(!cycle.showsFailure, "two seconds and the failure is over")
    }

    @Test("an empty transcription after a recorder error is a failure for two seconds, however short")
    @MainActor
    func emptyTextAfterRecorderErrorFails() async {
        let (cycle, app) = make()
        app.samples = [Float](repeating: 0, count: 8_000)
        app.answer = .success(("", 95))
        send(.pressed, to: cycle, app)
        cycle.recorderFailed("audio tap failed: the converter refused the buffer")
        app.calls = []
        send(.released, to: cycle, app)
        await turns { app.calls.last == .hidePill && app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ] + Self.briefFailure), "\(app.calls)")

        // The error belongs to that dictation: the next short one is at rest.
        app.calls = []
        send(.pressed, to: cycle, app)
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.log("empty transcription — nothing to insert")) }
        await drain()
        #expect(!app.calls.contains(.pillFailed), "\(app.calls)")
    }

    /// Finding 1 of the part 2 audit: the error of a block that `stop()` still
    /// drains reaches the cycle through a `Task`, after the release returned.
    /// The release used to copy the flag, so a short dictation that came back
    /// empty ended at rest, against the table. No dictation starts during a
    /// transcription, so the flag read at the delivery is this dictation's.
    @Test("a recorder error that arrives after the release still makes a short empty text a failure")
    @MainActor
    func recorderErrorAfterTheReleaseCounts() async throws {
        let (cycle, app) = make()
        app.samples = [Float](repeating: 0, count: 8_000)
        app.answer = .success(("", 95))
        send(.pressed, to: cycle, app)
        try await holdATranscription(cycle, app)
        cycle.recorderFailed("could not write audio: the disk is full")
        app.answerTranscription()
        await turns { app.calls.last == .hidePill && app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == [
            .draw(.blocked),
            .log("could not write audio: the disk is full"),
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ] + Self.briefFailure, "\(app.calls)")
    }

    // MARK: - g. The four insertion outcomes

    /// `TextInjector.Outcome` is not `Sendable`, and a test argument has to
    /// be: each case stands for one outcome, with the line it writes today.
    enum Insertion: CaseIterable, Sendable {
        case inserted, secureInput, noEditableField, failed

        var outcome: TextInjector.Outcome {
            switch self {
            case .inserted: return .inserted
            case .secureInput: return .blockedBySecureInput
            case .noEditableField: return .noEditableField("AXButton")
            case .failed: return .failed("could not send ⌘V")
            }
        }

        var line: String? {
            switch self {
            case .inserted: return nil
            case .secureInput: return "secure input is on for this session — did not paste. Some process turned it on (a password field in focus is the common case, but some apps leave it on). The text is on the clipboard and in the menu, under \"Copy Last Transcription\"."
            case .noEditableField: return "the focused element takes no text (AXButton). Did not paste, so the ⌘V would not become a shortcut in the app in front. The text is on the clipboard and in the menu, under \"Copy Last Transcription\". To turn this check off: defaults write com.nevertype.app checkFocusBeforePaste -bool false"
            case .failed: return "could not insert: could not send ⌘V. The text is in the menu."
            }
        }
    }

    @Test("each insertion outcome: history first, then the insertion, its line, the failure on icon and pill, and rest after the wait",
          arguments: Insertion.allCases)
    @MainActor
    func insertionOutcomes(insertion: Insertion) async {
        let line = insertion.line
        let (cycle, app) = make()
        app.recording = true
        app.insertOutcome = insertion.outcome
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.insert("sample text")) }
        await drain()
        let failure: [Call] = line.map { [.log($0)] + Self.briefFailure } ?? []
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ] + failure), "\(app.calls)")
    }

    /// A failed insertion, held at its wait: the list has just cleared.
    @MainActor
    private func holdAFailedInsertion(_ cycle: DictationCycle, _ app: FakeApp) async throws {
        app.recording = true
        app.insertOutcome = .failed("could not send ⌘V")
        app.holdsFlash = true
        let waits = app.pendingFlashes.count
        send(.released, to: cycle, app)
        await turns { app.pendingFlashes.count > waits }
        try #require(app.pendingFlashes.count > waits, "the wait never started: \(app.calls)")
        await drain()
        app.insertOutcome = .inserted
        app.calls = []
    }

    @Test("the failure of an insertion stays on icon and pill until the wait ends, through any redraw")
    @MainActor
    func slashStaysForTheWait() async throws {
        let (cycle, app) = make()
        app.recording = true
        app.insertOutcome = .failed("could not send ⌘V")
        app.holdsFlash = true
        send(.released, to: cycle, app)
        await turns { !app.pendingFlashes.isEmpty }
        try #require(app.pendingFlashes.count == 1, "the wait never started: \(app.calls)")
        await drain()
        #expect(Array(app.calls.suffix(3)) == [.draw(.blocked), .pillFailed, .waitBeforeSettling],
                "something came before the wait ended: \(app.calls)")
        #expect(cycle.showsFailure, "a redraw inside the two seconds would clear the slash")
        app.endWait(0)
        await turns { app.calls.last == .hidePill }
        await drain()
        #expect(Array(app.calls.suffix(5)) == Self.briefFailure, "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("a flash from the menu keeps the slash through the wait, then redraws by the rule, and leaves the pill alone")
    @MainActor
    func flashIdleFromTheMenu() async throws {
        let (cycle, app) = make()
        app.holdsFlash = true
        cycle.flashIdle()
        #expect(app.calls.isEmpty, "the wait is not awaited by the caller: \(app.calls)")
        #expect(cycle.showsFailure, "the slash the menu drew has to survive a redraw in the two seconds")
        await turns { !app.pendingFlashes.isEmpty }
        try #require(app.pendingFlashes.count == 1)
        app.endWait(0)
        await turns { app.calls.last != .waitBeforeSettling }
        await drain()
        #expect(app.calls == [.waitBeforeSettling, .settleIcon(transcribing: false)], "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("an old warning's end does not put a new dictation to rest")
    @MainActor
    func oldWarningSparesANewDictation() async throws {
        let (cycle, app) = make()
        try await holdAFailedInsertion(cycle, app)
        #expect(send(.pressed, to: cycle, app))
        app.calls = []
        app.endWait(0)
        await drain()
        #expect(app.calls.isEmpty, "the old wait touched the recording: \(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("an old warning's end does not cut a newer warning short, and each ends its own")
    @MainActor
    func oldWarningSparesANewerOne() async throws {
        let (cycle, app) = make()
        try await holdAFailedInsertion(cycle, app)
        // The menu refuses something inside the window: the slash is its now.
        cycle.flashIdle()
        await turns { app.pendingFlashes.count == 2 }
        try #require(app.pendingFlashes.count == 2)
        app.calls = []
        app.endWait(0)
        await turns { !app.calls.isEmpty }
        await drain()
        #expect(app.calls == [.hidePill], "the first wait ends only the pill it lit: \(app.calls)")
        #expect(cycle.showsFailure, "the menu's slash went with the older wait")
        app.calls = []
        app.endWait(1)
        await turns { !app.calls.isEmpty }
        await drain()
        #expect(app.calls == [.settleIcon(transcribing: false)], "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("a second failed insertion inside the window lasts its own two seconds")
    @MainActor
    func secondInsertionFailureLastsItsWindow() async throws {
        let (cycle, app) = make()
        try await holdAFailedInsertion(cycle, app)
        send(.pressed, to: cycle, app)
        try await holdAFailedInsertion(cycle, app)
        try #require(app.pendingFlashes.count == 2)
        app.endWait(0)
        await drain()
        #expect(app.calls.isEmpty, "the first wait put the second failure away: \(app.calls)")
        app.endWait(1)
        await turns { app.calls.last == .hidePill }
        await drain()
        #expect(app.calls == [.settleIcon(transcribing: false), .hidePill], "\(app.calls)")
    }

    @Test("an old warning's end does not erase a failure that stays")
    @MainActor
    func oldWarningSparesAStandingFailure() async throws {
        let (cycle, app) = make()
        app.holdsFlash = true
        send(.pressed, to: cycle, app)
        // The update check refused mid-recording, then the transcription failed.
        cycle.flashIdle()
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await turns { !app.pendingFlashes.isEmpty }
        try #require(app.pendingFlashes.count == 1)
        app.calls = []
        app.endWait(0)
        await drain()
        #expect(app.calls.isEmpty, "the menu's wait put the failure away: \(app.calls)")
        #expect(cycle.showsFailure)
    }

    @Test("a recorder that does not open inside the window keeps its failure past the old wait")
    @MainActor
    func oldWarningSparesARecorderThatDidNotOpen() async throws {
        let (cycle, app) = make()
        try await holdAFailedInsertion(cycle, app)
        app.startError = OpenFailed()
        send(.pressed, to: cycle, app)
        app.calls = []
        app.endWait(0)
        await drain()
        #expect(app.calls.isEmpty, "the old wait took the pill or the slash away: \(app.calls)")
        #expect(cycle.showsFailure)
    }

    // MARK: - h. Transcription failure

    @Test("a failed transcription: its line, the slash and the pill failed, until a dictation records")
    @MainActor
    func transcriptionFailure() async {
        let (cycle, app) = make()
        app.recording = true
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .keep(.complete, .pending),
            .log("TRANSCRIPTION FAILED: whisper returned -3; audio kept as pending/20261221-211305.wav"),
            .draw(.blocked), .pillFailed,
        ]), "\(app.calls)")
        #expect(!cycle.isTranscribing, "a failure has to end the session")
        #expect(cycle.showsFailure, "a redraw at rest has to keep the slash")

        // A menu flash ending inside it redraws, and the rule keeps the slash.
        app.calls = []
        cycle.flashIdle()
        await turns { app.calls.count == 2 }
        await drain()
        #expect(app.calls == [.waitBeforeSettling, .settleIcon(transcribing: false, failing: true)],
                "\(app.calls)")

        app.answer = .success(("sample text", 120))
        #expect(send(.pressed, to: cycle, app))
        #expect(!cycle.showsFailure, "the next recording ends the failure")
    }

    // MARK: - i. Latch and cancel

    @Test("the latch: tone, pill locked, the line naming the key, and true")
    @MainActor
    func latch() async {
        let (cycle, app) = make()
        app.recording = true
        #expect(send(.latched, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .tone(.latched), .pillLatched, .readTriggerLabel,
            .log("hands-free locked. Tap Right ⌘ to transcribe, Esc to discard."),
            .returned(true),
        ], "\(app.calls)")
    }

    @Test("a cancel: tone, recorder cancelled, media, pill, icon, line, and true")
    @MainActor
    func cancel() async {
        let (cycle, app) = make()
        app.recording = true
        app.resumeAnswer = .resumed
        #expect(send(.cancelled, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .tone(.discarded), .cancelRecording, .hidePill, .settleIcon(transcribing: false),
            .log("cancelled: regular key pressed during the hold"),
            .returned(true),
            .resumeMedia, .log("media: resumed"),
        ], "\(app.calls)")
    }

    @Test("a cancel in hands-free names Esc, the one key that cancels a locked recording")
    @MainActor
    func cancelWhileLatched() async {
        let (cycle, app) = make()
        app.recording = true
        send(.latched, to: cycle, app)
        app.calls = []
        #expect(send(.cancelled, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .tone(.discarded), .cancelRecording, .hidePill, .settleIcon(transcribing: false),
            .log("cancelled: Esc pressed in hands-free"),
            .returned(true),
            .resumeMedia,
        ], "\(app.calls)")
        #expect(!app.calls.contains(where: { if case .addToHistory = $0 { return true } else { return false } }))
    }

    @Test("the lock belongs to its recording: the next hold, cancelled, names the regular key again")
    @MainActor
    func latchEndsWithItsRecording() async {
        let (cycle, app) = make()
        send(.pressed, to: cycle, app)
        send(.latched, to: cycle, app)
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.insert("sample text")) }
        send(.pressed, to: cycle, app)
        app.calls = []
        send(.cancelled, to: cycle, app)
        await drain()
        #expect(app.calls.contains(.log("cancelled: regular key pressed during the hold")), "\(app.calls)")
    }

    // MARK: - j. A recording the menu ends

    /// The four reasons the app gives, one per menu path.
    static let menuReasons = [
        "the trigger key changed while recording",
        "the hands-free key changed while its own gesture was in flight",
        "a trigger is being chosen",
        "hands-free switched with a recording running",
    ]

    @Test("the menu with nothing recording does nothing")
    @MainActor
    func menuWithoutRecording() async {
        let (cycle, app) = make()
        cycle.keepOrphanRecording("hands-free switched with a recording running")
        await drain()
        #expect(app.calls == [.readRecording], "\(app.calls)")
    }

    @Test("a recording the menu ends is transcribed into the history and never pasted",
          arguments: menuReasons)
    @MainActor
    func menuKeepsTheRecording(reason: String) async {
        let (cycle, app) = make()
        app.recording = true
        app.replacements = { _ in "Sample text, fixed" }
        cycle.keepOrphanRecording(reason)
        await turns { app.calls.contains(.log(Self.keptLine)) }
        await drain()
        #expect(app.calls == endedByTheMenu(reason, samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars, 18 after replacements"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("Sample text, fixed"),
            .keep(.complete, .last),
            .log(Self.keptLine),
        ]), "\(app.calls)")
        #expect(!cycle.isTranscribing)
        #expect(!cycle.showsFailure)
    }

    @Test("the menu's change does not wait for the transcription: the recording is over when the call returns")
    @MainActor
    func menuEndsAtOnce() async throws {
        let (cycle, app) = make()
        app.recording = true
        app.holdsTranscription = true
        cycle.keepOrphanRecording("a trigger is being chosen")
        #expect(!app.recording, "the recorder is still open after the menu's call")
        #expect(cycle.isTranscribing)
        await turns { app.pendingTranscription != nil }
        try #require(app.pendingTranscription != nil)
        #expect(!app.calls.contains(.addToHistory("sample text")))
        app.answerTranscription()
        await turns { app.calls.contains(.log(Self.keptLine)) }
        #expect(app.calls.contains(.addToHistory("sample text")))
        #expect(!app.calls.contains(.insert("sample text")))
    }

    @Test("an empty text from the menu's recording: under a second at rest, a second or more a failure for two seconds")
    @MainActor
    func menuEmptyText() async {
        let (short, shortApp) = make()
        shortApp.recording = true
        shortApp.samples = [Float](repeating: 0, count: 15_999)
        shortApp.answer = .success(("", 95))
        short.keepOrphanRecording("a trigger is being chosen")
        await turns { shortApp.calls.contains(.log("empty transcription — nothing to insert")) }
        await drain()
        #expect(shortApp.calls == endedByTheMenu("a trigger is being chosen", samples: shortApp.samples,
                                                 prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ]), "\(shortApp.calls)")

        let (long, longApp) = make()
        longApp.recording = true
        longApp.samples = [Float](repeating: 0, count: Self.oneSecond)
        longApp.answer = .success(("", 95))
        long.keepOrphanRecording("a trigger is being chosen")
        await turns { longApp.calls.last == .hidePill && longApp.calls.contains(.pillFailed) }
        await drain()
        #expect(longApp.calls == endedByTheMenu("a trigger is being chosen", samples: longApp.samples,
                                                prompt: "NeverType, whisper", then: [
            .applyReplacements(""),
            .log("transcribed in 95 ms: 0 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .log("empty transcription — nothing to insert"),
            .keep(.complete, .last),
        ] + Self.briefFailure), "\(longApp.calls)")
    }

    @Test("a failed transcription from the menu's recording fails the same way, and keeps nothing")
    @MainActor
    func menuTranscriptionFailure() async {
        let (cycle, app) = make()
        app.recording = true
        app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
        cycle.keepOrphanRecording("hands-free switched with a recording running")
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        #expect(app.calls == endedByTheMenu("hands-free switched with a recording running",
                                            samples: app.samples, prompt: "NeverType, whisper", then: [
            .keep(.complete, .pending),
            .log("TRANSCRIPTION FAILED: whisper returned -3; audio kept as pending/20261221-211305.wav"),
            .draw(.blocked), .pillFailed,
        ]), "\(app.calls)")
        #expect(cycle.showsFailure)
    }

    @Test("a recorder that gives nothing back to the menu fails the same way")
    @MainActor
    func menuWithoutAudio() async {
        let (cycle, app) = make()
        app.recording = true
        app.stopEnd = RecordingEnd(file: .none, errored: true, samples: 0)
        app.keptLines[.pending] = "the audio could not be kept: this dictation had no recording file"
        cycle.keepOrphanRecording("the trigger key changed while recording")
        await drain()
        #expect(app.calls == [
            .readRecording,
            .log("recording ended from the menu (the trigger key changed while recording): transcribing it into the history, without pasting"),
            .tone(.stopped), .stopRecording, .settleIcon(transcribing: false),
            .draw(.blocked), .pillFailed, .keep(.none, .pending),
            .log("the recorder gave no recording back: nothing to transcribe, and its error follows; "
                 + "the audio could not be kept: this dictation had no recording file"),
            .resumeMedia,
        ], "\(app.calls)")
        #expect(cycle.showsFailure)
    }

    // MARK: - k. One session at a time

    @Test("progress of the session running reaches the pill")
    @MainActor
    func progressReachesThePill() async throws {
        let (cycle, app) = make()
        try await holdATranscription(cycle, app)
        try #require(app.progressReports.count == 1)
        app.progressReports[0](40)
        await turns { app.calls.contains(.pillProgress(40)) }
        #expect(app.calls == [.pillProgress(40)], "\(app.calls)")
        #expect(cycle.isTranscribing)
        app.answerTranscription()
        await turns { app.calls.contains(.insert("sample text")) }
        #expect(!cycle.isTranscribing)
    }

    @Test("progress of an older session reaches neither the pill nor the session running")
    @MainActor
    func staleProgressIsDropped() async throws {
        let (cycle, app) = make()
        app.recording = true
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.insert("sample text")) }
        try #require(app.progressReports.count == 1)

        try await holdATranscription(cycle, app)
        try #require(app.progressReports.count == 2)
        // Late progress from the first session, then the second's own.
        app.progressReports[0](70)
        app.progressReports[1](30)
        await turns { app.calls.contains(.pillProgress(30)) }
        await drain()
        #expect(app.calls == [.pillProgress(30)], "\(app.calls)")

        app.answerTranscription()
        await turns { app.calls.contains(.insert("sample text")) }
        app.calls = []
        // And once the second has finished, its own progress is old too.
        app.progressReports[1](90)
        await drain()
        #expect(app.calls.isEmpty, "\(app.calls)")
    }

    @Test("a release during the transcription does not start a second one")
    @MainActor
    func releaseDuringTranscription() async throws {
        let (cycle, app) = make()
        try await holdATranscription(cycle, app)
        app.recording = true
        #expect(!send(.released, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .readRecording, .tone(.stopped), .stopRecording, .settleIcon(transcribing: true),
            .pillTranscribing, .readSamples, .returned(false), .resumeMedia,
        ], "\(app.calls)")
        app.calls = []
        app.answerTranscription()
        await turns { app.calls.contains(.insert("sample text")) }
        await drain()
        #expect(app.calls == [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ], "the first result is delivered once: \(app.calls)")
    }

    // MARK: - l. The recorder failing mid-recording

    @Test("a recorder error: slash and its line, the pill still recording, and the recording goes on to the release")
    @MainActor
    func recorderErrorMidRecording() async {
        let (cycle, app) = make()
        send(.pressed, to: cycle, app)
        app.calls = []
        cycle.recorderFailed("audio tap failed: the converter refused the buffer")
        // The microphone is still open, so the pill keeps saying so: before,
        // it went back to rest here with the capture still running.
        #expect(app.calls == [
            .draw(.blocked), .log("audio tap failed: the converter refused the buffer"),
        ], "\(app.calls)")
        #expect(!cycle.showsFailure, "the slash lasts to the release, and the release redraws by the rule")
        #expect(app.recording, "the error does not stop the recording")
        app.calls = []
        #expect(send(.released, to: cycle, app))
        await turns { app.calls.contains(.insert("sample text")) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ]), "\(app.calls)")
    }
}
