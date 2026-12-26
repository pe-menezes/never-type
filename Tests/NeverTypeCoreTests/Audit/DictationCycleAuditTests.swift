import Foundation
import Testing
@testable import NeverTypeCore

/// Audit probe for never-type-nucleo, part 1 (2026-12-21).
///
/// The reasoning (contract, regression that breaks it, why the existing test
/// misses it) is in `.vibeflow/audits/never-type-nucleo-1-audit.md`, a work
/// report git ignores. No clock: the fake answers at once, and the waits are
/// bounded by turns.
@Suite("Dictation cycle, part 1 audit")
@MainActor
struct DictationCycleAuditTests {

    /// Only what this probe compares: the answers to the monitor, the takes
    /// handed to the transcription, the text delivered, the icon calls.
    private enum Step: Equatable {
        case returned(Bool)
        case transcribe(samples: Int)
        case history(String)
        case insert(String)
        case draw(StatusVisual)
        case settle
        case wait
    }

    @MainActor
    private final class App: DictationSurroundings {
        var steps: [Step] = []
        var recording = false
        var samples: [Float] = []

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
        func drawIcon(_ visual: StatusVisual) { steps.append(.draw(visual)) }
        func settleIconAtRest() { steps.append(.settle) }
        func writeLog(_ line: String) {}
        func presentAccessibilityAlert() {}
        func askMicrophoneAgain() {}
        func presentMicrophoneWaitingAlert() {}
        func presentMicrophoneAlert() {}
        func presentModelAlert() {}
        func appsUsingTheMicrophone() async -> [String] { [] }
        func presentMicrophoneStuckAlert(apps: [String]) {}
        func startRecording() throws { recording = true }
        func stopRecording() -> RecordingEnd? {
            recording = false
            return RecordingEnd(file: .complete, errored: false, samples: samples.count)
        }
        func keepRecording(_ file: RecordingEnd.File, as place: KeptAudio.Place) -> String? { nil }
        func cancelRecording() { recording = false }
        func pauseMedia() -> MediaPause.Start { .nothingPlaying }
        func resumeMedia() async -> MediaPause.End { .nothingToResume }
        func playStartTone() {}
        func playStopTone() {}
        func playLatchTone() {}
        func playDiscardTone() {}
        func showPill() {}
        func hidePill() {}
        func pillTranscribing() {}
        func pillLatched() {}
        func pillFailed() {}
        func pillProgress(percent: Int) {}

        /// The text says which take it came from, so a cycle that hands the
        /// transcription an older take, or delivers a result twice, shows it.
        func transcribe(_ samples: [Float], prompt: String?,
                        onProgress: @escaping @Sendable (Int) -> Void) async
            -> Result<(text: String, ms: Int), TranscriptionFailure> {
            steps.append(.transcribe(samples: samples.count))
            return .success(("take of \(samples.count)", 100))
        }
        func applyReplacements(to text: String) -> String { text }
        func addToHistory(_ text: String) -> Bool { steps.append(.history(text)); return true }
        func insert(_ text: String) -> TextInjector.Outcome {
            steps.append(.insert(text))
            return .inserted
        }
        func waitBeforeSettling() async { steps.append(.wait) }
        // Members added in part 3b, only so this fake compiles: the audit
        // never clicks "Transcribe Again".
        func pendingAudioOldestFirst() -> [URL] { [] }
        func loadPendingAudio(_ url: URL) async -> Result<[Float], TranscriptionFailure> {
            .failure(TranscriptionFailure(reason: "not in this audit"))
        }
        func pendingAudioExists(_ url: URL) -> Bool { false }
        func promotePendingAudio(_ url: URL) -> String? { nil }
    }

    private func turns(until condition: () -> Bool) async {
        var n = 0
        while !condition() && n < 10_000 {
            await Task.yield()
            n += 1
        }
    }

    private func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }

    private func insertions(_ app: App) -> Int {
        app.steps.filter { if case .insert = $0 { return true } else { return false } }.count
    }

    /// One dictation from the key to the text, as a person does it, waiting
    /// on this dictation's own insertion, never on an earlier one.
    private func dictate(_ samples: Int, _ cycle: DictationCycle, _ app: App) async {
        let before = insertions(app)
        app.samples = [Float](repeating: 0, count: samples)
        app.steps.append(.returned(cycle.handle(.pressed)))
        app.steps.append(.returned(cycle.handle(.released)))
        await turns { insertions(app) > before }
        await drain()
    }

    /// Several dictations in a row, each from the press: every press records,
    /// every take reaches the transcription once, and every text is delivered
    /// once, its own, in order, the same text said twice in a row included.
    /// The tests of the cycle take one event or one release at a time, and
    /// none of them checks a second delivery of the same text.
    @Test("dictations in a row: each press records, each take is transcribed and delivered once, its own")
    func dictationsInARow() async {
        let app = App()
        let cycle = DictationCycle(surroundings: app)
        for take in [16_000, 24_000, 24_000] {
            await dictate(take, cycle, app)
        }
        let expected: [Step] = [16_000, 24_000, 24_000].flatMap { take -> [Step] in
            [.draw(.recording), .returned(true), .settle, .returned(true),
             .transcribe(samples: take), .settle,
             .history("take of \(take)"), .insert("take of \(take)")]
        }
        #expect(app.steps == expected, "\(app.steps)")
        #expect(!cycle.isTranscribing)
    }
}
