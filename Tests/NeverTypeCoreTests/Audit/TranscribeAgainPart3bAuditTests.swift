import AVFoundation
import Foundation
import Testing
@testable import NeverTypeCore

/// The two files of `pending/` in the probe's queue, oldest first, and how
/// many samples each holds: A a second or more, B under a second. The count
/// also tells a file of the queue from a dictation when the model is asked.
enum Part3bFiles {
    static let names = ["A.wav", "B.wav"]
    static let frames = ["A.wav": 40_001, "B.wav": 8_002]
}

/// Audit probes for never-type-nucleo, part 3b (2026-12-22): "Transcribe
/// Again" sends the audio in `pending/` back to the model, and the dictation
/// comes first.
///
/// The reasoning (contract, regression that breaks it, why the existing tests
/// miss it) is in `.vibeflow/audits/never-type-nucleo-3b-audit.md`, a work
/// report git ignores. No clock: every transcription and every wait is held
/// by the fake and let go by the probe, and the turns are bounded.
@Suite("Transcribe Again, part 3b audit")
@MainActor
struct TranscribeAgainPart3bAuditTests {

    // MARK: - The fake app

    typealias Answer = Result<(text: String, ms: Int), TranscriptionFailure>

    static let files = Part3bFiles.names
    static let frames = Part3bFiles.frames
    static let dictationFrames = 24_000

    @MainActor
    final class App: DictationSurroundings {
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

        /// The app's folder: the names in `pending/`, oldest first, and the
        /// name of the audio that became `last.wav` from the queue.
        var pending: [String] = Part3bFiles.names
        var last: String?
        /// The files whose last answer was a text, and the ones that left
        /// `pending/` before that text was in the history.
        var answeredText: Set<String> = []
        var promotedWithoutText: [String] = []

        /// The transcriptions asked, in order, each by its sample count: the
        /// actor does one at a time, so only the first can answer.
        var held: [(samples: Int, done: CheckedContinuation<Answer, Never>)] = []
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
        /// nothing while a dictation records or is transcribed, else the slash
        /// only for a failure on show.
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
                        onProgress: @escaping @Sendable (Int) -> Void) async -> Answer {
            activity += 1
            let count = samples.count
            return await withCheckedContinuation { held.append((count, $0)) }
        }
        func applyReplacements(to text: String) -> String { text }
        func addToHistory(_ text: String) -> Bool { activity += 1; history.append(text); return true }
        func insert(_ text: String) -> TextInjector.Outcome {
            activity += 1
            inserts.append(text)
            return .inserted
        }
        func waitBeforeSettling() async {
            activity += 1
            await withCheckedContinuation { waits.append($0) }
            waitsOver += 1
        }

        private func url(_ name: String) -> URL {
            URL(fileURLWithPath: "/nevertype-audit-3b/pending").appendingPathComponent(name)
        }
        func pendingAudioOldestFirst() -> [URL] { activity += 1; return pending.map(url) }
        /// A deleted file does not open, as `Data(contentsOf:)` does not.
        func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {
            activity += 1
            let name = url.lastPathComponent
            guard pending.contains(name), let count = Part3bFiles.frames[name] else {
                return .failure(TranscriptionFailure(reason: "it could not be opened (NSCocoaErrorDomain 260)"))
            }
            return .success([Float](repeating: 0, count: count))
        }
        func pendingAudioExists(_ url: URL) -> Bool { activity += 1; return pending.contains(url.lastPathComponent) }
        func promotePendingAudio(_ url: URL) -> String? {
            activity += 1
            let name = url.lastPathComponent
            if answeredText.contains(name), !history.contains("file \(name)") { promotedWithoutText.append(name) }
            pending.removeAll { $0 == name }
            last = name
            return nil
        }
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

    // MARK: - Questions 1 and 2: the queue and the dictation, every short sequence

    /// What the person, the system or the model can do next.
    private enum Step: CustomStringConvertible {
        case click            // "Transcribe Again" in the menu
        case press            // a press that records a second or more
        case pressFails       // a press whose recorder does not open
        case release
        case releaseNothing   // a release whose recorder gives nothing back
        case latch
        case cancel           // Esc, or a shortcut made with the key
        case menu             // the menu ends the recording
        case recorderError    // mid-recording
        case answerText       // the first transcription asked answers
        case answerEmpty
        case answerFailure
        case clear            // "Clear History…" confirmed
        case endWait          // the oldest two-second wait ends

