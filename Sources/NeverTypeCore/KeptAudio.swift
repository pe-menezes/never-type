import Foundation

/// Where the audio of a dictation stays, by what happened to it.
///
/// Until 2026-12-21 a dictation whose transcription failed was gone: the
/// samples lived in memory until the next recording, and `last.wav` was
/// opened for writing, and so emptied, as the next dictation began. The person
/// decided that day that "the pill shows it failed, and the audio stays on the
/// Mac until it becomes text". The name of the file says the state:
///
/// - `recording.wav`: recording, then transcribing.
/// - `last.wav`: became text, or the transcription came back empty. It
///   replaces the one before.
/// - `pending/<YYYYMMDD-HHMMSS>.wav`: the transcription failed, or the app died
///   before the end (moved at the next launch). The stamp is the date of the
///   file's last write, `UnreadableFile.stamp`; a name taken gets a numeric
///   suffix, and nothing in `pending/` is overwritten.
/// - cancelled, or the microphone did not open: nothing, and the `last.wav`
///   of the dictation before stays.
///
/// A file with no samples keeps nothing: it is removed, and takes no other
/// file's place. A rename that fails leaves `recording.wav` where it is and
/// says so in one line; the dictation goes on the same. The folder, the
/// renames, the repair, the clock and the time zone come in, like
/// `UnreadableFile`'s, so each failure is exercisable.
public struct KeptAudio: Sendable {
    /// Renames, refusing a destination that exists.
    public typealias Move = @Sendable (_ from: URL, _ to: URL) throws -> Void
    public typealias Remove = @Sendable (_ url: URL) throws -> Void
    public typealias Repair = @Sendable (_ url: URL) throws -> WAVHeader.Repair
    /// The bytes of a file in `pending/`, for "Transcribe Again".
    public typealias Load = @Sendable (_ url: URL) throws -> Data

    /// Where a finished dictation's audio goes. The cycle decides which.
    public enum Place: Equatable, Sendable {
        case last
        case pending
    }

    public let folder: URL
    private let move: Move
    private let replace: Move
    private let remove: Remove
    private let repair: Repair
    private let load: Load
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone

