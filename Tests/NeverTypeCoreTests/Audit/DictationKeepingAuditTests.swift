import Foundation
import Testing
@testable import NeverTypeCore

/// Audit probes for never-type-nucleo, part 2 (2026-12-21): a recording the
/// menu ends is kept, and the pill shows a failure.
///
/// The reasoning (contract, regression that breaks it, why the existing tests
/// miss it) is in `.vibeflow/audits/never-type-nucleo-2-audit.md`, a work
/// report git ignores. No clock: every transcription and every wait is held
/// by the fake and let go by the probe, and the turns are bounded.
@Suite("Dictation cycle, part 2 audit")
@MainActor
struct DictationKeepingAuditTests {

    // MARK: - The fake app

    @MainActor
    private final class App: DictationSurroundings {
        weak var cycle: DictationCycle?

        /// Bumped on every call, so the probe knows when the cycle went quiet.
        var activity = 0

        var recording = false
        var samples: [Float] = []
        var startError: Error?
        var stopGivesNothing = false

        /// What the person sees, by the last call that set it.
        var pill: OverlayState = .idle
        var icon: StatusVisual = .idle

        var history: [String] = []
        var inserts: [String] = []
        var discardTones = 0
        var cancels = 0

        var pendingTranscription: CheckedContinuation<Void, Never>?
        var answer: Result<(text: String, ms: Int), TranscriptionFailure> = .success(("", 1))
        var insertOutcome: TextInjector.Outcome = .inserted
        /// Every wait the cycle opened, in the order it opened them.
        var waits: [CheckedContinuation<Void, Never>] = []
        var waitsOver = 0

        var microphoneAccess: MicrophoneAccess { .authorized }
        var accessibilityGranted: Bool { true }
        var microphoneRequestPending: Bool { false }
        var modelLoadState: ModelState { .ready }
        var isRecording: Bool { recording }
        var mediaPauseEnabled: Bool { false }
        var recordedSamples: [Float] { samples }
        var vocabularyPrompt: String? { nil }
        var triggerLabel: String { "Right ⌘" }

        func logPermissions(microphone: MicrophoneAccess, accessibility: Bool) {}
        func watchPermissions() {}
        func drawIcon(_ visual: StatusVisual) { activity += 1; icon = visual }
        /// The app's `renderResting`, with both permissions and a ready model:
        /// nothing while dictating, else the slash only for a failure on show.
        func settleIconAtRest() {
            activity += 1
            guard !recording, !(cycle?.isTranscribing ?? false) else { return }
            icon = (cycle?.showsFailure ?? false) ? .blocked : .idle
        }
        func writeLog(_ line: String) { activity += 1 }
        func presentAccessibilityAlert() {}
        func askMicrophoneAgain() {}
        func presentMicrophoneWaitingAlert() {}
        func presentMicrophoneAlert() {}
        func presentModelAlert() {}
        func appsUsingTheMicrophone() async -> [String] { [] }
        func presentMicrophoneStuckAlert(apps: [String]) {}
        func startRecording() throws {
            activity += 1
            if let startError { throw startError }
            recording = true
        }
        func stopRecording() -> RecordingEnd? {
            activity += 1
            recording = false
            // Giving nothing back is, since part 3, an error with no sample at all.
            return stopGivesNothing
                ? RecordingEnd(file: .none, errored: true, samples: 0)
                : RecordingEnd(file: .complete, errored: false, samples: samples.count)
        }
        func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? { nil }
        func cancelRecording() { activity += 1; cancels += 1; recording = false }
        func pauseMedia() -> MediaPause.Start { .nothingPlaying }
        func resumeMedia() async -> MediaPause.End { .nothingToResume }
        func playStartTone() {}
        func playStopTone() {}
        func playLatchTone() {}
        func playDiscardTone() { discardTones += 1 }
        func showPill() { activity += 1; pill = .recording }
        func hidePill() { activity += 1; pill = .idle }
        func pillTranscribing() { activity += 1; pill = .transcribing }
        func pillLatched() { activity += 1; pill = .latched }
        func pillFailed() { activity += 1; pill = .failed }
        func pillProgress(percent: Int) {}

