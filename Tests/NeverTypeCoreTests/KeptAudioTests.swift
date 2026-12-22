import AVFoundation
import Foundation
import Testing
@testable import NeverTypeCore

/// A WAV written by the same `AVAudioFile` and settings the recorder uses, and
/// read back the same way, so a test compares the audio sample by sample.
enum TestWAV {
    /// `frames` of a tone, in `AudioSpec.fileSettings`. The file is closed when
    /// this returns: `AVAudioFile` writes the sizes when it goes away.
    static func write(to url: URL, frames: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let file = try AVAudioFile(forWriting: url, settings: AudioSpec.fileSettings)
        guard frames > 0 else { return }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: AudioSpec.processing,
                                                   frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channel = try #require(buffer.floatChannelData)[0]
        for i in 0..<frames { channel[i] = Float(sin(Double(i) * 0.05) * 0.4) }
        try file.write(from: buffer)
    }

    /// Every sample `AVAudioFile` reads from the file, in its processing format.
    static func samples(at url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// The offset of the `data` chunk's size field, found by its id: the
    /// test does not share the code under test's walk.
    static func dataSizeOffset(in bytes: Data) throws -> Int {
        let id = Data("data".utf8)
        let range = try #require(bytes.range(of: id, in: 12..<bytes.count))
        return range.upperBound
    }

    /// What the file looks like when the app dies mid-dictation: the audio is
    /// all there, and the sizes `AVAudioFile` writes on closing are not.
    static func zeroSizes(at url: URL, riff: Bool = true) throws {
        var bytes = try Data(contentsOf: url)
        let data = try dataSizeOffset(in: bytes)
        bytes.replaceSubrange(data..<(data + 4), with: Data(count: 4))
        if riff { bytes.replaceSubrange(4..<8, with: Data(count: 4)) }
        try bytes.write(to: url)
    }

    static func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    static func modified(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}

private struct Refused: Error, CustomStringConvertible {
    var description: String { "refused by the test" }
}

/// The header of a recording the app did not get to close.
@Suite("WAV header repair")
struct WAVHeaderTests {

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-wav-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The measured case of 2026-12-21: the app ended mid-recording leaves the
    /// whole audio with `data` at zero, and `AVAudioFile` opens it with 0 frames.
    @Test("a file with its sizes at zero gets them back, byte for byte, and its audio sample for sample")
    func zeroedSizesComeBack() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 16_000)
        let closed = try Data(contentsOf: url)
        let audio = try TestWAV.samples(at: url)
        #expect(audio.count == 16_000)

        try TestWAV.zeroSizes(at: url, riff: false)
        #expect(try AVAudioFile(forReading: url).length == 0, "the file has to look like the crash")
        try TestWAV.zeroSizes(at: url)
        let written = try #require(ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z"))
        try TestWAV.setModified(url, written)

        #expect(try WAVHeader.repair(at: url) == .repaired(frames: 16_000))
        #expect(try Data(contentsOf: url) == closed, "the repaired file is the one AVAudioFile closes")
        #expect(try TestWAV.samples(at: url) == audio, "every sample reads back the same")
        #expect(try TestWAV.modified(url) == written, "the repair gives back the date of the last write")
    }