    public static let defaultMove: Move = { try FileManager.default.moveItem(at: $0, to: $1) }
    /// `rename(2)`, which replaces the destination in one step: removing
    /// `last.wav` first and then moving would leave no `last.wav` at all when
    /// the move failed.
    public static let defaultReplace: Move = { from, to in
        guard Foundation.rename(from.path, to.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
    public static let defaultRemove: Remove = { try FileManager.default.removeItem(at: $0) }
    /// Mapped, not copied: the pages come from the file as the samples are
    /// converted, so an hour of dictation (about 115 MB) costs the samples
    /// in memory and not a second copy of the file.
    public static let defaultLoad: Load = { try Data(contentsOf: $0, options: .alwaysMapped) }

    public init(folder: URL,
                move: @escaping Move = KeptAudio.defaultMove,
                replace: @escaping Move = KeptAudio.defaultReplace,
                remove: @escaping Remove = KeptAudio.defaultRemove,
                repair: @escaping Repair = { try WAVHeader.repair(at: $0) },
                load: @escaping Load = KeptAudio.defaultLoad,
                now: @escaping @Sendable () -> Date = { Date() },
                timeZone: TimeZone = .current) {
        self.folder = folder
        self.move = move
        self.replace = replace
        self.remove = remove
        self.repair = repair
        self.load = load
        self.now = now
        self.timeZone = timeZone
    }

    public var recordingURL: URL { folder.appendingPathComponent("recording.wav") }
    public var lastURL: URL { folder.appendingPathComponent("last.wav") }
    public var pendingFolder: URL { folder.appendingPathComponent("pending") }

    // MARK: - The passages

    /// Takes this dictation's `recording.wav` where `place` says, and answers
    /// the line for the log, or nil when there is nothing to say.
    ///
    /// Called only after the text is in the history and delivered, or after
    /// the transcription failed: if the app dies before this, the file is
    /// still `recording.wav` and the next launch keeps it, so there is one
    /// copy too many, never one too few. `file` is what the recorder says this
    /// dictation wrote; with `.none`, a `recording.wav` on disk is an older
    /// one, and it is left alone.
    public func keep(_ file: RecordingEnd.File, as place: Place) -> String? {
        guard file != .none else {
            return place == .pending ? "the audio could not be kept: this dictation had no recording file" : nil
        }
        guard FileManager.default.fileExists(atPath: recordingURL.path) else {
            return place == .last
                ? "recording.wav is missing: nothing to keep as last.wav"
                : "the audio could not be kept: recording.wav is missing"
        }
        switch place {
        case .last:
            // The header is read to count the samples: an empty file must not
            // take the place of the last one that had audio.
            if let frames = (try? repair(recordingURL))?.frames, frames == 0 {
                return removeEmpty()
            }
            do {
                try replace(recordingURL, lastURL)
                return nil
            } catch {
                return "could not rename recording.wav to last.wav (\(Self.code(error))): "
                    + "it stays as recording.wav, and the next dictation moves it to pending/"
            }
        case .pending:
            switch toPending() {
            case .kept(let line):
                return file == .incomplete ? line + ", incomplete: the file failed during the recording" : line
            case .empty(let line):
                return line
            case .stayed(let reason):
                return "the audio could not be moved to pending/ (\(reason)): "
                    + "it stays as recording.wav, and the next dictation moves it there"
            }
        }
    }

    /// At launch, after the instance lock and the log: a `recording.wav` left
    /// by a session that ended mid-dictation goes to `pending/`, repaired.
    /// Nothing is transcribed on its own: an audio that brings the app down
    /// would bring it down at every launch.
    public func recover() -> String? {
        guard FileManager.default.fileExists(atPath: recordingURL.path) else { return nil }
        let why = "recording.wav left by a session that ended mid-dictation: "
        switch toPending() {
        case .kept(let line), .empty(let line): return why + line
        case .stayed(let reason): return why + "the audio could not be moved to pending/ (\(reason)), and it is left as it is"
        }
    }

    /// Before a dictation opens `recording.wav`: one left there because a
    /// rename failed goes to `pending/` first, and is never written over.
    /// `free` false means this dictation records to memory only.
    public func makeRoom() -> (free: Bool, note: String?) {
        guard FileManager.default.fileExists(atPath: recordingURL.path) else { return (true, nil) }
        switch toPending() {
        case .kept(let line), .empty(let line):
            let free = !FileManager.default.fileExists(atPath: recordingURL.path)
            return (free, "recording.wav left by an earlier dictation: " + line)
        case .stayed(let reason):
            return (false, "recording.wav left by an earlier dictation could not be moved to pending/ (\(reason)): "
                + "this dictation is kept in memory only, and recording.wav is left as it is")
        }
    }

    // MARK: - What is kept, and Clear History

    /// The audio in `pending/` with a name this app gives, in the order of the
    /// names: with a suffix, `20261221-211305-2.wav` comes before
    /// `20261221-211305.wav`. Whoever needs the order they were recorded in
    /// reads the date of each file. Anything else in the folder is not the
    /// app's to count or delete.
    public func pendingAudio() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pendingFolder.path)) ?? []
        return names.filter(Self.isPendingName).sorted().map { pendingFolder.appendingPathComponent($0) }
    }

    /// Whether any audio of the person is on disk: `last.wav`, `pending/`,
    /// and `recording.wav` when no dictation is using it.
    public func holdsAudio(includingRecording: Bool) -> Bool {
        FileManager.default.fileExists(atPath: lastURL.path)
            || !pendingAudio().isEmpty
            || (includingRecording && FileManager.default.fileExists(atPath: recordingURL.path))
    }

    /// Deletes `last.wav`, the app's files in `pending/` and, with
    /// `includingRecording`, a `recording.wav` no dictation is using. Never
    /// pass true while a dictation records or is transcribed: that file is
    /// the dictation. Answers what is still on disk afterwards, read again.
    public func clear(includingRecording: Bool) -> [URL] {
        var targets = [lastURL] + pendingAudio()
        if includingRecording { targets.append(recordingURL) }
        for url in targets where FileManager.default.fileExists(atPath: url.path) {
            try? remove(url)
        }
        return targets.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Transcribe Again

    /// The audio in `pending/` in the order it was recorded: by the date of
    /// each file's last write, which the repair gives back, and by the name
    /// only between two files of the same date. The order of the names is
    /// not the order of the recordings once a suffix comes in.
    public func pendingOldestFirst() -> [URL] {
        let dated = pendingAudio().map { url in
            (url, ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)
                ?? .distantPast)
        }
        return dated.sorted { a, b in
            a.1 != b.1 ? a.1 < b.1 : a.0.lastPathComponent < b.0.lastPathComponent
        }.map(\.0)
    }

    /// The samples of a file in `pending/`, in the processing format, or why
    /// it cannot be transcribed. Only the recorder's format is read (16-bit
    /// PCM, 16 kHz, mono): converting someone else's file is not this app's
    /// job, and a file that is not that is a failure of that file, left as
    /// it is.
    ///
    /// Async and isolated to no actor, so it runs off the main thread: an
    /// hour of dictation is about 115 MB on disk and twice that as samples,
    /// and on the main thread the menu and the key would wait for the read.
    public func samples(of url: URL) async -> Result<[Float], TranscriptionFailure> {
        let bytes: Data
        do {
            bytes = try load(url)
        } catch {
            return .failure(TranscriptionFailure(reason: "it could not be opened (\(Self.code(error)))"))
        }
        return Self.decode(bytes)
    }

    /// The reading behind `samples(of:)`, the same chunk walk as
    /// `WAVHeader.repair`, with no fixed offset: `AVAudioFile` puts `data`
    /// at 4,096 bytes, after `JUNK` and `FLLR`.
    static func decode(_ bytes: Data) -> Result<[Float], TranscriptionFailure> {
        func fail(_ reason: String) -> Result<[Float], TranscriptionFailure> {
            .failure(TranscriptionFailure(reason: reason))
        }
        let count = bytes.count
        let start = bytes.startIndex
        func byte(_ at: Int) -> UInt32 { UInt32(bytes[start + at]) }
        func half(_ at: Int) -> Int { Int(byte(at) | byte(at + 1) << 8) }
        func word(_ at: Int) -> Int { Int(byte(at) | byte(at + 1) << 8 | byte(at + 2) << 16 | byte(at + 3) << 24) }
        func id(_ at: Int) -> String { String(decoding: bytes[(start + at)..<(start + at + 4)], as: UTF8.self) }

        guard count >= 12, id(0) == "RIFF", id(8) == "WAVE" else { return fail("it is not a WAV file") }
        var offset = 12
        var format: (tag: Int, channels: Int, rate: Int, bits: Int)?
        var audio: Range<Int>?
        while offset + 8 <= count {
            let size = word(offset + 4)
            if id(offset) == "fmt " {
                guard offset + 8 + 16 <= count else { return fail("it is not a WAV file") }
                let at = offset + 8
                format = (half(at), half(at + 2), word(at + 4), half(at + 14))
            } else if id(offset) == "data" {
                let first = offset + 8
                // The declared size, or what is on disk when the file is
                // shorter: a repair that could not run leaves the sizes at
                // zero or too large.
                let declared = size == 0 ? count - first : min(size, count - first)
                audio = first..<(first + max(declared, 0))
                break
            }
            offset += 8 + size + (size & 1)
        }
        guard let format, let audio else { return fail("it is not a WAV file") }
        guard format.tag == 1, format.bits == 16 else { return fail("it is not 16-bit PCM, the recorder's format") }
        guard format.rate == Int(AudioSpec.sampleRate), format.channels == 1 else {
            let channels = "\(format.channels) channel\(format.channels == 1 ? "" : "s")"
            return fail("it is \(format.rate) Hz with \(channels), not the recorder's \(Int(AudioSpec.sampleRate)) Hz mono")
        }
        let frames = audio.count / 2
        guard frames > 0 else { return fail("it holds no audio") }
        var samples = [Float](repeating: 0, count: frames)
        bytes.withUnsafeBytes { raw in
            for i in 0..<frames {
                let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: audio.lowerBound + 2 * i, as: Int16.self))
                samples[i] = Float(value) / 32_768
            }
        }
        return .success(samples)
    }

    /// An audio from `pending/` that became text, or came back empty, takes
    /// the place of `last.wav`, in one `rename(2)`. Called only after the
    /// text is in the history: if the app dies before this, the audio is
    /// still in `pending/`, one copy too many and never one too few.
    public func promote(_ url: URL) -> String? {
        do {
            try replace(url, lastURL)
            return nil
        } catch {
            return "could not rename pending/\(url.lastPathComponent) to last.wav (\(Self.code(error))): it stays in pending/"
        }
    }

    /// `YYYYMMDD-HHMMSS.wav` or `YYYYMMDD-HHMMSS-<n>.wav`, the names
    /// `toPending` gives.
    public static func isPendingName(_ name: String) -> Bool {
        guard name.hasSuffix(".wav") else { return false }
        let parts = name.dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
        func digits(_ part: Substring) -> Bool { !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber } }
        guard parts.count == 2 || parts.count == 3,
              parts[0].count == 8, digits(parts[0]),
              parts[1].count == 6, digits(parts[1]) else { return false }
        return parts.count == 2 || digits(parts[2])
    }

    // MARK: - Moving

    private enum Passage {
        /// The line names where it went.
        case kept(String)
        /// It held no audio; the line says whether it could be removed.
        case empty(String)
        /// Still `recording.wav`, with the reason.
        case stayed(String)
    }

    /// `recording.wav` to `pending/<stamp>.wav`, through the repair.
    private func toPending() -> Passage {
        // Read before the repair, which gives it back anyway: the date is the
        // name now and, in part 3b, the order.
        let written = (try? FileManager.default.attributesOfItem(atPath: recordingURL.path))?[.modificationDate] as? Date
        var notes: [String] = []
        do {
            let repaired = try repair(recordingURL)
            if repaired == .notWAV {
                notes.append("it is not a WAV file and was moved as it is")
            } else if repaired.frames == 0 {
                return .empty(removeEmpty())
            }
        } catch {
            notes.append("its header could not be repaired (\(Self.code(error))) and it was moved as it is")
        }
        do {
            try FileManager.default.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
            let target = UnreadableFile.firstFree(
                in: pendingFolder, named: UnreadableFile.stamp(written ?? now(), timeZone: timeZone) + ".wav")
            try move(recordingURL, target)
            return .kept((["audio kept as pending/\(target.lastPathComponent)"] + notes).joined(separator: "; "))
        } catch {
            return .stayed(Self.code(error))
        }
    }

    private func removeEmpty() -> String {
        do {
            try remove(recordingURL)
            return "the recording held no audio: removed, nothing kept"
        } catch {
            return "the recording held no audio and could not be removed (\(Self.code(error))): it stays as recording.wav"
        }
    }

    /// The error's domain and code, the form the log already uses for files.
    static func code(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}