        func transcribe(_ samples: [Float], prompt: String?,
                        onProgress: @escaping @Sendable (Int) -> Void) async
            -> Result<(text: String, ms: Int), TranscriptionFailure> {
            activity += 1
            await withCheckedContinuation { pendingTranscription = $0 }
            return answer
        }
        func applyReplacements(to text: String) -> String { text }
        func addToHistory(_ text: String) -> Bool { activity += 1; history.append(text); return true }
        func insert(_ text: String) -> TextInjector.Outcome {
            activity += 1
            inserts.append(text)
            return insertOutcome
        }
        func waitBeforeSettling() async {
            activity += 1
            await withCheckedContinuation { waits.append($0) }
            // The cycle's code after the wait runs in this same turn.
            waitsOver += 1
        }
        // Members added in part 3b, only so this fake compiles: the audit
        // never clicks "Transcribe Again".
        func pendingAudioOldestFirst() -> [URL] { [] }
        func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {
            .failure(TranscriptionFailure(reason: "not in this audit"))
        }
        func pendingAudioExists(_ url: URL) -> Bool { false }
        func promotePendingAudio(_ url: URL) -> String? { nil }
    }

    private struct OpenFailed: Error {}

    /// Turns until nothing has called the app for a while, bounded.
    private func quiet(_ app: App) async {
        var still = 0
        var seen = app.activity
        var n = 0
        while still < 4 && n < 2_000 {
            await Task.yield()
            n += 1
            if app.activity == seen { still += 1 } else { still = 0; seen = app.activity }
        }
    }

    // MARK: - Scenario 1 and 2: every short sequence, against a model

    /// What the person or the system can do next.
    private enum Step: CustomStringConvertible {
        case press            // a press that records a second or more
        case pressShort       // a press that records under a second
        case pressFails       // a press whose recorder does not open
        case release
        case releaseNothing   // a release whose recorder gives nothing back
        case latch
        case cancel
        case menu             // one of the four menu paths, mid-recording
        case recorderError    // mid-recording
        case menuRefusal      // the login item or the update check refusing
        case answerText
        case answerTextNotInserted
        case answerEmpty
        case answerFailure
        case endWait          // the oldest two-second wait ends

        var description: String {
            switch self {
            case .press: "P"
            case .pressShort: "Ps"
            case .pressFails: "Pf"
            case .release: "R"
            case .releaseNothing: "R0"
            case .latch: "L"
            case .cancel: "C"
            case .menu: "M"
            case .recorderError: "E"
            case .menuRefusal: "F"
            case .answerText: "A"
            case .answerTextNotInserted: "Ai"
            case .answerEmpty: "Ae"
            case .answerFailure: "Af"
            case .endWait: "W"
            }
        }
    }

    /// The table of the part, written by hand: where the text goes, what
    /// the pill says, and when the slash may be on the icon at rest.
    private struct Model {
        struct Take { var id: Int; var long: Bool; var errored: Bool }
        struct Pending { var take: Take; var toCursor: Bool }

        var nextId = 0
        var recording: Take?
        var latched = false
        var pending: Pending?
        var standing = false
        var pill: OverlayState = .idle
        /// Open waits in the order they started, each by its number.
        var waits: [Int] = []
        var nextWarning = 0
        var iconWarning: Int?
        var pillWarning: Int?
        var history: [String] = []
        var inserts: [String] = []
        var discards = 0

        static func text(_ take: Take) -> String { "take \(take.id)" }

        func enabled() -> [Step] {
            var steps: [Step] = []
            if recording != nil {
                steps += [.release, .releaseNothing, .cancel, .menu, .recorderError, .menuRefusal]
                if !latched { steps.append(.latch) }
            } else if pending != nil {
                steps += [.press, .menuRefusal, .answerText, .answerTextNotInserted, .answerEmpty, .answerFailure]
            } else {
                steps += [.press, .pressShort, .pressFails, .menuRefusal]
            }
            if !waits.isEmpty { steps.append(.endWait) }
            return steps
        }

        private mutating func warn(pill lightsPill: Bool) {
            nextWarning += 1
            iconWarning = nextWarning
            if lightsPill { pillWarning = nextWarning; pill = .failed }
            waits.append(nextWarning)
        }

        private mutating func failStanding() {
            standing = true
            iconWarning = nil
            pillWarning = nil
            pill = .failed
        }

        private mutating func startRecording(long: Bool) {
            nextId += 1
            recording = Take(id: nextId, long: long, errored: false)
            latched = false
            standing = false
            iconWarning = nil
            pillWarning = nil
            pill = .recording
        }

        private mutating func finish(toCursor: Bool, givesNothing: Bool) {
            guard let take = recording else { return }
            recording = nil
            latched = false
            if givesNothing {
                failStanding()
            } else {
                pending = Pending(take: take, toCursor: toCursor)
                pill = .transcribing
            }
        }