    @Test("only the data size at zero is repaired the same way")
    func onlyDataAtZero() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 8_000)
        let closed = try Data(contentsOf: url)
        try TestWAV.zeroSizes(at: url, riff: false)

        #expect(try WAVHeader.repair(at: url) == .repaired(frames: 8_000))
        #expect(try Data(contentsOf: url) == closed)
    }

    /// A file already right is not touched: not one byte, not its date.
    @Test("a file already right is left alone, its date included")
    func rightFileIsLeftAlone() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("last.wav")
        try TestWAV.write(to: url, frames: 4_000)
        let closed = try Data(contentsOf: url)
        // Read-only: a write would throw, so `.unchanged` is also proof that
        // nothing tried to write.
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        #expect(try WAVHeader.repair(at: url) == .unchanged(frames: 4_000))
        #expect(try Data(contentsOf: url) == closed)
    }

    /// A crash can stop in the middle of a sample. The size is rounded down to
    /// whole samples; the RIFF size is still the file minus 8.
    @Test("a stray byte past the last whole sample is left out of data, not of RIFF")
    func halfSampleIsRoundedDown() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 1_000)
        let audio = try TestWAV.samples(at: url)
        var bytes = try Data(contentsOf: url)
        bytes.append(0x7f)
        try bytes.write(to: url)
        try TestWAV.zeroSizes(at: url)

        #expect(try WAVHeader.repair(at: url) == .repaired(frames: 1_000))
        let repaired = try Data(contentsOf: url)
        let riff = repaired[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(Int(UInt32(littleEndian: riff)) == repaired.count - 8)
        // AVAudioFile reads whole frames either way, so the size itself is
        // what tells a rounded header from one that counts the stray byte.
        let at = try TestWAV.dataSizeOffset(in: repaired)
        let data = repaired[at..<(at + 4)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        #expect(Int(UInt32(littleEndian: data)) == 1_000 * 2, "1000 frames of 16-bit mono, the stray byte left out")
        #expect(try TestWAV.samples(at: url) == audio)
    }

    /// The walk goes chunk by chunk until `data`, with odd sizes padded: a
    /// fixed offset of 36 or 40 would write over the extra chunk.
    @Test("the data chunk is found by walking the chunks, wherever it is")
    func dataIsFoundByWalking() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 2_000)
        let audio = try TestWAV.samples(at: url)
        var bytes = try Data(contentsOf: url)
        // An odd-sized chunk right after WAVE, with its pad byte.
        var extra = Data("JUNK".utf8)
        extra.append(contentsOf: [3, 0, 0, 0, 1, 2, 3, 0])
        bytes.insert(contentsOf: extra, at: 12)
        try bytes.write(to: url)
        try TestWAV.zeroSizes(at: url)

        #expect(try WAVHeader.repair(at: url) == .repaired(frames: 2_000))
        #expect(try TestWAV.samples(at: url) == audio)
        let repaired = try Data(contentsOf: url)
        #expect(repaired[12..<24] == extra, "the extra chunk is untouched")
    }

    @Test("a file that is not a WAV is not touched")
    func notWAV() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        let junk = Data("not a recording at all".utf8)
        try junk.write(to: url)

        #expect(try WAVHeader.repair(at: url) == .notWAV)
        #expect(try Data(contentsOf: url) == junk)
    }

    /// What a Mac switched off at the start of a dictation can leave: no
    /// byte at all. It is not a WAV with content, so nothing is kept of it.
    @Test("a file of zero bytes counts zero frames and is not touched")
    func zeroBytes() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try Data().write(to: url)

        #expect(try WAVHeader.repair(at: url) == .empty)
        #expect(try WAVHeader.repair(at: url).frames == 0)
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test("a header with no audio counts zero frames")
    func emptyRecording() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 0)

        #expect(try WAVHeader.repair(at: url).frames == 0)
    }

    /// The repair that cannot write throws, and the caller keeps the file as it is.
    @Test("a file that cannot be written throws instead of half repairing")
    func readOnlyBrokenFileThrows() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("recording.wav")
        try TestWAV.write(to: url, frames: 1_000)
        try TestWAV.zeroSizes(at: url)
        let broken = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

        #expect(throws: (any Error).self) { try WAVHeader.repair(at: url) }
        #expect(try Data(contentsOf: url) == broken)
    }
}

/// Where the audio of a dictation goes, by what happened to it.
@Suite("Kept audio")
struct KeptAudioTests {

    private static let utc = TimeZone(identifier: "UTC")!
    private static let written = ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z")!

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func kept(_ folder: URL,
                      move: KeptAudio.Move? = nil,
                      replace: KeptAudio.Move? = nil,
                      remove: KeptAudio.Remove? = nil,
                      repair: KeptAudio.Repair? = nil) -> KeptAudio {
        KeptAudio(folder: folder,
                  move: move ?? KeptAudio.defaultMove,
                  replace: replace ?? KeptAudio.defaultReplace,
                  remove: remove ?? KeptAudio.defaultRemove,
                  repair: repair ?? { try WAVHeader.repair(at: $0) },
                  now: { Date(timeIntervalSince1970: 0) },
                  timeZone: Self.utc)
    }

    /// A recording.wav of `frames`, last written at `written`.
    private func recording(in kept: KeptAudio, frames: Int = 1_600) throws {
        try TestWAV.write(to: kept.recordingURL, frames: frames)
        try TestWAV.setModified(kept.recordingURL, Self.written)
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    // MARK: - The names

    @Test("the three places live in the folder it is given")
    func places() {
        let kept = KeptAudio(folder: URL(fileURLWithPath: "/nowhere/NeverType"))
        #expect(kept.recordingURL.path == "/nowhere/NeverType/recording.wav")
        #expect(kept.lastURL.path == "/nowhere/NeverType/last.wav")
        #expect(kept.pendingFolder.path == "/nowhere/NeverType/pending")
    }

    /// The stamp is the code `UnreadableFile` uses, not a copy of it.
    @Test("the pending name is the unreadable file's stamp, from the date of the last write")
    func pendingNameIsTheSharedStamp() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept)