        var description: String {
            switch self {
            case .click: "T"
            case .press: "P"
            case .pressFails: "Pf"
            case .release: "R"
            case .releaseNothing: "R0"
            case .latch: "L"
            case .cancel: "C"
            case .menu: "M"
            case .recorderError: "E"
            case .answerText: "A"
            case .answerEmpty: "Ae"
            case .answerFailure: "Af"
            case .clear: "X"
            case .endWait: "W"
            }
        }
    }

    /// The contract of the part, written by hand from the two briefings:
    /// where each text goes, what leaves `pending/`, who owns the pill, and
    /// when the slash may be on the icon at rest.
    private struct Model {
        enum Job: Equatable { case file(String), take(Int) }
        struct Take { var id: Int; var errored: Bool }

        var nextId = 0
        var recording: Take?
        var latched = false
        var take: (take: Take, toCursor: Bool)?
        /// The transcriptions asked, in the order the model takes them.
        var jobs: [Job] = []

        var pending = Part3bFiles.names
        var last: String?

        /// The queue's snapshot while it runs, nil otherwise.
        var queue: [String]?
        var index = 0
        var owns = false
        var failed: [String] = []
        var emptyOfASecond = false

        var standing = false
        var pill: OverlayState = .idle
        var waits: [Int] = []
        var nextWarning = 0
        var iconWarning: Int?
        var pillWarning: Int?
        var history: [String] = []
        var inserts: [String] = []
        var discards = 0

        func enabled() -> [Step] {
            var steps: [Step] = []
            if recording != nil {
                steps += [.release, .releaseNothing, .cancel, .menu, .recorderError]
                if !latched { steps.append(.latch) }
            } else {
                steps += [.press, .click]
                if take == nil { steps.append(.pressFails) }
            }
            if !jobs.isEmpty { steps += [.answerText, .answerEmpty, .answerFailure] }
            if !pending.isEmpty { steps.append(.clear) }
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

        /// The queue reads the next file it still owns; a file gone from
        /// disk fails to open and the queue goes on.
        private mutating func nextFile() {
            while true {
                guard let q = queue, index < q.count, owns else { endQueue(); return }
                pill = .transcribing
                let name = q[index]
                guard pending.contains(name) else {
                    failed.append(name)
                    index += 1
                    continue
                }
                jobs.append(.file(name))
                return
            }
        }

        /// With the queue owning the pill: a failure that stays if a file
        /// failed and is still on disk, two seconds for an empty text of a
        /// second or more, else rest. Not owning, it touches nothing.
        private mutating func endQueue() {
            queue = nil
            guard owns else { return }
            owns = false
            if failed.contains(where: { pending.contains($0) }) {
                failStanding()
            } else if emptyOfASecond {
                warn(pill: true)
            } else {
                pill = .idle
            }
        }

        mutating func apply(_ step: Step) {
            switch step {
            case .click:
                guard recording == nil, take == nil, queue == nil, !pending.isEmpty else { return }
                queue = pending
                index = 0
                failed = []
                emptyOfASecond = false
                standing = false
                iconWarning = nil
                pillWarning = nil
                owns = true
                nextFile()
            case .press:
                // Refused while a dictation is transcribed: nothing changes.
                guard take == nil else { return }
                nextId += 1
                recording = Take(id: nextId, errored: false)
                latched = false
                standing = false
                iconWarning = nil
                pillWarning = nil
                owns = false
                pill = .recording
            case .pressFails:
                guard take == nil else { return }
                owns = false
                failStanding()
            case .release, .releaseNothing, .menu:
                guard let t = recording else { return }
                recording = nil
                latched = false
                if step == .releaseNothing {
                    failStanding()
                } else {
                    take = (t, step == .release)
                    jobs.append(.take(t.id))
                    pill = .transcribing
                }
            case .latch:
                latched = true
                pill = .latched
            case .cancel:
                recording = nil
                latched = false
                discards += 1
                // Not a dictation: the pill goes back to a queue still running.
                if queue != nil {
                    owns = true
                    pill = .transcribing
                } else {
                    pill = .idle
                }
            case .recorderError:
                recording?.errored = true
            case .answerText, .answerEmpty, .answerFailure:
                guard let job = jobs.first else { return }
                jobs.removeFirst()
                switch job {
                case .take:
                    guard let p = take else { return }
                    take = nil
                    switch step {
                    case .answerText:
                        history.append("take \(p.take.id)")
                        pill = .idle
                        if p.toCursor { inserts.append("take \(p.take.id)") }
                    case .answerEmpty:
                        pill = .idle
                        // Every press here records a second or more.
                        warn(pill: true)
                    default:
                        failStanding()
                    }
                case .file(let name):
                    switch step {
                    case .answerFailure:
                        failed.append(name)
                    default:
                        // Deleted while transcribed: no text, and the queue stops.
                        guard pending.contains(name) else { endQueue(); return }
                        if step == .answerText {
                            history.append("file \(name)")
                        } else if (Part3bFiles.frames[name] ?? 0) >= 16_000 {
                            emptyOfASecond = true
                        }
                        pending.removeAll { $0 == name }
                        last = name
                    }
                    index += 1
                    nextFile()
                }
            case .clear:
                history = []
                pending = []
                last = nil
            case .endWait:
                let w = waits.removeFirst()
                if iconWarning == w { iconWarning = nil }
                if pillWarning == w { pillWarning = nil; pill = .idle }
            }
        }

        var restingIcon: StatusVisual { standing || iconWarning != nil ? .blocked : .idle }
        var showsFailure: Bool { standing || iconWarning != nil }
    }