        mutating func apply(_ step: Step) {
            switch step {
            case .press, .pressShort:
                // Refused while a transcription runs: nothing changes.
                guard pending == nil else { return }
                startRecording(long: step == .press)
            case .pressFails:
                guard pending == nil else { return }
                failStanding()
            case .release: finish(toCursor: true, givesNothing: false)
            case .releaseNothing: finish(toCursor: true, givesNothing: true)
            case .menu: finish(toCursor: false, givesNothing: false)
            case .latch: latched = true; pill = .latched
            case .cancel:
                recording = nil
                latched = false
                discards += 1
                pill = .idle
            case .recorderError: recording?.errored = true
            case .menuRefusal: warn(pill: false)
            case .answerText, .answerTextNotInserted:
                guard let p = pending else { return }
                pending = nil
                history.append(Self.text(p.take))
                pill = .idle
                if p.toCursor {
                    inserts.append(Self.text(p.take))
                    if step == .answerTextNotInserted { warn(pill: true) }
                }
            case .answerEmpty:
                guard let p = pending else { return }
                pending = nil
                pill = .idle
                if p.take.long || p.take.errored { warn(pill: true) }
            case .answerFailure:
                guard pending != nil else { return }
                pending = nil
                failStanding()
            case .endWait:
                let w = waits.removeFirst()
                if iconWarning == w { iconWarning = nil }
                if pillWarning == w { pillWarning = nil; pill = .idle }
            }
        }

        /// The icon at rest, with nothing recording and nothing transcribing.
        var restingIcon: StatusVisual { standing || iconWarning != nil ? .blocked : .idle }
        var showsFailure: Bool { standing || iconWarning != nil }
    }

    /// Plays one step on the cycle, the way the app and the monitor would.
    private func play(_ step: Step, _ cycle: DictationCycle, _ app: App, _ model: Model) {
        switch step {
        case .press, .pressShort:
            // A second or more, or under a second: the line of the table
            // for an empty text depends on it.
            app.samples = [Float](repeating: 0, count: step == .press ? 24_000 : 8_000)
            _ = cycle.handle(.pressed)
        case .pressFails:
            app.startError = OpenFailed()
            _ = cycle.handle(.pressed)
            app.startError = nil
        case .release: _ = cycle.handle(.released)
        case .releaseNothing:
            app.stopGivesNothing = true
            _ = cycle.handle(.released)
            app.stopGivesNothing = false
        case .latch: _ = cycle.handle(.latched)
        case .cancel: _ = cycle.handle(.cancelled)
        case .menu: cycle.keepOrphanRecording("a trigger is being chosen")
        case .recorderError: cycle.recorderFailed("recording interrupted: disk full")
        case .menuRefusal:
            // What `toggleLoginItem` and `checkForUpdates` do on a refusal.
            app.drawIcon(.blocked)
            cycle.flashIdle()
        case .answerText, .answerTextNotInserted, .answerEmpty, .answerFailure:
            let id = model.pending.map { $0.take.id } ?? -1
            switch step {
            case .answerText: app.answer = .success(("take \(id)", 1)); app.insertOutcome = .inserted
            case .answerTextNotInserted:
                app.answer = .success(("take \(id)", 1)); app.insertOutcome = .failed("could not send ⌘V")
            case .answerEmpty: app.answer = .success(("", 1))
            default: app.answer = .failure(TranscriptionFailure(reason: "whisper returned -3"))
            }
            app.pendingTranscription?.resume()
            app.pendingTranscription = nil
        case .endWait:
            // A cycle that opened fewer waits than the table fails on the
            // check below instead of taking the test process down.
            guard !app.waits.isEmpty else { return }
            app.waits.removeFirst().resume()
        }
    }

    /// The app against the table, after one step. The text of each answer
    /// names the recording it belongs to, counted from one.
    private func check(_ app: App, _ cycle: DictationCycle, _ model: Model, _ trace: [Step]) -> String? {
        if app.pill != model.pill { return "pill \(app.pill), table says \(model.pill)" }
        if cycle.isTranscribing != (model.pending != nil) { return "transcribing \(cycle.isTranscribing)" }
        if app.recording != (model.recording != nil) { return "recording \(app.recording)" }
        if cycle.showsFailure != model.showsFailure { return "showsFailure \(cycle.showsFailure)" }
        if app.waits.count != model.waits.count { return "open waits \(app.waits.count), table says \(model.waits.count)" }
        if model.recording == nil, model.pending == nil, app.icon != model.restingIcon {
            return "icon at rest \(app.icon), table says \(model.restingIcon)"
        }
        if app.history != model.history { return "history \(app.history), table says \(model.history)" }
        if app.inserts != model.inserts { return "inserts \(app.inserts), table says \(model.inserts)" }
        if app.discardTones != model.discards || app.cancels != model.discards {
            return "discards \(app.discardTones)/\(app.cancels), table says \(model.discards)"
        }
        return nil
    }