        let line = kept.keep(.complete, as: .pending)
        let stamp = UnreadableFile.stamp(Self.written, timeZone: Self.utc)
        #expect(stamp == "20261221-211305")
        #expect(names(in: kept.pendingFolder) == ["\(stamp).wav"])
        #expect(line == "audio kept as pending/20261221-211305.wav")
        #expect(UnreadableFile.unreadableName(for: URL(fileURLWithPath: "/x/historico.json"),
                                              at: Self.written, timeZone: Self.utc)
                == "historico.unreadable-\(stamp).json")
    }

    @Test("only the names the app gives count as pending audio",
          arguments: [
            ("20261221-211305.wav", true),
            ("20261221-211305-2.wav", true),
            ("20261221-211305-12.wav", true),
            ("20261221-211305.WAV", false),
            ("20261221-21130.wav", false),
            ("20261221-211305-.wav", false),
            ("20261221-211305-x.wav", false),
            ("notes.wav", false),
            ("20261221-211305.wav.txt", false),
            ("recording.wav", false),
          ])
    func pendingNames(name: String, ours: Bool) {
        #expect(KeptAudio.isPendingName(name) == ours)
    }

    // MARK: - Turned into text, or came back empty: last.wav

    @Test("a recording that became text replaces last.wav, and recording.wav is gone")
    func deliveredBecomesLast() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try TestWAV.write(to: kept.lastURL, frames: 800)
        try recording(in: kept, frames: 1_600)
        let audio = try TestWAV.samples(at: kept.recordingURL)

        #expect(kept.keep(.complete, as: .last) == nil, "nothing to say when it goes well")
        #expect(!FileManager.default.fileExists(atPath: kept.recordingURL.path))
        #expect(try TestWAV.samples(at: kept.lastURL) == audio)
        #expect(names(in: folder) == ["last.wav"])
    }

    @Test("a recording with no samples keeps nothing, and the earlier last.wav stays")
    func emptyRecordingTakesNoPlace() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try TestWAV.write(to: kept.lastURL, frames: 800)
        let earlier = try Data(contentsOf: kept.lastURL)
        try recording(in: kept, frames: 0)

        let lastLine = kept.keep(.complete, as: .last)
        #expect(lastLine == "the recording held no audio: removed, nothing kept")
        #expect(try Data(contentsOf: kept.lastURL) == earlier)
        #expect(names(in: folder) == ["last.wav"])

        try recording(in: kept, frames: 0)
        #expect(kept.keep(.complete, as: .pending) == "the recording held no audio: removed, nothing kept")
        #expect(names(in: folder) == ["last.wav"], "and no pending/ entry either")
    }

    @Test("a rename to last.wav that fails leaves recording.wav and says so")
    func lastRenameFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, replace: { _, _ in throw Refused() })
        try recording(in: kept)

        let line = try #require(kept.keep(.complete, as: .last))
        #expect(line.hasPrefix("could not rename recording.wav to last.wav ("))
        #expect(line.hasSuffix("): it stays as recording.wav, and the next dictation moves it to pending/"))
        #expect(names(in: folder) == ["recording.wav"])
    }

    @Test("with no file for this dictation, last.wav and any recording.wav are left alone")
    func noFileTouchesNothing() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept)
        let leftover = try Data(contentsOf: kept.recordingURL)

        #expect(kept.keep(.none, as: .last) == nil)
        #expect(kept.keep(.none, as: .pending)
                == "the audio could not be kept: this dictation had no recording file")
        #expect(try Data(contentsOf: kept.recordingURL) == leftover)
        #expect(names(in: folder) == ["recording.wav"])
    }

    @Test("a file that should be there and is not says so")
    func missingFile() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        #expect(kept.keep(.complete, as: .last) == "recording.wav is missing: nothing to keep as last.wav")
        #expect(kept.keep(.complete, as: .pending) == "the audio could not be kept: recording.wav is missing")
    }

    // MARK: - The transcription failed: pending/

    @Test("a name already taken gets a numeric suffix, and nothing in pending/ is overwritten")
    func takenNameGetsASuffix() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try FileManager.default.createDirectory(at: kept.pendingFolder, withIntermediateDirectories: true)
        let taken = kept.pendingFolder.appendingPathComponent("20261221-211305.wav")
        try Data("an earlier one".utf8).write(to: taken)

        try recording(in: kept)
        #expect(kept.keep(.complete, as: .pending) == "audio kept as pending/20261221-211305-2.wav")
        try recording(in: kept)
        #expect(kept.keep(.complete, as: .pending) == "audio kept as pending/20261221-211305-3.wav")
        #expect(try Data(contentsOf: taken) == Data("an earlier one".utf8))
        #expect(names(in: kept.pendingFolder)
                == ["20261221-211305-2.wav", "20261221-211305-3.wav", "20261221-211305.wav"])
    }

    @Test("an incomplete file goes to pending/ with the word incomplete in the line")
    func incompleteIsSaid() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept)
        #expect(kept.keep(.incomplete, as: .pending)
                == "audio kept as pending/20261221-211305.wav, incomplete: the file failed during the recording")
    }

    @Test("a rename to pending/ that fails leaves recording.wav and says so")
    func pendingMoveFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, move: { _, _ in throw Refused() })
        try recording(in: kept)
        let before = try Data(contentsOf: kept.recordingURL)

        let line = try #require(kept.keep(.complete, as: .pending))
        #expect(line.hasPrefix("the audio could not be moved to pending/ ("))
        #expect(line.hasSuffix("): it stays as recording.wav, and the next dictation moves it there"))
        #expect(try Data(contentsOf: kept.recordingURL) == before)
    }

    /// Every file that enters pending/ is repaired, the one that failed now too.
    @Test("a file that enters pending/ is repaired on the way")
    func pendingIsRepaired() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept, frames: 3_200)
        let audio = try TestWAV.samples(at: kept.recordingURL)
        try TestWAV.zeroSizes(at: kept.recordingURL)
        try TestWAV.setModified(kept.recordingURL, Self.written)

        #expect(kept.keep(.incomplete, as: .pending)
                == "audio kept as pending/20261221-211305.wav, incomplete: the file failed during the recording")
        let moved = kept.pendingFolder.appendingPathComponent("20261221-211305.wav")
        #expect(try TestWAV.samples(at: moved) == audio)
    }

    @Test("a repair that fails still keeps the file in pending/, as it is, and says so")
    func repairFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, repair: { _ in throw Refused() })
        try recording(in: kept)
        let before = try Data(contentsOf: kept.recordingURL)

        let line = try #require(kept.keep(.complete, as: .pending))
        #expect(line.hasPrefix("audio kept as pending/20261221-211305.wav; its header could not be repaired ("))
        #expect(try Data(contentsOf: kept.pendingFolder.appendingPathComponent("20261221-211305.wav")) == before)
    }

    @Test("a file that is not a WAV goes to pending/ untouched, with its line")
    func notWAVGoesAsItIs() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        let junk = Data("not audio".utf8)
        try junk.write(to: kept.recordingURL)
        try TestWAV.setModified(kept.recordingURL, Self.written)

        #expect(kept.keep(.complete, as: .pending)
                == "audio kept as pending/20261221-211305.wav; it is not a WAV file and was moved as it is")
        #expect(try Data(contentsOf: kept.pendingFolder.appendingPathComponent("20261221-211305.wav")) == junk)
    }

    @Test("an empty recording that cannot be removed stays, and says so")
    func emptyRemovalFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, remove: { _ in throw Refused() })
        try recording(in: kept, frames: 0)

        let line = try #require(kept.keep(.complete, as: .last))
        #expect(line.hasPrefix("the recording held no audio and could not be removed ("))
        #expect(names(in: folder) == ["recording.wav"])
    }

    // MARK: - At launch

    @Test("a recording.wav left by a session that died goes to pending/, repaired, by its date")
    func recoverAtLaunch() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept, frames: 4_800)
        let audio = try TestWAV.samples(at: kept.recordingURL)
        try TestWAV.zeroSizes(at: kept.recordingURL)
        try TestWAV.setModified(kept.recordingURL, Self.written)

        #expect(kept.recover()
                == "recording.wav left by a session that ended mid-dictation: audio kept as pending/20261221-211305.wav")
        #expect(names(in: folder) == ["pending"])
        let moved = kept.pendingFolder.appendingPathComponent("20261221-211305.wav")
        #expect(try TestWAV.samples(at: moved) == audio)
        #expect(try TestWAV.modified(moved) == Self.written, "the date is kept for the order of part 3b")
    }

    /// In part 3b a zero-byte file in `pending/` would stay in the menu for
    /// good, with no audio to give back.
    @Test("a zero-byte recording.wav left at launch is removed, not kept in pending/")
    func recoverZeroBytes() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try Data().write(to: kept.recordingURL)

        #expect(kept.recover()
                == "recording.wav left by a session that ended mid-dictation: the recording held no audio: removed, nothing kept")
        #expect(names(in: folder).isEmpty)
    }

    @Test("with no recording.wav at launch there is nothing to say")
    func recoverNothing() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try TestWAV.write(to: kept.lastURL, frames: 100)
        #expect(kept.recover() == nil)
        #expect(names(in: folder) == ["last.wav"])
    }

    @Test("a recovery whose move fails leaves recording.wav and says so")
    func recoverMoveFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, move: { _, _ in throw Refused() })
        try recording(in: kept)

        let line = try #require(kept.recover())
        #expect(line.hasPrefix("recording.wav left by a session that ended mid-dictation: the audio could not be moved to pending/ ("))
        #expect(FileManager.default.fileExists(atPath: kept.recordingURL.path))
        #expect(names(in: kept.pendingFolder).isEmpty)
    }

    // MARK: - Before a dictation opens its file

    @Test("with recording.wav free the dictation records to it")
    func roomWhenFree() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let room = kept(folder).makeRoom()
        #expect(room.free)
        #expect(room.note == nil)
    }

    @Test("a recording.wav left behind goes to pending/ before the next dictation opens the file")
    func roomByMovingTheLeftover() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try recording(in: kept)

        let room = kept.makeRoom()
        #expect(room.free)
        #expect(room.note == "recording.wav left by an earlier dictation: audio kept as pending/20261221-211305.wav")
        #expect(!FileManager.default.fileExists(atPath: kept.recordingURL.path))
    }

    @Test("a recording.wav left behind that cannot move is never overwritten")
    func noRoom() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder, move: { _, _ in throw Refused() })
        try recording(in: kept)
        let before = try Data(contentsOf: kept.recordingURL)

        let room = kept.makeRoom()
        #expect(!room.free)
        let note = try #require(room.note)
        #expect(note.hasPrefix("recording.wav left by an earlier dictation could not be moved to pending/ ("))
        #expect(note.hasSuffix("): this dictation is kept in memory only, and recording.wav is left as it is"))
        #expect(try Data(contentsOf: kept.recordingURL) == before)
    }

    // MARK: - Clear History

    @Test("the pending count and the clear see only the names the app gives")
    func clearOnlyOurs() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = kept(folder)
        try FileManager.default.createDirectory(at: kept.pendingFolder, withIntermediateDirectories: true)
        for name in ["20261221-211305.wav", "20261221-211305-2.wav", "mine.wav", "notes.txt"] {
            try Data("x".utf8).write(to: kept.pendingFolder.appendingPathComponent(name))
        }
        try TestWAV.write(to: kept.lastURL, frames: 10)
        try recording(in: kept)

        #expect(kept.pendingAudio().map(\.lastPathComponent) == ["20261221-211305-2.wav", "20261221-211305.wav"])
        #expect(kept.holdsAudio(includingRecording: false))

        #expect(kept.clear(includingRecording: false).isEmpty)
        #expect(names(in: kept.pendingFolder) == ["mine.wav", "notes.txt"])
        #expect(names(in: folder) == ["pending", "recording.wav"],
                "the recording.wav of a dictation in progress is never deleted")
        #expect(!kept.holdsAudio(includingRecording: false))
        #expect(kept.holdsAudio(includingRecording: true), "a recording.wav left with no dictation counts")

        #expect(kept.clear(includingRecording: true).isEmpty)
        #expect(names(in: folder) == ["pending"])
        #expect(!kept.holdsAudio(includingRecording: true))
    }

    @Test("a removal that fails is handed back, so the menu can say what is left")
    func clearReportsWhatIsLeft() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stubborn = folder.appendingPathComponent("pending/20261221-211305.wav")
        let kept = kept(folder, remove: { url in
            if url.lastPathComponent == stubborn.lastPathComponent { throw Refused() }
            try FileManager.default.removeItem(at: url)
        })
        try FileManager.default.createDirectory(at: kept.pendingFolder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stubborn)
        try TestWAV.write(to: kept.lastURL, frames: 10)

        #expect(kept.clear(includingRecording: true).map(\.lastPathComponent) == ["20261221-211305.wav"])
        #expect(!FileManager.default.fileExists(atPath: kept.lastURL.path))
    }
}
