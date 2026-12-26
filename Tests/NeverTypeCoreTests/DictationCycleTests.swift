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
        case microphoneUsers
        case microphoneStuckAlert([String])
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
        /// The four passages of "Transcribe Again", by the file's name.
        case pendingQueue
        case loadPending(String)
        case pendingExists(String)
        case promote(String)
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
        var microphoneUsers: [String] = []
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

        /// "Transcribe Again" reads and moves real files: a `KeptAudio` on a
        /// temporary folder of the test's own.
        var kept: KeptAudio?
        /// Each transcription by the order it was asked, from zero: the ones
        /// in `heldTranscriptions` wait for `answerTranscription(_:)`, and
        /// `answers` overrides `answer` for one of them. A dictation and a
        /// file of the queue can be held at once.
        var transcriptionsAsked = 0
        var heldTranscriptions: Set<Int> = []
        var heldContinuations: [Int: CheckedContinuation<Void, Never>] = [:]
        var answers: [Int: Result<(text: String, ms: Int), TranscriptionFailure>] = [:]
        /// On, the read of a file of the queue waits for `endLoad()`.
        var holdsLoad = false
        var heldLoad: CheckedContinuation<Void, Never>?
        /// The pill's ring as the overlay keeps it: back to zero when the pill
        /// enters "transcribing", forward with each progress. Counting the
        /// calls let a ring stuck full from the second file on pass.
        var ring = TranscriptionProgress()
        /// What `addToHistory` answers: whether the history reached the disk.
        var historyReachesDisk = true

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
        func appsUsingTheMicrophone() async -> [String] {
            calls.append(.microphoneUsers)
            return microphoneUsers
        }
        func presentMicrophoneStuckAlert(apps: [String]) { calls.append(.microphoneStuckAlert(apps)) }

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
        func pillTranscribing() {
            calls.append(.pillTranscribing)
            ring.reset()
        }
        func pillLatched() { calls.append(.pillLatched) }
        func pillFailed() { calls.append(.pillFailed) }
        func pillProgress(percent: Int) {
            calls.append(.pillProgress(percent))
            ring.advance(percent: percent)
        }

        func transcribe(_ samples: [Float], prompt: String?,
                        onProgress: @escaping @Sendable (Int) -> Void) async
            -> Result<(text: String, ms: Int), TranscriptionFailure> {
            calls.append(.transcribe(samples, prompt: prompt))
            progressReports.append(onProgress)
            let index = transcriptionsAsked
            transcriptionsAsked += 1
            if holdsTranscription {
                await withCheckedContinuation { pendingTranscription = $0 }
            } else if heldTranscriptions.contains(index) {
                await withCheckedContinuation { heldContinuations[index] = $0 }
            }
            return answers[index] ?? answer
        }
        func applyReplacements(to text: String) -> String {
            calls.append(.applyReplacements(text))
            return replacements(text)
        }
        func addToHistory(_ text: String) -> Bool {
            calls.append(.addToHistory(text))
            return historyReachesDisk
        }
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

        func pendingAudioOldestFirst() -> [URL] {
            calls.append(.pendingQueue)
            return kept?.pendingOldestFirst() ?? []
        }
        func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {
            calls.append(.loadPending(url.lastPathComponent))
            if holdsLoad {
                await withCheckedContinuation { heldLoad = $0 }
            }
            guard let kept else { return .failure(TranscriptionFailure(reason: "no folder in the fake")) }
            return await kept.samples(of: url)
        }
        func pendingAudioExists(_ url: URL) -> Bool {
            calls.append(.pendingExists(url.lastPathComponent))
            return FileManager.default.fileExists(atPath: url.path)
        }
        func promotePendingAudio(_ url: URL) -> String? {
            calls.append(.promote(url.lastPathComponent))
            return kept?.promote(url)
        }

        func endLoad() {
            heldLoad?.resume()
            heldLoad = nil
        }

        /// Lets the `index`-th transcription answer, once it is held.
        func answerTranscription(_ index: Int) {
            heldContinuations[index]?.resume()
            heldContinuations[index] = nil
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

    /// 2026-12-26: the slash alone sent the person to quit and reopen the app,
    /// with the microphone held by another one. The other errors of a recorder
    /// that does not open have no app to name (`recorderDoesNotOpen`).
    @Test("a microphone that does not answer: the same failure, and then the alert that names who holds it",
          arguments: [([String](), "no other app"), (["Zoom", "FaceTime"], "Zoom, FaceTime")])
    @MainActor
    func stuckMicrophoneIsExplained(apps: [String], logged: String) async {
        let (cycle, app) = make()
        app.startError = AudioError.microphoneNotAnswering
        app.microphoneUsers = apps
        #expect(!send(.pressed, to: cycle, app))
        await turns { app.calls.contains(.microphoneStuckAlert(apps)) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording,
            .draw(.blocked), .pillFailed,
            .log("failed to start recording: the microphone is not answering. Stop any other app that is using it, then try again"),
            .returned(false),
            .microphoneUsers, .log("microphone open in: \(logged)"), .microphoneStuckAlert(apps),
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

// MARK: - m. Transcribe Again (never-type-nucleo part 3b)

/// The audio that never became text, back from `pending/` by a click. Every
/// test runs on a temporary folder of its own, with real files, and compares
/// the whole list of calls.
extension DictationCycleTests {

    private struct PendingFile {
        let name: String
        let frames: Int
        /// After a fixed date: the order of the queue.
        let seconds: Double
    }

    private static let againBase = ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z")!

    /// A cycle and its app over a temporary folder with `files` in
    /// `pending/`, and the samples each file holds, read back by
    /// `AVAudioFile`, never by the code under test.
    @MainActor
    private func makeAgain(_ files: [PendingFile]) throws -> (DictationCycle, FakeApp, KeptAudio, [String: [Float]]) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-cycle-again-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = KeptAudio(folder: folder)
        var samples: [String: [Float]] = [:]
        for file in files {
            let url = kept.pendingFolder.appendingPathComponent(file.name)
            try TestWAV.write(to: url, frames: file.frames)
            try TestWAV.setModified(url, Self.againBase.addingTimeInterval(file.seconds))
            samples[file.name] = file.frames > 0 ? try TestWAV.samples(at: url) : []
        }
        let (cycle, app) = make()
        app.kept = kept
        return (cycle, app, kept, samples)
    }

    private func pendingNames(_ kept: KeptAudio) -> [String] {
        kept.pendingAudio().map(\.lastPathComponent)
    }

    /// What a click that starts the queue does before the first file.
    private func againStart(_ count: Int, failing: Bool = false) -> [Call] {
        [.readRecording, .readModel, .pendingQueue,
         .settleIcon(transcribing: false, failing: failing), .pillTranscribing,
         .log("transcribe again: \(count) audio file\(count == 1 ? "" : "s") in pending/, oldest first")]
    }

    /// One file read and handed to the model, with the vocabulary's prompt.
    /// A file after the first enters "transcribing" again, so the ring starts
    /// from zero; the first entered it with the click.
    private func againRead(_ name: String, _ samples: [Float], next: Bool = false) -> [Call] {
        (next ? [.pillTranscribing] : []) + [.loadPending(name),
         .log("transcribing again pending/\(name): \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / 16_000)) s)"),
         .readPrompt, .transcribe(samples, prompt: "NeverType, whisper")]
    }

    /// One file that became text: the replacements, the line, the check on
    /// disk, the history, and only then the passage to `last.wav`.
    private func againText(_ name: String, _ samples: [Float], said: String, corrected: String? = nil,
                           ms: Int = 120, next: Bool = false) -> [Call] {
        let text = corrected ?? said
        let line = "transcribed again in \(ms) ms: \(said.count) chars"
            + (text != said ? ", \(text.count) after replacements" : "")
        return againRead(name, samples, next: next) + [
            .applyReplacements(said), .log(line), .pendingExists(name), .addToHistory(text), .promote(name),
        ]
    }

    private func summary(text: Int, empty: Int = 0, failed: Int = 0, notTried: String = "") -> Call {
        .log("transcribe again: \(text) became text, \(empty) came back empty, \(failed) failed and stay in pending/" + notTried)
    }

    @MainActor
    private func untilTheQueueEnds(_ cycle: DictationCycle) async {
        await turns { !cycle.transcribingAgain }
        await drain()
    }

    // MARK: m1. The queue

    @Test("the queue goes oldest first by date, with the vocabulary, into the history only, and each audio becomes last.wav after its text")
    @MainActor
    func againInOrder() async throws {
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: "20261221-211305.wav", frames: 16_000, seconds: 30),
            PendingFile(name: "20261221-211305-2.wav", frames: 8_000, seconds: 10),
            PendingFile(name: "20261221-211309.wav", frames: 4_000, seconds: 20),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        let newest = try Data(contentsOf: kept.pendingFolder.appendingPathComponent("20261221-211305.wav"))
        app.answers = [0: .success(("first text", 120)), 1: .success(("second text", 120)), 2: .success(("third text", 120))]
        app.replacements = { $0.replacingOccurrences(of: "text", with: "words") }

        cycle.transcribeAgain()
        #expect(cycle.transcribingAgain)
        #expect(!cycle.isTranscribing, "the queue is not a dictation: the key, the icon rule and the update check do not see it")
        await untilTheQueueEnds(cycle)

        var expected: [Call] = againStart(3)
        expected += againText("20261221-211305-2.wav", samples["20261221-211305-2.wav"]!,
                              said: "first text", corrected: "first words")
        expected += againText("20261221-211309.wav", samples["20261221-211309.wav"]!,
                              said: "second text", corrected: "second words", next: true)
        expected += againText("20261221-211305.wav", samples["20261221-211305.wav"]!,
                              said: "third text", corrected: "third words", next: true)
        expected += [summary(text: 3), .hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == expected, "\(app.calls)")
        #expect(!app.calls.contains { if case .insert = $0 { return true }; return false }, "never pasted")
        #expect(pendingNames(kept).isEmpty)
        #expect(try Data(contentsOf: kept.lastURL) == newest, "the last one of the queue is last.wav")
        #expect(!cycle.transcribingAgain)
        #expect(!cycle.showsFailure)
    }

    /// Empty is not a failure to keep: the audio becomes `last.wav`, as a
    /// dictation's does, or the line would stay in the menu for good. From a
    /// second on, the two seconds of failure the dictation already shows.
    @Test("an empty text makes the audio last.wav with no history: under a second at rest, a second or more a failure for two seconds",
          arguments: [(8_000, false), (16_000, true)])
    @MainActor
    func againEmpty(frames: Int, fails: Bool) async throws {
        let name = "20261221-211305.wav"
        let (cycle, app, kept, samples) = try makeAgain([PendingFile(name: name, frames: frames, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.answer = .success(("", 80))

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        let end: [Call] = fails ? Self.briefFailure : [.hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == againStart(1) + againRead(name, samples[name]!) + [
            .applyReplacements(""), .log("transcribed again in 80 ms: 0 chars"), .pendingExists(name),
            .log("pending/\(name) came back empty: nothing for the history"), .promote(name),
            summary(text: 0, empty: 1),
        ] + end, "\(app.calls)")
        #expect(pendingNames(kept).isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.lastURL.path))
    }

    @Test("a file that fails again stays in pending/ with its line, the queue goes on, and the end shows the failure that stays")
    @MainActor
    func againFailsAgain() async throws {
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: "20261221-211305.wav", frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        let failing = try Data(contentsOf: kept.pendingFolder.appendingPathComponent("20261221-211305.wav"))
        app.answers = [0: .failure(TranscriptionFailure(reason: "whisper_full returned -6"))]

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        var expected: [Call] = againStart(2)
        expected += againRead("20261221-211305.wav", samples["20261221-211305.wav"]!)
        expected += [.log("TRANSCRIPTION FAILED again for pending/20261221-211305.wav: whisper_full returned -6; it stays in pending/")]
        expected += againText("20261221-211306.wav", samples["20261221-211306.wav"]!, said: "sample text", next: true)
        expected += [.pendingExists("20261221-211305.wav"), summary(text: 1, failed: 1), .draw(.blocked), .pillFailed]
        #expect(app.calls == expected, "\(app.calls)")
        #expect(pendingNames(kept) == ["20261221-211305.wav"])
        #expect(try Data(contentsOf: kept.pendingFolder.appendingPathComponent("20261221-211305.wav")) == failing)
        #expect(cycle.showsFailure, "it stays until a dictation records")
    }

    /// Finding L4 of part 3: a header cut by a power loss reaches `pending/`
    /// with no audio to read.
    @Test("a file that cannot be read is a failure of that file: it stays untouched, with its line, and the queue goes on")
    @MainActor
    func againUnreadable() async throws {
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: "20261221-211305.wav", frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211307.wav", frames: 4_000, seconds: 2),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        let cut = kept.pendingFolder.appendingPathComponent("20261221-211306.wav")
        try Data("RIFF".utf8).write(to: cut)
        try TestWAV.setModified(cut, Self.againBase.addingTimeInterval(1))
        app.answers = [0: .success(("one", 50)), 1: .success(("two", 50))]

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        var expected: [Call] = againStart(3)
        expected += againText("20261221-211305.wav", samples["20261221-211305.wav"]!, said: "one", ms: 50)
        // The line does not say the file stays: one deleted before the read
        // fails here too, and the summary counts what stays.
        expected += [.pillTranscribing, .loadPending("20261221-211306.wav"),
                     .log("transcribe again: pending/20261221-211306.wav could not be read (it is not a WAV file)")]
        expected += againText("20261221-211307.wav", samples["20261221-211307.wav"]!, said: "two", ms: 50, next: true)
        expected += [.pendingExists("20261221-211306.wav"), summary(text: 2, failed: 1), .draw(.blocked), .pillFailed]
        #expect(app.calls == expected, "\(app.calls)")
        #expect(pendingNames(kept) == ["20261221-211306.wav"])
        #expect(try Data(contentsOf: cut) == Data("RIFF".utf8))
    }

    // MARK: m2. The click

    @Test("a click during a recording or a dictation's transcription is refused with its line, and touches nothing")
    @MainActor
    func againRefusedDuringADictation() async throws {
        let (cycle, app, kept, _) = try makeAgain([PendingFile(name: "20261221-211305.wav", frames: 1_600, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.recording = true
        cycle.transcribeAgain()
        await drain()
        #expect(app.calls == [.readRecording, .log("transcribe again: ignored, a dictation is in progress")], "\(app.calls)")

        app.calls = []
        try await holdATranscription(cycle, app)
        cycle.transcribeAgain()
        await drain()
        #expect(app.calls == [.readRecording, .log("transcribe again: ignored, a dictation is in progress")], "\(app.calls)")
        #expect(!cycle.transcribingAgain)
        #expect(pendingNames(kept) == ["20261221-211305.wav"])
        app.answerTranscription()
    }

    @Test("a second click while the queue runs is refused with its line")
    @MainActor
    func againRefusedWhileRunning() async throws {
        let (cycle, app, kept, _) = try makeAgain([PendingFile(name: "20261221-211305.wav", frames: 1_600, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.calls = []
        cycle.transcribeAgain()
        await drain()
        #expect(app.calls == [.readRecording, .log("transcribe again: ignored, it is already running")], "\(app.calls)")
        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
    }

    @Test("with no model the click shows the key's alert, after returning, and touches nothing")
    @MainActor
    func againWithoutAModel() async throws {
        let (cycle, app, kept, _) = try makeAgain([PendingFile(name: "20261221-211305.wav", frames: 1_600, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.model = .notLoaded
        cycle.transcribeAgain()
        app.calls.append(.returned(false))
        await drain()
        #expect(app.calls == [
            .readRecording, .readModel, .draw(.blocked), .log("model not loaded: transcribe again did not start"),
            .returned(false), .modelAlert,
        ], "\(app.calls)")
        #expect(pendingNames(kept) == ["20261221-211305.wav"])
    }

    @Test("with nothing in pending/ the click only says so")
    @MainActor
    func againWithNothing() async throws {
        let (cycle, app, kept, _) = try makeAgain([])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        cycle.transcribeAgain()
        await drain()
        #expect(app.calls == [.readRecording, .readModel, .pendingQueue, .log("transcribe again: nothing in pending/")],
                "\(app.calls)")
        #expect(!cycle.transcribingAgain)
    }

    // MARK: m3. Who owns the pill and the icon

    @Test("the queue starts as a dictation starts: the failure that stays goes, and a queue that all became text ends at rest")
    @MainActor
    func againClearsTheStandingFailure() async throws {
        let name = "20261221-211305.wav"
        let (cycle, app, kept, samples) = try makeAgain([PendingFile(name: name, frames: 1_600, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.recording = true
        app.answers = [0: .failure(TranscriptionFailure(reason: "no"))]
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.pillFailed) }
        await drain()
        #expect(cycle.showsFailure)
        app.calls = []

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)
        #expect(app.calls == againStart(1) + againText(name, samples[name]!, said: "sample text")
            + [summary(text: 1), .hidePill, .settleIcon(transcribing: false)], "\(app.calls)")
        #expect(!cycle.showsFailure)
    }

    @Test("the queue takes a short warning away too: the old wait's end leaves the queue's pill and icon alone")
    @MainActor
    func againTakesAShortWarning() async throws {
        let name = "20261221-211305.wav"
        let (cycle, app, kept, _) = try makeAgain([PendingFile(name: name, frames: 1_600, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.holdsFlash = true
        app.recording = true
        app.insertOutcome = .failed("no target")
        send(.released, to: cycle, app)
        await turns { app.pendingFlashes.count == 1 }
        #expect(cycle.showsFailure)
        app.heldTranscriptions = [1]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[1] != nil }
        #expect(!cycle.showsFailure)
        app.calls = []

        app.endWait(0)
        await drain()
        #expect(app.calls == [], "the old wait put the queue's pill or icon to rest: \(app.calls)")
        app.answerTranscription(1)
        await untilTheQueueEnds(cycle)
    }

    @Test("progress reaches the pill only for the file running, while the queue owns it")
    @MainActor
    func againProgress() async throws {
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: "20261221-211305.wav", frames: 1_600, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 1_600, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0, 1]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.calls = []
        app.progressReports[0](40)
        await drain()
        #expect(app.calls == [.pillProgress(40)], "\(app.calls)")

        app.answerTranscription(0)
        await turns { app.heldContinuations[1] != nil }
        app.calls = []
        app.progressReports[0](90)
        await drain()
        #expect(app.calls == [], "a file already done moved the pill: \(app.calls)")
        app.progressReports[1](30)
        await drain()
        #expect(app.calls == [.pillProgress(30)], "\(app.calls)")
        app.answerTranscription(1)
        await untilTheQueueEnds(cycle)
    }

    // MARK: m4. The dictation comes first

    /// The test of the "ready when": the queue's transcription held, and a
    /// whole dictation in the middle, key, release and pasted text.
    @Test("a dictation in the middle of the queue records at once, is pasted, takes the pill, and the rest of the queue waits")
    @MainActor
    func againDictationInTheMiddle() async throws {
        let first = "20261221-211305.wav"
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: first, frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        let audio = try Data(contentsOf: kept.pendingFolder.appendingPathComponent(first))
        app.heldTranscriptions = [0]
        app.answers = [0: .success(("again", 70))]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.progressReports[0](40)
        await drain()
        #expect(app.calls == againStart(2) + againRead(first, samples[first]!) + [.pillProgress(40)], "\(app.calls)")
        app.calls = []

        #expect(send(.pressed, to: cycle, app), "the key is not refused by the queue")
        app.progressReports[0](60)
        await drain()
        #expect(send(.released, to: cycle, app))
        await turns { app.calls.contains(.keep(.complete, .last)) }
        await drain()
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording, .readMediaPause, .tone(.started), .draw(.recording), .showPill, .returned(true),
        ] + release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"),
            .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ]), "the dictation, with no progress of the queue on its pill: \(app.calls)")
        #expect(cycle.transcribingAgain, "the file running ends on its own")
        app.calls = []

        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
        #expect(app.calls == [
            .applyReplacements("again"), .log("transcribed again in 70 ms: 5 chars"), .pendingExists(first),
            .addToHistory("again"), .promote(first), .pendingExists("20261221-211306.wav"),
            summary(text: 1, notTried: "; 1 not tried, because a dictation came first: it waits for another click"),
        ], "the end of the queue leaves the pill and the icon to the dictation: \(app.calls)")
        #expect(pendingNames(kept) == ["20261221-211306.wav"])
        #expect(try Data(contentsOf: kept.lastURL) == audio)
        #expect(!cycle.showsFailure)
    }

    @Test("a dictation whose recorder fails to open in the middle keeps its failure past the end of the queue")
    @MainActor
    func againDictationFailsToOpen() async throws {
        let first = "20261221-211305.wav"
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: first, frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.calls = []

        app.startError = OpenFailed()
        #expect(!send(.pressed, to: cycle, app))
        app.progressReports[0](60)
        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
        #expect(app.calls == readsBeforeDeciding(.authorized, true) + [
            .startRecording, .draw(.blocked), .pillFailed, .log("failed to start recording: the input device is gone"),
            .returned(false),
            .applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"), .pendingExists(first),
            .addToHistory("sample text"), .promote(first), .pendingExists("20261221-211306.wav"),
            // The recorder never opened: no dictation started, one came first.
            summary(text: 1, notTried: "; 1 not tried, because a dictation came first: it waits for another click"),
        ], "\(app.calls)")
        #expect(cycle.showsFailure, "the queue's end erased the newer failure")
        #expect(pendingNames(kept) == ["20261221-211306.wav"])
    }

    // MARK: m5. Deleted in the middle

    @Test("an audio deleted while it is transcribed again does not come back as text, and the queue stops")
    @MainActor
    func againDeletedInTheMiddle() async throws {
        let first = "20261221-211305.wav"
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: first, frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.calls = []

        try FileManager.default.removeItem(at: kept.pendingFolder.appendingPathComponent(first))
        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
        #expect(app.calls == [
            .applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"), .pendingExists(first),
            .log("pending/\(first) was deleted while it was transcribed again: its text was dropped, and the queue stops"),
            .pendingExists("20261221-211306.wav"),
            summary(text: 0, notTried: "; 1 not tried, because an audio was deleted: it waits for another click"),
            .hidePill, .settleIcon(transcribing: false),
        ], "\(app.calls)")
        #expect(pendingNames(kept) == ["20261221-211306.wav"])
        #expect(!FileManager.default.fileExists(atPath: kept.lastURL.path))
    }

    /// A file read but not yet handed to the model is not the file running:
    /// handed over, it would make the dictation's text wait for it.
    @Test("a dictation that starts while a file is read stops the queue before that file reaches the model")
    @MainActor
    func againDictationDuringTheRead() async throws {
        let first = "20261221-211305.wav"
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: first, frames: 4_000, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.holdsLoad = true
        cycle.transcribeAgain()
        await turns { app.heldLoad != nil }
        #expect(send(.pressed, to: cycle, app))
        app.calls = []

        app.endLoad()
        await untilTheQueueEnds(cycle)
        #expect(app.calls == [
            .pendingExists(first), .pendingExists("20261221-211306.wav"),
            summary(text: 0, notTried: "; 2 not tried, because a dictation came first: they wait for another click"),
        ], "\(app.calls)")
        #expect(pendingNames(kept) == [first, "20261221-211306.wav"])
        #expect(app.recording, "the dictation goes on")
    }

    // MARK: m6. Fixes before the audit of part 3b

    /// P1: the ring only goes forward between two zeros, and the zero comes
    /// when the pill enters "transcribing". The queue entered it once, at the
    /// click, so from the second file on the ring stayed full.
    @Test("each file of the queue starts the ring from zero: the second file's 30% shows as 30%")
    @MainActor
    func againRingPerFile() async throws {
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: "20261221-211305.wav", frames: 1_600, seconds: 0),
            PendingFile(name: "20261221-211306.wav", frames: 1_600, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0, 1]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.progressReports[0](100)
        await drain()
        #expect(app.ring.fraction == 1)

        app.answerTranscription(0)
        await turns { app.heldContinuations[1] != nil }
        app.progressReports[1](30)
        await drain()
        #expect(app.ring.fraction == 0.3, "the ring of the second file: \(app.ring.fraction)")
        app.answerTranscription(1)
        await untilTheQueueEnds(cycle)

        let first = "20261221-211305.wav", second = "20261221-211306.wav"
        var expected: [Call] = againStart(2) + againRead(first, samples[first]!) + [.pillProgress(100)]
        expected += [.applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"),
                     .pendingExists(first), .addToHistory("sample text"), .promote(first)]
        expected += againRead(second, samples[second]!, next: true) + [.pillProgress(30)]
        expected += [.applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"),
                     .pendingExists(second), .addToHistory("sample text"), .promote(second),
                     summary(text: 2), .hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == expected, "\(app.calls)")
    }

    /// `count` files in `pending/`, a second apart, of a hundredth of a
    /// second each, named by their second.
    private func manyFiles(_ count: Int) -> [PendingFile] {
        (0..<count).map {
            PendingFile(name: String(format: "20261221-2113%02d.wav", $0), frames: 160, seconds: Double($0))
        }
    }

    private static let limitReason = "because the history keeps \(TranscriptHistory.limit) texts and this click made that many"

    /// P2: the history keeps 30. With 35 audios, the first 5 texts left the
    /// history while their audio had become `last.wav` and been replaced.
    @Test("the queue stops once this click's texts reach the history's limit, and the rest waits, with the reason")
    @MainActor
    func againStopsAtTheHistoryLimit() async throws {
        let files = manyFiles(TranscriptHistory.limit + 2)
        let (cycle, app, kept, samples) = try makeAgain(files)
        defer { try? FileManager.default.removeItem(at: kept.folder) }

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        var expected = againStart(files.count)
        for (index, file) in files.prefix(TranscriptHistory.limit).enumerated() {
            expected += againText(file.name, samples[file.name]!, said: "sample text", next: index > 0)
        }
        let left = files.suffix(2).map(\.name)
        expected += left.map { Call.pendingExists($0) }
        expected += [summary(text: TranscriptHistory.limit,
                             notTried: "; 2 not tried, \(Self.limitReason): they wait for another click"),
                     .hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == expected, "\(app.calls.suffix(12))")
        #expect(pendingNames(kept) == left)
        #expect(!cycle.showsFailure, "a limit is not a failure")
    }

    /// Counting files tried, 30 audios that always fail at the front would
    /// never let the queue reach the others.
    @Test("the limit counts texts that went in, not files tried: failures at the front do not use it up")
    @MainActor
    func againLimitCountsTexts() async throws {
        let files = manyFiles(TranscriptHistory.limit + 3)
        let (cycle, app, kept, samples) = try makeAgain(files)
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.answers = [0: .failure(TranscriptionFailure(reason: "no")), 1: .failure(TranscriptionFailure(reason: "no"))]

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        var expected = againStart(files.count)
        for (index, file) in files.prefix(2).enumerated() {
            expected += againRead(file.name, samples[file.name]!, next: index > 0)
            expected += [.log("TRANSCRIPTION FAILED again for pending/\(file.name): no; it stays in pending/")]
        }
        for file in files.dropFirst(2).prefix(TranscriptHistory.limit) {
            expected += againText(file.name, samples[file.name]!, said: "sample text", next: true)
        }
        let failing = files.prefix(2).map(\.name)
        let left = files.suffix(1).map(\.name)
        expected += (failing + left).map { Call.pendingExists($0) }
        expected += [summary(text: TranscriptHistory.limit, failed: 2,
                             notTried: "; 1 not tried, \(Self.limitReason): it waits for another click"),
                     .draw(.blocked), .pillFailed]
        #expect(app.calls == expected, "\(app.calls.suffix(12))")
        #expect(pendingNames(kept) == failing + left)
    }

    /// P3: `save()` stayed quiet when the write failed or the history was
    /// blocked, the audio became `last.wav` and the next file replaced it: on
    /// quitting, text and audio were both gone.
    @Test("a history that did not reach the disk keeps the audio in pending/, with its line, and the queue goes on with no failure")
    @MainActor
    func againHistoryNotSaved() async throws {
        let first = "20261221-211305.wav", second = "20261221-211306.wav"
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: first, frames: 1_600, seconds: 0),
            PendingFile(name: second, frames: 1_600, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        let audio = try Data(contentsOf: kept.pendingFolder.appendingPathComponent(first))
        app.historyReachesDisk = false

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        func notSaved(_ name: String) -> Call {
            .log("transcribe again: the history could not be saved to disk, so pending/\(name) stays in pending/; its text is in the menu")
        }
        var expected = againStart(2)
        expected += againRead(first, samples[first]!) + [
            .applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"),
            .pendingExists(first), .addToHistory("sample text"), notSaved(first),
        ]
        expected += againRead(second, samples[second]!, next: true) + [
            .applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"),
            .pendingExists(second), .addToHistory("sample text"), notSaved(second),
        ]
        expected += [summary(text: 2), .hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == expected, "\(app.calls)")
        #expect(pendingNames(kept) == [first, second])
        #expect(try Data(contentsOf: kept.pendingFolder.appendingPathComponent(first)) == audio)
        #expect(!FileManager.default.fileExists(atPath: kept.lastURL.path))
        #expect(!cycle.showsFailure, "one copy too many, never one too few, and no failure on the pill")
    }

    /// A replacement that deletes a word can leave only a space, and the
    /// history keeps none of it.
    @Test("a text of spaces only counts as empty in the queue: no history, and the audio becomes last.wav")
    @MainActor
    func againSpacesAreEmpty() async throws {
        let name = "20261221-211305.wav"
        let (cycle, app, kept, samples) = try makeAgain([PendingFile(name: name, frames: 4_000, seconds: 0)])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.answer = .success(("uh uh", 60))
        app.replacements = { $0.replacingOccurrences(of: "uh uh", with: " ") }

        cycle.transcribeAgain()
        await untilTheQueueEnds(cycle)

        #expect(app.calls == againStart(1) + againRead(name, samples[name]!) + [
            .applyReplacements("uh uh"), .log("transcribed again in 60 ms: 5 chars, 1 after replacements"),
            .pendingExists(name), .log("pending/\(name) came back empty: nothing for the history"), .promote(name),
            summary(text: 0, empty: 1), .hidePill, .settleIcon(transcribing: false),
        ], "\(app.calls)")
        #expect(pendingNames(kept).isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.lastURL.path))
    }

    @Test("a dictation ignores the history's answer: its text is pasted and its audio becomes last.wav")
    @MainActor
    func dictationIgnoresTheHistoryAnswer() async {
        let (cycle, app) = make()
        app.recording = true
        app.historyReachesDisk = false
        send(.released, to: cycle, app)
        await turns { app.calls.contains(.keep(.complete, .last)) }
        await drain()
        #expect(app.calls == release(samples: app.samples, prompt: "NeverType, whisper", then: [
            .applyReplacements("sample text"), .log("transcribed in 120 ms: 11 chars"),
            .hidePill, .settleIcon(transcribing: false),
            .addToHistory("sample text"), .insert("sample text"), .keep(.complete, .last),
        ]), "\(app.calls)")
    }

    /// P4: the key can be a modifier, and a shortcut with it starts recording
    /// and cancels when the other key arrives. The press took the pill from
    /// the queue for good: it left the screen with the file still running.
    @Test("a recording cancelled while the queue runs gives the pill back to it, in transcribing, and the queue goes on",
          arguments: [false, true])
    @MainActor
    func againCancelGivesThePillBack(latched: Bool) async throws {
        let first = "20261221-211305.wav", second = "20261221-211306.wav"
        let (cycle, app, kept, samples) = try makeAgain([
            PendingFile(name: first, frames: 1_600, seconds: 0),
            PendingFile(name: second, frames: 1_600, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0, 1]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.progressReports[0](40)
        await drain()
        #expect(send(.pressed, to: cycle, app))
        if latched { send(.latched, to: cycle, app) }
        app.calls = []

        #expect(send(.cancelled, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .tone(.discarded), .cancelRecording, .pillTranscribing, .settleIcon(transcribing: false),
            .log("cancelled: " + (latched ? "Esc pressed in hands-free" : "regular key pressed during the hold")),
            .returned(true), .resumeMedia,
        ], "\(app.calls)")
        app.calls = []

        app.progressReports[0](60)
        await drain()
        #expect(app.calls == [.pillProgress(60)], "the ring moves again: \(app.calls)")
        #expect(app.ring.fraction == 0.6)
        app.answerTranscription(0)
        await turns { app.heldContinuations[1] != nil }
        try #require(app.heldContinuations[1] != nil, "the second file never reached the model: \(app.calls)")
        app.progressReports[1](30)
        await drain()
        #expect(app.ring.fraction == 0.3)
        app.answerTranscription(1)
        await untilTheQueueEnds(cycle)

        var expected: [Call] = [.pillProgress(60), .applyReplacements("sample text"),
                                .log("transcribed again in 120 ms: 11 chars"),
                                .pendingExists(first), .addToHistory("sample text"), .promote(first)]
        expected += againRead(second, samples[second]!, next: true) + [.pillProgress(30)]
        expected += [.applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"),
                     .pendingExists(second), .addToHistory("sample text"), .promote(second),
                     summary(text: 2), .hidePill, .settleIcon(transcribing: false)]
        #expect(app.calls == expected, "\(app.calls)")
        #expect(pendingNames(kept).isEmpty, "the second file was transcribed")
        #expect(!cycle.showsFailure)
    }

    /// The file running ended during the press, so the queue already stopped:
    /// the rest waits for another click, as before, with no wait made for it.
    @Test("a recording cancelled after the file running ended puts the pill to rest, and the rest waits for another click")
    @MainActor
    func againCancelAfterTheFileEnded() async throws {
        let first = "20261221-211305.wav", second = "20261221-211306.wav"
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: first, frames: 1_600, seconds: 0),
            PendingFile(name: second, frames: 1_600, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        #expect(send(.pressed, to: cycle, app))
        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
        app.calls = []

        #expect(send(.cancelled, to: cycle, app))
        await drain()
        #expect(app.calls == [
            .tone(.discarded), .cancelRecording, .hidePill, .settleIcon(transcribing: false),
            .log("cancelled: regular key pressed during the hold"),
            .returned(true), .resumeMedia,
        ], "\(app.calls)")
        #expect(!cycle.transcribingAgain)
        #expect(pendingNames(kept) == [second])
    }

    /// P5: with "Clear History…" in the middle, nothing was left waiting.
    @Test("with every audio deleted in the middle, the summary says nothing waits")
    @MainActor
    func againAllDeletedInTheMiddle() async throws {
        let first = "20261221-211305.wav", second = "20261221-211306.wav"
        let (cycle, app, kept, _) = try makeAgain([
            PendingFile(name: first, frames: 4_000, seconds: 0),
            PendingFile(name: second, frames: 4_000, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: kept.folder) }
        app.heldTranscriptions = [0]
        cycle.transcribeAgain()
        await turns { app.heldContinuations[0] != nil }
        app.calls = []

        try FileManager.default.removeItem(at: kept.pendingFolder.appendingPathComponent(first))
        try FileManager.default.removeItem(at: kept.pendingFolder.appendingPathComponent(second))
        app.answerTranscription(0)
        await untilTheQueueEnds(cycle)
        #expect(app.calls == [
            .applyReplacements("sample text"), .log("transcribed again in 120 ms: 11 chars"), .pendingExists(first),
            .log("pending/\(first) was deleted while it was transcribed again: its text was dropped, and the queue stops"),
            .pendingExists(second), summary(text: 0),
            .hidePill, .settleIcon(transcribing: false),
        ], "\(app.calls)")
    }
}