    /// Every sequence of up to `depth` steps the app can produce, each
    /// followed by the way out (release, answer, every wait ended), checked
    /// after every step against the model. A text said and not discarded by
    /// the person ends in the history or behind a failure on show; the icon
    /// at rest is slashed exactly while the table says so, so no slash is left
    /// behind once everything is over.
    private func explore(depth: Int) async -> (sequences: Int, failures: [String]) {
        var failures: [String] = []
        var sequences = 0
        var stack: [[Step]] = [[]]
        while let prefix = stack.popLast() {
            var model = Model()
            for step in prefix { model.apply(step) }
            if prefix.count < depth {
                for step in model.enabled() { stack.append(prefix + [step]) }
            }
            // Run the prefix, then the way out, on a fresh cycle.
            sequences += 1
            let app = App()
            let cycle = DictationCycle(surroundings: app)
            app.cycle = cycle
            var replay = Model()
            var trace: [Step] = []
            var failed = false
            var endedWaits = 0
            func run(_ step: Step) async {
                play(step, cycle, app, replay)
                replay.apply(step)
                trace.append(step)
                // By condition, bounded: the transcription the table expects
                // is held or over, and every wait it expects has opened.
                let expected = replay
                if case .endWait = step { endedWaits += 1 }
                let ended = endedWaits
                var n = 0
                while n < 10_000, (app.pendingTranscription != nil) != (expected.pending != nil)
                        || cycle.isTranscribing != (expected.pending != nil)
                        || app.waits.count != expected.waits.count
                        || app.waitsOver != ended {
                    await Task.yield()
                    n += 1
                }
                await quiet(app)
                if !failed, let why = check(app, cycle, replay, trace) {
                    failures.append("\(trace.map(\.description).joined(separator: " ")): \(why)")
                    failed = true
                }
            }
            for step in prefix { await run(step) }
            if replay.recording != nil { await run(.release) }
            if replay.pending != nil { await run(.answerText) }
            while !replay.waits.isEmpty { await run(.endWait) }
            // Nothing left open: a hung continuation would leak a task.
            app.pendingTranscription?.resume()
            for w in app.waits { w.resume() }
            if failures.count > 20 { break }
        }
        return (sequences, failures)
    }

    @Test("every sequence of up to four steps keeps what was said, and the icon and the pill agree with the table",
          .timeLimit(.minutes(1)))
    func everyShortSequence() async {
        let (sequences, failures) = await explore(depth: 4)
        #expect(sequences > 900, "the enumeration shrank: \(sequences)")
        #expect(failures.isEmpty, "\(failures.count) of \(sequences):\n\(failures.joined(separator: "\n"))")
    }

    // MARK: - Scenario 3: a recorder error that reaches main after the release

    /// `AudioRecorder.report` hops to main with `Task { @MainActor in }`, and
    /// `stop()` drains the appends still queued with `io.sync`: an error in
    /// the last buffers, or in closing the file, reaches the cycle after the
    /// release has returned, while the transcription runs. The tests of the
    /// cycle send every recorder error mid-recording.
    @Test("a recorder error that arrives after the release leaves the text delivered and the icon at rest once it is over")
    func recorderErrorAfterTheRelease() async {
        let app = App()
        let cycle = DictationCycle(surroundings: app)
        app.cycle = cycle
        app.samples = [Float](repeating: 0, count: 24_000)
        #expect(cycle.handle(.pressed))
        #expect(cycle.handle(.released))
        cycle.recorderFailed("recording interrupted: disk full")
        #expect(app.icon == .blocked, "the error says so while the transcription runs")
        var n = 0
        while app.pendingTranscription == nil && n < 10_000 { await Task.yield(); n += 1 }
        app.answer = .success(("take 1", 1))
        app.pendingTranscription?.resume()
        app.pendingTranscription = nil
        n = 0
        while cycle.isTranscribing && n < 10_000 { await Task.yield(); n += 1 }
        await quiet(app)
        #expect(app.history == ["take 1"])
        #expect(app.inserts == ["take 1"])
        #expect(app.pill == .idle)
        #expect(app.icon == .idle, "a slash left behind after the text went in")
        #expect(!cycle.showsFailure)
        #expect(app.waits.isEmpty)
        for w in app.waits { w.resume() }
    }
}