    /// Plays one step on the cycle, the way the app, the monitor and the
    /// model would.
    private func play(_ step: Step, _ cycle: DictationCycle, _ app: App, _ model: Model) {
        switch step {
        case .click: cycle.transcribeAgain()
        case .press:
            app.samples = [Float](repeating: 0, count: Self.dictationFrames)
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
        case .answerText, .answerEmpty, .answerFailure:
            // A cycle that asked fewer transcriptions than the table fails on
            // the check below instead of taking the test process down.
            guard !app.held.isEmpty, let job = model.jobs.first else { return }
            let head = app.held.removeFirst()
            let text: String
            switch job {
            case .take(let id): text = "take \(id)"
            case .file(let name):
                text = "file \(name)"
                if step == .answerText { app.answeredText.insert(name) } else { app.answeredText.remove(name) }
            }
            switch step {
            case .answerText: head.done.resume(returning: .success((text, 1)))
            case .answerEmpty: head.done.resume(returning: .success(("", 1)))
            default: head.done.resume(returning: .failure(TranscriptionFailure(reason: "whisper returned -3")))
            }
        case .clear:
            // What `clearHistory` does once confirmed: the history, `last.wav`
            // and every file in `pending/`, the one transcribed again included.
            app.history = []
            app.pending = []
            app.last = nil
        case .endWait:
            guard !app.waits.isEmpty else { return }
            app.waits.removeFirst().resume()
        }
    }

    /// What each held transcription is, by its sample count.
    private func jobs(_ app: App) -> [Model.Job] {
        app.held.map { held in
            if let name = Self.frames.first(where: { $0.value == held.samples })?.key { return .file(name) }
            return .take(-1)
        }
    }

    private func sameJobs(_ app: App, _ model: Model) -> Bool {
        let asked = jobs(app)
        guard asked.count == model.jobs.count else { return false }
        return zip(asked, model.jobs).allSatisfy { a, m in
            switch (a, m) {
            case (.file(let x), .file(let y)): x == y
            case (.take, .take): true
            default: false
            }
        }
    }

    /// The app against the table, after one step.
    private func check(_ app: App, _ cycle: DictationCycle, _ model: Model) -> String? {
        if app.pill != model.pill { return "pill \(app.pill), table says \(model.pill)" }
        if cycle.isTranscribing != (model.take != nil) { return "dictation transcribing \(cycle.isTranscribing)" }
        if cycle.transcribingAgain != (model.queue != nil) { return "transcribing again \(cycle.transcribingAgain)" }
        if app.recording != (model.recording != nil) { return "recording \(app.recording)" }
        if !sameJobs(app, model) { return "model asked \(jobs(app)), table says \(model.jobs)" }
        if cycle.showsFailure != model.showsFailure { return "showsFailure \(cycle.showsFailure)" }
        if app.waits.count != model.waits.count { return "open waits \(app.waits.count), table says \(model.waits.count)" }
        if model.recording == nil, model.take == nil, app.icon != model.restingIcon {
            return "icon at rest \(app.icon), table says \(model.restingIcon)"
        }
        if app.history != model.history { return "history \(app.history), table says \(model.history)" }
        if app.inserts != model.inserts { return "inserts \(app.inserts), table says \(model.inserts)" }
        if app.pending != model.pending { return "pending/ \(app.pending), table says \(model.pending)" }
        if app.last != model.last { return "last.wav \(String(describing: app.last)), table says \(String(describing: model.last))" }
        if !app.promotedWithoutText.isEmpty { return "left pending/ before its text was in the history: \(app.promotedWithoutText)" }
        if app.discardTones != model.discards || app.cancels != model.discards {
            return "discards \(app.discardTones)/\(app.cancels), table says \(model.discards)"
        }
        return nil
    }

