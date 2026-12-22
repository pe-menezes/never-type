import Foundation
import Testing
@testable import NeverTypeCore

@Suite("Transcription session lifetime")
struct TranscriptionSessionTests {
    @Test("a second trigger waits until the pending result is delivered")
    func waitsForDelivery() throws {
        var session = TranscriptionSession()
        let started = session.begin()
        let first = try #require(started)
        let decision = DictationAttempt.decide(
            microphone: .authorized, accessibilityAuthorized: true,
            isTranscribing: session.isTranscribing)
        #expect(decision == .waitForTranscription)
        #expect(!decision.startsRecording)
        let overlapping = session.begin()
        #expect(overlapping == nil, "a second inference cannot replace the first")
        #expect(session.accepts(first), "the progress ring still belongs to the pending inference")

        let finished = session.finish(first)
        #expect(finished)
        #expect(DictationAttempt.decide(
            microphone: .authorized, accessibilityAuthorized: true,
            isTranscribing: session.isTranscribing).startsRecording)
    }

    @Test("late progress and duplicate completion cannot affect the next dictation")
    func ignoresLateCallbacks() throws {
        var session = TranscriptionSession()
        let started = session.begin()
        let first = try #require(started)
        session.finish(first)
        #expect(!session.accepts(first), "the finished ring must not receive late progress")

        let restarted = session.begin()
        let second = try #require(restarted)
        #expect(!session.accepts(first), "old progress cannot fill the new ring")
        let staleCompletion = session.finish(first)
        #expect(!staleCompletion, "old completion cannot end the new inference")
        #expect(session.accepts(second))
        #expect(session.isTranscribing)
        let finished = session.finish(second)
        #expect(finished)
        #expect(!session.isTranscribing)
    }

    /// The session moved into `DictationCycle`, and its four guards are held
    /// there by behavior (`DictationCycleTests`): a press while transcribing
    /// only says to wait (`pressDuringTranscription`), a release during it
    /// starts no second one (`releaseDuringTranscription`), and progress from
    /// an older session reaches neither the pill nor the session running
    /// (`staleProgressIsDropped`). What stays here is that the app keeps no
    /// session of its own beside the cycle's, and asks the cycle wherever it
    /// needs to know whether a transcription is running.
    @Test("the app guards recording, progress and completion with the session")
    func appUsesSession() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/NeverType/main.swift"),
                                encoding: .utf8)
        #expect(!source.contains("TranscriptionSession"),
                "a second session in the app would answer \"transcribing\" on its own")
        let reads = source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") && $0.contains("isTranscribing") }
        // Since part 3, Clear History and the menu ask too: the
        // `recording.wav` of a dictation being transcribed is that dictation.
        #expect(reads == [
            "let dictating = recorder.isRecording || cycle.isTranscribing",
            "transcribing: cycle.isTranscribing, model: modelState,",
            "keptFiles: keptAudio.holdsAudio(includingRecording: !(recorder.isRecording || cycle.isTranscribing))",
            // Part 3b: the menu greys "Transcribe Again" during a dictation.
            "dictating: recorder.isRecording || cycle.isTranscribing,",
            "guard !recorder.isRecording, !cycle.isTranscribing else {",
            "|| self.cycle.isTranscribing",
        ], "the icon rule, the update check, Clear History and the menu ask the cycle: \(reads)")
    }
}
