import AVFoundation
import Foundation
import Testing
@testable import NeverTypeCore

/// Audit probes for never-type-nucleo, part 3 (2026-12-22).
///
/// The reasoning for each case (contract, regression that breaks it, why the
/// executor's tests miss it) is in `.vibeflow/audits/never-type-nucleo-3-audit.md`,
/// a file git ignores. Every case works in its own temporary folder; none
/// touches the app's Application Support, and none waits on a clock.
@Suite("Kept audio, part 3 audit")
struct KeptAudioPart3AuditTests {

    private static let utc = TimeZone(identifier: "UTC")!
    /// The date of the dictation's last write, the same second as the audio
    /// already waiting in `pending/`, so every new name collides with it.
    private static let written = ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z")!
    private static let taken = "20261221-211305.wav"

    private struct Refused: Error {}

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-audit3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: - Audio helpers, independent of the code under test

    private static func tone(frames: Int, phase: Double) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: AudioSpec.processing,
                                                   frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channel = try #require(buffer.floatChannelData)[0]
        for i in 0..<frames { channel[i] = Float(sin((Double(i) + phase) * 0.03) * 0.4) }
        return buffer
    }

    private static func writeWAV(to url: URL, frames: Int, phase: Double) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let file = try AVAudioFile(forWriting: url, settings: AudioSpec.fileSettings)
        if frames > 0 { try file.write(from: tone(frames: frames, phase: phase)) }
    }

    /// Every sample `AVAudioFile` reads, after the header is put right on a
    /// copy: the audio a file holds, whatever state its header is in.
    private static func audio(in url: URL) throws -> [Float] {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-audit3-read-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: url, to: copy)
        _ = try WAVHeader.repair(at: copy)
        let file = try AVAudioFile(forReading: copy)
        guard file.length > 0 else { return [] }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// What the file looks like when the app dies with it open: the audio is
    /// there, and the two sizes `AVAudioFile` writes on closing are zero.
    private static func zeroSizes(at url: URL) throws {
        var bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: Data("data".utf8), in: 12..<bytes.count))
        bytes.replaceSubrange(range.upperBound..<(range.upperBound + 4), with: Data(count: 4))
        bytes.replaceSubrange(4..<8, with: Data(count: 4))
        try bytes.write(to: url)
    }

    /// Compared as a value, so a failure prints the label and not the samples.
    private static func same<T: Equatable>(_ a: T, _ b: T) -> Bool { a == b }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// A real `AVAudioFile` that refuses every write from the `failingFrom`-th
    /// on: a disk that fills up. Releasing it closes the file, as in the app.
    private final class FillingDisk: AudioFileWriting {
        let file: AVAudioFile
        let failingFrom: Int
        var writes = 0
        init(_ url: URL, failingFrom: Int) throws {
            file = try AVAudioFile(forWriting: url, settings: AudioSpec.fileSettings)
            self.failingFrom = failingFrom
        }
        func write(from buffer: AVAudioPCMBuffer) throws {
            writes += 1
            if writes >= failingFrom { throw Refused() }
            try file.write(from: buffer)
        }
    }

    // MARK: - The life of an audio, with the app dying between any two steps

    /// Where the app dies. The disk between "the release", "the transcription
    /// running" and "the text in the history" is the same closed
    /// `recording.wav`, so those three are one point here.
    enum Death: String, CaseIterable {
        case beforeTheFileOpens
        case midRecording
        case beforeTheAudioIsKept
        case afterTheDictationEnded
    }

    enum Outcome: String, CaseIterable {
        case text, empty, failure
        var place: KeptAudio.Place { self == .failure ? .pending : .last }
    }

    /// What the disk refuses, in this launch and the next one.
    enum Refusal: String, CaseIterable {
        case nothing, move, replace, repair, remove
    }

    /// What the recording wrote: speech, no sample at all, or speech on a
    /// disk that fills up at the second write or at the first.
    enum Recording: String, CaseIterable {
        case speech, silence, fullAtTheSecondWrite, fullAtTheFirstWrite
    }

    private static func kept(_ folder: URL, refusing refusal: Refusal) -> KeptAudio {
        let refuseMove: KeptAudio.Move = { _, _ in throw Refused() }
        let refuseRemove: KeptAudio.Remove = { _ in throw Refused() }
        let refuseRepair: KeptAudio.Repair = { _ in throw Refused() }
        let realRepair: KeptAudio.Repair = { try WAVHeader.repair(at: $0) }
        return KeptAudio(folder: folder,
                         move: refusal == .move ? refuseMove : KeptAudio.defaultMove,
                         replace: refusal == .replace ? refuseMove : KeptAudio.defaultReplace,
                         remove: refusal == .remove ? refuseRemove : KeptAudio.defaultRemove,
                         repair: refusal == .repair ? refuseRepair : realRepair,
                         now: { Date(timeIntervalSince1970: 0) },
                         timeZone: utc)
    }

    /// The contract table, written as where the dictation's audio is after the
    /// next launch's recovery: the place, and nothing else of the person's
    /// changed.
    enum Place: Equatable {
        case nowhere, recordingWAV, last, pending
        /// A file whose header cannot be read may or may not hold audio: in
        /// `last.wav`'s place it may go in or leave the earlier one (finding L1
        /// of the audit names the choice; this probe does not make it).
        case lastOrTheEarlierOne
    }

    private static func expectedPlace(death: Death, outcome: Outcome, refusal: Refusal,
                                      hasAudio: Bool) -> Place {
        // A file with no sample keeps nothing, but only a header that can be
        // read says the file has no sample. One that cannot is kept as it is.
        let knownEmpty = !hasAudio && refusal != .repair
        switch death {
        case .beforeTheFileOpens:
            return .nowhere
        case .midRecording, .beforeTheAudioIsKept:
            // At launch, recording.wav goes to pending/; a file with no
            // sample is removed; a move the disk refuses leaves it.
            if knownEmpty { return refusal == .remove ? .recordingWAV : .nowhere }
            return refusal == .move ? .recordingWAV : .pending
        case .afterTheDictationEnded:
            if knownEmpty { return refusal == .remove ? .recordingWAV : .nowhere }
            switch outcome.place {
            case .last:
                if !hasAudio { return .lastOrTheEarlierOne }
                // A rename to last.wav that fails leaves recording.wav, and
                // the next launch takes it to pending/: one copy too many.
                return refusal == .replace ? .pending : .last
            case .pending:
                return refusal == .move ? .recordingWAV : .pending
            }
        }
    }

    /// One dictation through the sink and the kept audio, stopped where the
    /// app dies, then the next launch's recovery and the next dictation's
    /// start. The oracle is the contract table, `expectedPlace`, plus three
    /// rules that hold in every case: nothing already in `pending/` changes,
    /// the earlier `last.wav` changes only when this audio replaces it, and the
    /// audio found is the audio the file was written with.
    private func live(death: Death, outcome: Outcome, refusal: Refusal, recording: Recording) throws {
        let label = "\(death.rawValue) × \(outcome.rawValue) × refusing \(refusal.rawValue) × \(recording.rawValue)"
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = Self.kept(folder, refusing: refusal)

        // The person's audio already on disk.
        try Self.writeWAV(to: kept.lastURL, frames: 800, phase: 7)
        let earlierLast = try Data(contentsOf: kept.lastURL)
        let waiting = kept.pendingFolder.appendingPathComponent(Self.taken)
        try Self.writeWAV(to: waiting, frames: 400, phase: 11)
        let earlierWaiting = try Data(contentsOf: waiting)

        var fileAudio: [Float] = []
        var end: RecordingEnd?
        if death != .beforeTheFileOpens {
            let open: RecordingSink.Open
            switch recording {
            case .fullAtTheSecondWrite: open = { try FillingDisk($0, failingFrom: 2) }
            case .fullAtTheFirstWrite: open = { try FillingDisk($0, failingFrom: 1) }
            case .speech, .silence: open = { try AVAudioFile(forWriting: $0, settings: AudioSpec.fileSettings) }
            }
            let sink = RecordingSink(destination: kept.recordingURL, makeRoom: { kept.makeRoom() }, open: open)
            _ = try sink.begin(inputFormat: AudioSpec.processing)
            if recording != .silence {
                for i in 0..<3 { _ = sink.append(try Self.tone(frames: 1_600, phase: Double(i) * 1_600)) }
            }
            end = sink.finish().end
            fileAudio = try Self.audio(in: kept.recordingURL)
            if recording == .speech || recording == .silence {
                #expect(fileAudio.count == sink.samples.count, "\(label): the file holds as many samples as memory")
            }
            // Only a file still open when the app dies has its sizes at zero:
            // one the disk refused was released, and closed, at the refusal.
            if death == .midRecording, recording == .speech || recording == .silence {
                try Self.zeroSizes(at: kept.recordingURL)
            }
            try FileManager.default.setAttributes([.modificationDate: Self.written],
                                                  ofItemAtPath: kept.recordingURL.path)
        }
        let closedBytes = FileManager.default.contents(atPath: kept.recordingURL.path)
        let hasAudio = !fileAudio.isEmpty

        if death == .afterTheDictationEnded, let end {
            _ = kept.keep(end.file, as: outcome.place)
        }

        // The next launch.
        let atLaunch = FileManager.default.fileExists(atPath: kept.recordingURL.path)
        let line = kept.recover()
        #expect((line != nil) == atLaunch, "\(label): the recovery speaks when, and only when, there was a recording.wav")

        // Where the dictation's audio is.
        let expected = Self.expectedPlace(death: death, outcome: outcome, refusal: refusal, hasAudio: hasAudio)
        let pending = Self.names(in: kept.pendingFolder)
        let newPending = pending.filter { $0 != Self.taken }
        let recordingLeft = FileManager.default.fileExists(atPath: kept.recordingURL.path)
        let lastNow = try Data(contentsOf: kept.lastURL)

        #expect(try Data(contentsOf: waiting) == earlierWaiting, "\(label): the audio already waiting is untouched")
        #expect(Set(Self.names(in: folder)).isSubset(of: ["last.wav", "pending", "recording.wav"]),
                "\(label): nothing else appears: \(Self.names(in: folder))")

        switch expected {
        case .nowhere:
            #expect(newPending.isEmpty, "\(label): nothing new in pending/: \(newPending)")
            #expect(!recordingLeft, "\(label): no recording.wav is left")
            #expect(lastNow == earlierLast, "\(label): the earlier last.wav stays")
        case .recordingWAV:
            #expect(newPending.isEmpty, "\(label): nothing new in pending/: \(newPending)")
            #expect(recordingLeft, "\(label): the audio stays as recording.wav")
            if recordingLeft { #expect(try Self.same(Self.audio(in: kept.recordingURL), fileAudio), "\(label): its audio") }
            #expect(lastNow == earlierLast, "\(label): the earlier last.wav stays")
        case .lastOrTheEarlierOne:
            #expect(newPending.isEmpty, "\(label): nothing new in pending/: \(newPending)")
            #expect(!recordingLeft, "\(label): no recording.wav is left")
            #expect(try lastNow == earlierLast || Self.same(Self.audio(in: kept.lastURL), fileAudio),
                    "\(label): last.wav is the earlier one or this recording, nothing else")
        case .last:
            #expect(newPending.isEmpty, "\(label): nothing new in pending/: \(newPending)")
            #expect(!recordingLeft, "\(label): no recording.wav is left")
            #expect(try Self.same(Self.audio(in: kept.lastURL), fileAudio), "\(label): last.wav is this audio")
        case .pending:
            #expect(newPending == ["20261221-211305-2.wav"], "\(label): one new name, by the date, suffixed: \(newPending)")
            #expect(!recordingLeft, "\(label): no recording.wav is left")
            #expect(lastNow == earlierLast, "\(label): the earlier last.wav stays")
            if let name = newPending.first {
                let url = kept.pendingFolder.appendingPathComponent(name)
                #expect(try Self.same(Self.audio(in: url), fileAudio), "\(label): pending/ holds this audio")
                #expect(Self.modified(url) == Self.written, "\(label): with its date of last write")
                if refusal == .repair {
                    #expect(FileManager.default.contents(atPath: url.path) == closedBytes,
                            "\(label): a repair that fails moves the file as it is")
                } else {
                    #expect(try AVAudioFile(forReading: url).length == AVAudioFramePosition(fileAudio.count),
                            "\(label): and its header says so")
                }
            }
        }

        // The next dictation never writes over a recording.wav still there.
        if recordingLeft {
            let before = try Data(contentsOf: kept.recordingURL)
            let next = RecordingSink(destination: kept.recordingURL, makeRoom: { kept.makeRoom() })
            _ = try next.begin(inputFormat: AudioSpec.processing)
            _ = next.append(try Self.tone(frames: 1_600, phase: 99))
            next.discard()
            _ = next.finish()
            #expect(try Data(contentsOf: kept.recordingURL) == before,
                    "\(label): the next dictation leaves the recording.wav in the way as it was")
        }
    }

    @Test("an audio is where the table says after the app dies at any step, with any refusal")
    func everyDeathEveryRefusal() throws {
        var cases = 0
        for death in Death.allCases {
            let outcomes: [Outcome] = death == .afterTheDictationEnded ? Outcome.allCases : [.failure]
            for outcome in outcomes {
                for refusal in Refusal.allCases {
                    for recording in Recording.allCases {
                        try live(death: death, outcome: outcome, refusal: refusal, recording: recording)
                        cases += 1
                    }
                }
            }
        }
        #expect(cases == 120)
    }

    // MARK: - The next dictation starts clean

    /// The real converter, refusing its first call only.
    private final class FirstCallRefused: AudioConverting {
        let real: Resampler
        var calls = 0
        init(_ format: AVAudioFormat) throws { real = try Resampler(inputFormat: format) }
        func convert(_ input: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer] {
            calls += 1
            if calls == 1 { throw AudioError.conversionFailed("refused by the audit") }
            return try real.convert(input)
        }
        func drain() throws -> [AVAudioPCMBuffer] { try real.drain() }
    }

    enum FirstTrouble: String, CaseIterable { case fileFullMidway, fileDoesNotOpen, conversion }

    /// One sink, as in the app, for two dictations: the first one has a
    /// trouble, the second has none, or finds an older recording.wav in its
    /// way that cannot move. Oracle: the second's end says only what happened
    /// to the second, so a file of the first never reads as this one's and an
    /// error of the first never makes this one fail.
    @Test("after a dictation with a trouble, the next one's end says only what happened to it",
          arguments: FirstTrouble.allCases, [true, false])
    func nextDictationStartsClean(first: FirstTrouble, secondHasRoom: Bool) throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        var dictation = 0
        let sink = RecordingSink(
            destination: url,
            makeRoom: { dictation == 1 || secondHasRoom ? (true, nil) : (false, "in the way") },
            open: { url in
                if dictation == 1, first == .fileFullMidway { return try FillingDisk(url, failingFrom: 2) }
                if dictation == 1, first == .fileDoesNotOpen { throw Refused() }
                return try AVAudioFile(forWriting: url, settings: AudioSpec.fileSettings)
            },
            converter: { format in
                if dictation == 1, first == .conversion { return try FirstCallRefused(format) }
                return try Resampler(inputFormat: format)
            })

        dictation = 1
        _ = try sink.begin(inputFormat: AudioSpec.processing)
        for i in 0..<3 { _ = sink.append(try Self.tone(frames: 1_600, phase: Double(i) * 1_600)) }
        let firstEnd = try #require(sink.finish().end)
        #expect(firstEnd.errored, "\(first): the first dictation had its trouble")
        if !secondHasRoom {
            // What a recording.wav that could not move looks like to the second.
            try? FileManager.default.removeItem(at: url)
            try Self.writeWAV(to: url, frames: 400, phase: 5)
        }
        let inTheWay = FileManager.default.contents(atPath: url.path)

        dictation = 2
        _ = try sink.begin(inputFormat: AudioSpec.processing)
        _ = sink.append(try Self.tone(frames: 1_600, phase: 42))
        let secondEnd = try #require(sink.finish().end)
        #expect(secondEnd == RecordingEnd(file: secondHasRoom ? .complete : .none, errored: false,
                                          samples: sink.samples.count),
                "\(first), room \(secondHasRoom): \(secondEnd)")
        #expect(sink.samples.count >= 1_600, "the second dictation's samples are all there")
        if !secondHasRoom {
            #expect(FileManager.default.contents(atPath: url.path) == inTheWay, "the file in the way is untouched")
        }
    }

    // MARK: - The way to delete it

    /// The menu offers "Clear History…" from `holdsAudio`: audio waiting in
    /// `pending/` alone is enough, and a file the app did not name is not.
    @Test("audio waiting in pending/ alone keeps the way to delete it, and a stranger's file does not")
    func pendingAloneHoldsAudio() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = Self.kept(folder, refusing: .nothing)
        try FileManager.default.createDirectory(at: kept.pendingFolder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: kept.pendingFolder.appendingPathComponent("notes.wav"))
        #expect(!kept.holdsAudio(includingRecording: true), "a stranger's file is not the person's audio")

        try Self.writeWAV(to: kept.pendingFolder.appendingPathComponent(Self.taken), frames: 400, phase: 3)
        #expect(kept.holdsAudio(includingRecording: false))
        #expect(kept.holdsAudio(includingRecording: true))

        #expect(kept.clear(includingRecording: false).isEmpty)
        #expect(!kept.holdsAudio(includingRecording: true))
        #expect(Self.names(in: kept.pendingFolder) == ["notes.wav"])
    }
}