    /// Every sequence of up to `depth` steps, each followed by the way out
    /// (release, every transcription answered with text, every wait ended),
    /// checked after every step against the table. Once everything is over,
    /// two rules that do not lean on the table: no pill left saying it
    /// records or transcribes, and no text in the history twice.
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
                let expected = replay
                if case .endWait = step { endedWaits += 1 }
                let ended = endedWaits
                var n = 0
                while n < 10_000, app.held.count != expected.jobs.count
                        || cycle.isTranscribing != (expected.take != nil)
                        || cycle.transcribingAgain != (expected.queue != nil)
                        || app.waits.count != expected.waits.count
                        || app.waitsOver != ended {
                    await Task.yield()
                    n += 1
                }
                await quiet(app)
                if !failed, let why = check(app, cycle, replay) {
                    failures.append("\(trace.map(\.description).joined(separator: " ")): \(why)")
                    failed = true
                }
            }
            for step in prefix { await run(step) }
            if replay.recording != nil { await run(.release) }
            var guardTurns = 0
            while !replay.jobs.isEmpty && guardTurns < 10 { await run(.answerText); guardTurns += 1 }
            while !replay.waits.isEmpty { await run(.endWait) }
            if !failed {
                let way = trace.map(\.description).joined(separator: " ")
                if [.recording, .latched, .transcribing].contains(app.pill) {
                    failures.append("\(way): the pill is left \(app.pill) with everything over")
                } else if Set(app.history).count != app.history.count {
                    failures.append("\(way): a text twice in the history \(app.history)")
                }
            }
            // Nothing left open: a hung continuation would leak a task.
            for h in app.held { h.done.resume(returning: .success(("", 1))) }
            app.held = []
            for w in app.waits { w.resume() }
            if failures.count > 20 { break }
        }
        return (sequences, failures)
    }

    @Test("every sequence of up to five steps of the queue and a dictation keeps what was said, moves no audio before its text, and agrees with the table",
          .timeLimit(.minutes(2)))
    func everyShortSequenceWithTheQueue() async {
        let (sequences, failures) = await explore(depth: 5)
        #expect(sequences > 4_500, "the enumeration shrank: \(sequences)")
        #expect(failures.isEmpty, "\(failures.count) of \(sequences):\n\(failures.joined(separator: "\n"))")
    }

    // MARK: - Question 5: what the reader takes from disk

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-audit-3b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The offset of the `data` chunk's size in a file `AVAudioFile` wrote.
    private func dataSizeOffset(_ bytes: Data) throws -> Int {
        let marker = Data("data".utf8)
        let range = try #require(bytes.range(of: marker, in: 12..<bytes.count))
        return range.upperBound - bytes.startIndex
    }

    /// A file whose header the repair could not write back: both sizes at
    /// zero, as `AVAudioFile` leaves them until it closes, and as a file
    /// that went into `pending/` "as it is" keeps them (part 3).
    @Test("a file whose sizes are still zero is read whole, sample for sample")
    func zeroSizesAreReadWhole() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = KeptAudio(folder: folder)
        let url = kept.pendingFolder.appendingPathComponent("20261221-211305.wav")
        try TestWAV.write(to: url, frames: 16_000)
        let expected = try TestWAV.samples(at: url)
        var bytes = try Data(contentsOf: url)
        let at = try dataSizeOffset(bytes)
        bytes.replaceSubrange(4..<8, with: Data(count: 4))
        bytes.replaceSubrange(at..<(at + 4), with: Data(count: 4))
        try bytes.write(to: url)

        let read = try await kept.samples(of: url).get()
        #expect(read.count == 16_000)
        #expect(read == expected)
    }

    /// A file cut short after its header was written, as a disk that fills
    /// mid-dictation leaves it: what is on disk is read, and no more.
    @Test("a file shorter than its declared size is read up to what is on disk")
    func shortFileReadsWhatIsThere() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = KeptAudio(folder: folder)
        let url = kept.pendingFolder.appendingPathComponent("20261221-211305.wav")
        try TestWAV.write(to: url, frames: 16_000)
        let expected = try TestWAV.samples(at: url)
        let bytes = try Data(contentsOf: url)
        try Data(bytes.prefix(bytes.count - 2_000)).write(to: url)

        let read = try await kept.samples(of: url).get()
        #expect(read.count == 15_000)
        #expect(read == Array(expected.prefix(15_000)))
    }
}