/// The two sizes of a WAV header, written back from the file's length.
///
/// `AVAudioFile` writes them when it closes. An app that dies mid-recording
/// leaves the whole audio on disk with `data` at zero, and `AVAudioFile` opens
/// that file with no error and 0 frames. Writing both back gave three files
/// equal, byte for byte, to the ones closed normally (measured 2026-12-21 with
/// a synthetic recorder in the same format, ended at 0.5, 3 and 30 s).
public enum WAVHeader {
    public enum Repair: Equatable, Sendable {
        /// No byte at all: what a Mac switched off at the start of a
        /// dictation can leave. No audio to keep, so it counts zero frames.
        case empty
        /// No `RIFF`/`WAVE`, or no `fmt ` and `data`: not touched.
        case notWAV
        case unchanged(frames: Int)
        case repaired(frames: Int)

        public var frames: Int? {
            switch self {
            case .notWAV: nil
            case .empty: 0
            case .unchanged(let frames), .repaired(let frames): frames
            }
        }
    }

    /// Walks the chunks to `data`, assuming no fixed offset, then writes the
    /// `RIFF` size (the file less 8) and the `data` size (the file less the
    /// start of the audio, rounded down to whole samples). Writes nothing when
    /// both are already right. Gives the file back its date of last write,
    /// because that date is its name in `pending/`.
    public static func repair(at url: URL) throws -> Repair {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let length = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let written = attributes[.modificationDate] as? Date

        guard length > 0 else { return .empty }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        func read(_ offset: UInt64, _ count: Int) throws -> [UInt8]? {
            guard offset + UInt64(count) <= length else { return nil }
            try reader.seek(toOffset: offset)
            let data = try reader.read(upToCount: count) ?? Data()
            return data.count == count ? [UInt8](data) : nil
        }
        func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
            UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        func id(_ bytes: [UInt8], _ at: Int) -> String {
            String(decoding: bytes[at..<(at + 4)], as: UTF8.self)
        }

        guard let head = try read(0, 12), id(head, 0) == "RIFF", id(head, 8) == "WAVE" else { return .notWAV }
        var offset: UInt64 = 12
        var blockAlign: UInt64?
        var dataStart: UInt64?
        while let chunk = try read(offset, 8) {
            let size = UInt64(word(chunk, 4))
            if id(chunk, 0) == "fmt " {
                guard let fmt = try read(offset + 8, 16) else { return .notWAV }
                blockAlign = UInt64(fmt[12]) | UInt64(fmt[13]) << 8
            } else if id(chunk, 0) == "data" {
                dataStart = offset + 8
                break
            }
            // Chunks are padded to an even size.
            offset += 8 + size + (size & 1)
        }
        guard let blockAlign, blockAlign > 0, let dataStart else { return .notWAV }

        let audio = (length - dataStart) / blockAlign * blockAlign
        let riffSize = UInt32(clamping: length - 8)
        let dataSize = UInt32(clamping: audio)
        let frames = Int(UInt64(dataSize) / blockAlign)
        guard let declared = try read(dataStart - 4, 4) else { return .notWAV }
        if word(head, 4) == riffSize, word(declared, 0) == dataSize { return .unchanged(frames: frames) }

        let writer = try FileHandle(forWritingTo: url)
        func le(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        try writer.seek(toOffset: 4)
        try writer.write(contentsOf: le(riffSize))
        try writer.seek(toOffset: dataStart - 4)
        try writer.write(contentsOf: le(dataSize))
        try writer.close()
        if let written {
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
        }
        return .repaired(frames: frames)
    }
}
