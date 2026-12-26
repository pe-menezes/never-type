import AVFoundation
import os
import Testing
@testable import NeverTypeCore

// XCTest lives inside Xcode, which this machine does not have — Part 2 decided
// to build without it. swift-testing ships with the Swift 6 toolchain itself and
// runs under `swift test` all the same.
@Suite("Audio conversion")
struct AudioConversionTests {

    /// Generates a synthetic tone in the requested format, without touching the hardware.
    private func tone(format: AVAudioFormat, seconds: Double, hz: Double = 440) throws -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try #require(buffer.floatChannelData)
        for ch in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                let t = Double(frame) / format.sampleRate
                channels[ch][frame] = Float(sin(2 * .pi * hz * t) * 0.5)
            }
        }
        return buffer
    }

    private func frames(_ buffers: [AVAudioPCMBuffer]) -> Int {
        buffers.reduce(0) { $0 + Int($1.frameLength) }
    }

    private func hardware(_ rate: Double, _ channels: AVAudioChannelCount) throws -> AVAudioFormat {
        try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: rate,
                                   channels: channels,
                                   interleaved: false))
    }

    /// The real case: the hardware delivers 48 kHz stereo, Whisper wants 16 kHz mono.
    @Test("48 kHz stereo becomes 16 kHz mono")
    func convertsFortyEightStereoToSixteenMono() throws {
        let input = try hardware(48_000, 2)
        let resampler = try Resampler(inputFormat: input)

        #expect(resampler.outputFormat.sampleRate == 16_000)
        #expect(resampler.outputFormat.channelCount == 1)

        let output = try resampler.convert(try tone(format: input, seconds: 1.0))
        let first = try #require(output.first)
        #expect(first.format.sampleRate == 16_000)
        #expect(first.format.channelCount == 1)

        // One second in, one second out — counting the drain. Without it the
        // filter holds the end of the speech, which in a dictation is the last word.
        let total = frames(output) + frames(try resampler.drain())
        #expect(abs(total - 16_000) <= 40, "1 s should become ~16000 frames, got \(total)")
    }

    /// If the hardware already delivers 16 kHz mono, the conversion is identity:
    /// it cannot lose or invent a sample.
    @Test("16 kHz mono passes through intact")
    func passesThroughWhenHardwareAlreadyMatches() throws {
        let input = try hardware(16_000, 1)
        let resampler = try Resampler(inputFormat: input)
        let output = try resampler.convert(try tone(format: input, seconds: 0.5))
        #expect(frames(output) + frames(try resampler.drain()) == 8_000)
    }

    /// A Bluetooth headset enters HFP at 8 kHz when the microphone opens. Part 2
    /// does not fix the quality of that, but the conversion cannot break.
    @Test("8 kHz from a Bluetooth headset goes up to 16 kHz")
    func upsamplesFromBluetoothHandsFreeRate() throws {
        let input = try hardware(8_000, 1)
        let resampler = try Resampler(inputFormat: input)
        let output = try resampler.convert(try tone(format: input, seconds: 1.0))
        #expect(try #require(output.first).format.sampleRate == 16_000)
        let total = frames(output) + frames(try resampler.drain())
        #expect(abs(total - 16_000) <= 40, "got \(total)")
    }

    /// Guard against the bug found while writing these tests: the drain cannot
    /// return empty after a conversion that held samples, or the end of the speech vanishes.
    @Test("the drain returns what the filter held")
    func drainReturnsTheHeldTail() throws {
        let input = try hardware(48_000, 2)
        let resampler = try Resampler(inputFormat: input)
        let body = try resampler.convert(try tone(format: input, seconds: 1.0))
        let tail = try resampler.drain()
        #expect(frames(tail) > 0, "the filter held samples and the drain returned nothing")
        #expect(frames(body) < 16_000, "if nothing was held, this test lost its point")
    }

    /// The contract with whisper-cli. If this changes, Part 3 breaks without warning.
    @Test("on-disk format is what Whisper expects")
    func fileSettingsMatchWhatWhisperExpects() {
        let s = AudioSpec.fileSettings
        #expect(s[AVSampleRateKey] as? Double == 16_000)
        #expect(s[AVNumberOfChannelsKey] as? AVAudioChannelCount == 1)
        #expect(s[AVLinearPCMBitDepthKey] as? Int == 16)
        #expect(s[AVLinearPCMIsFloatKey] as? Bool == false)
    }
}

/// The file's life cycle — the part DoD 4 says to guarantee and that, until the
/// Part 2 audit, could only be exercised by speaking into the microphone.
///
/// Since 2026-12-21 the samples go to memory before the file, and the file is
/// the dictation's backup copy: a file that fails never stops or shortens a
/// dictation (never-type-nucleo part 3).
@Suite("Recording file cycle")
struct RecordingSinkTests {

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-test-\(UUID().uuidString)")
            .appendingPathComponent("recording.wav")
    }

    private func hardware() throws -> AVAudioFormat {
        try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: 48_000, channels: 2, interleaved: false))
    }

    private func buffer(_ format: AVAudioFormat, seconds: Double, phase: Double = 0) throws -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        let b = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        b.frameLength = frames
        let ch = try #require(b.floatChannelData)
        for c in 0..<Int(format.channelCount) {
            for f in 0..<Int(frames) { ch[c][f] = Float(sin((Double(f) + phase) * 0.01) * 0.3) }
        }
        return b
    }

    /// Five different buffers, the same for every sink that is fed them.
    private func speech(_ format: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        try (0..<5).map { try buffer(format, seconds: 0.1, phase: Double($0) * 4_800) }
    }

    /// The samples a sink with nothing wrong keeps from the same buffers: what
    /// a sink with a failing file has to keep too.
    private func healthySamples(_ buffers: [AVAudioPCMBuffer], _ format: AVAudioFormat) throws -> [Float] {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        _ = try sink.begin(inputFormat: format)
        for b in buffers { _ = sink.append(b) }
        _ = sink.finish()
        return sink.samples
    }

    private struct Refused: Error {}

    /// A real `AVAudioFile` that refuses every write from the `failingFrom`-th
    /// on, counted from one: a disk that fills up in the middle.
    private final class FailingWriter: AudioFileWriting {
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

    /// The real converter, refusing the calls the test names: a conversion
    /// error loses that buffer for real.
    private final class FailingConverter: AudioConverting {
        let real: Resampler
        let failingCalls: Set<Int>
        let failsDrain: Bool
        var calls = 0
        init(_ format: AVAudioFormat, failingCalls: Set<Int>, failsDrain: Bool = false) throws {
            real = try Resampler(inputFormat: format)
            self.failingCalls = failingCalls
            self.failsDrain = failsDrain
        }
        func convert(_ input: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer] {
            calls += 1
            if failingCalls.contains(calls) { throw AudioError.conversionFailed("refused by the test") }
            return try real.convert(input)
        }
        func drain() throws -> [AVAudioPCMBuffer] {
            if failsDrain { throw AudioError.conversionFailed("refused by the test") }
            return try real.drain()
        }
    }

    @Test("a completed recording leaves the file in Whisper's format, with every sample in memory")
    func finishKeepsFile() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        #expect(try sink.begin(inputFormat: fmt) == [])
        #expect(sink.append(try buffer(fmt, seconds: 0.5)) == [])
        let (end, notices) = sink.finish()

        #expect(notices == [])
        #expect(end == RecordingEnd(file: .complete, errored: false, samples: sink.samples.count))
        let written = try AVAudioFile(forReading: url)
        #expect(written.fileFormat.sampleRate == 16_000)
        #expect(written.fileFormat.channelCount == 1)
        #expect(Int(written.length) == sink.samples.count, "the file holds what memory holds")
        // 0.5 s at 16 kHz, drain included.
        #expect(abs(sink.samples.count - 8_000) <= 40, "got \(sink.samples.count)")
    }

    /// DoD check 4: a regular key during the hold cancels **without producing a file**.
    @Test("cancelling deletes the file and its samples, and gives no end back")
    func discardRemovesFile() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.5))
        #expect(FileManager.default.fileExists(atPath: url.path), "the file exists during the recording")
        #expect(sink.samples.count > 0, "during the recording the samples exist")

        sink.discard()
        let (end, notices) = sink.finish()

        #expect(end == nil)
        #expect(notices == [])
        #expect(!FileManager.default.fileExists(atPath: url.path), "cancelling has to delete the file")
        #expect(sink.samples.isEmpty, "cancelling has to discard the audio from memory")
    }

    /// A dictation recorded to memory because an older recording.wav could
    /// not be moved: cancelling it must not delete that older one.
    @Test("cancelling a dictation that had no file of its own leaves the file in the way alone")
    func discardLeavesAnOlderFile() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let older = Data("an older recording".utf8)
        try older.write(to: url)
        let sink = RecordingSink(destination: url, makeRoom: { (false, "in the way") })
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        sink.discard()
        _ = sink.finish()

        #expect(try Data(contentsOf: url) == older)
    }

    @Test("finish twice neither breaks nor resurrects the file")
    func finishIsIdempotent() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        #expect(sink.finish().end?.file == .complete)
        #expect(sink.finish().end == nil, "the second call has nothing to close")
    }

    @Test("cancelling after closing does not delete what was already saved")
    func discardAfterFinishDoesNotDelete() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        _ = sink.finish()
        sink.discard()
        _ = sink.finish()
        #expect(FileManager.default.fileExists(atPath: url.path), "an already completed recording cannot be deleted afterwards")
    }

    @Test("append without begin neither writes nor breaks")
    func appendWithoutBeginIsSafe() throws {
        let url = tempURL()
        let sink = RecordingSink(destination: url)
        #expect(sink.append(try buffer(try hardware(), seconds: 0.1)) == [])
        #expect(!sink.isRecording)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - Memory before the disk

    /// The case the item exists for: the file refuses a write in the middle.
    /// Every sample is still in memory, the warning comes once, and the file
    /// keeps what was written before.
    @Test("a file that refuses a write midway warns once, stops writing, and memory keeps every sample")
    func writeRefusedMidway() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fmt = try hardware()
        let buffers = try speech(fmt)
        let expected = try healthySamples(buffers, fmt)
        var writer: FailingWriter?
        let sink = RecordingSink(destination: url, open: { url in
            let w = try FailingWriter(url, failingFrom: 3)
            writer = w
            return w
        })
        #expect(try sink.begin(inputFormat: fmt) == [])
        var notices: [RecordingSink.Notice] = []
        for b in buffers { notices += sink.append(b) }
        let (end, last) = sink.finish()
        notices += last

        #expect(sink.samples == expected, "the samples are the ones a healthy file would have kept")
        #expect(notices.count == 1, "one warning for the dictation: \(notices)")
        guard case .warning(let message) = notices.first else {
            Issue.record("expected a warning, got \(notices)")
            return
        }
        #expect(message.hasPrefix("the recording file could not be written ("))
        #expect(message.hasSuffix("): the recording goes on in memory"))
        #expect(writer?.writes == 3, "after the first error the file is not tried again")
        #expect(end == RecordingEnd(file: .incomplete, errored: true, samples: expected.count))
    }

    @Test("a file that refuses the drain's write keeps the end of the speech in memory")
    func writeRefusedAtTheEnd() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fmt = try hardware()
        let buffers = try speech(fmt)
        let expected = try healthySamples(buffers, fmt)
        // Count the writes of the healthy path: the next one is the drain's.
        let counting = tempURL()
        defer { try? FileManager.default.removeItem(at: counting.deletingLastPathComponent()) }
        var counter: FailingWriter?
        let probe = RecordingSink(destination: counting, open: { url in
            let w = try FailingWriter(url, failingFrom: .max)
            counter = w
            return w
        })
        _ = try probe.begin(inputFormat: fmt)
        for b in buffers { _ = probe.append(b) }
        let beforeDrain = try #require(counter).writes
        _ = probe.finish()
        #expect(try #require(counter).writes > beforeDrain, "the drain has to write something for this test")

        let sink = RecordingSink(destination: url, open: { try FailingWriter($0, failingFrom: beforeDrain + 1) })
        _ = try sink.begin(inputFormat: fmt)
        for b in buffers { #expect(sink.append(b) == []) }
        let (end, notices) = sink.finish()

        #expect(sink.samples == expected)
        #expect(notices.count == 1)
        #expect(end == RecordingEnd(file: .incomplete, errored: true, samples: expected.count))
    }

    @Test("a file that does not open warns once, and the dictation records to memory")
    func fileDoesNotOpen() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fmt = try hardware()
        let buffers = try speech(fmt)
        let expected = try healthySamples(buffers, fmt)
        let sink = RecordingSink(destination: url, open: { _ in throw Refused() })

        let notices = try sink.begin(inputFormat: fmt)
        guard case .warning(let message) = notices.first, notices.count == 1 else {
            Issue.record("expected one warning, got \(notices)")
            return
        }
        #expect(message.hasPrefix("the recording file could not be opened ("))
        #expect(message.hasSuffix("): the recording goes on in memory"))
        #expect(sink.isRecording)
        for b in buffers { #expect(sink.append(b) == []) }
        let (end, last) = sink.finish()
        #expect(last == [])
        #expect(sink.samples == expected)
        #expect(end == RecordingEnd(file: .none, errored: true, samples: expected.count))
    }

    /// `begin` used to throw here, and the recording did not even start.
    @Test("a folder that cannot be created is the same: one warning, and memory")
    func folderCannotBeCreated() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // A file where the folder has to be.
        let blocker = parent.appendingPathComponent("NeverType")
        try Data().write(to: blocker)
        let sink = RecordingSink(destination: blocker.appendingPathComponent("recording.wav"))
        let fmt = try hardware()

        let notices = try sink.begin(inputFormat: fmt)
        guard case .warning(let message) = notices.first, notices.count == 1 else {
            Issue.record("expected one warning, got \(notices)")
            return
        }
        #expect(message.hasPrefix("the folder for the recording file could not be created ("))
        #expect(message.hasSuffix("): the recording goes on in memory"))
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        #expect(sink.finish().end == RecordingEnd(file: .none, errored: true, samples: sink.samples.count))
        #expect(!sink.samples.isEmpty)
    }

    @Test("a recording.wav in the way that could not move is never opened: one line, and memory")
    func olderFileInTheWay() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var opened = false
        let sink = RecordingSink(destination: url,
                                 makeRoom: { (false, "recording.wav is in the way") },
                                 open: { _ in opened = true; throw Refused() })
        let fmt = try hardware()

        #expect(try sink.begin(inputFormat: fmt) == [.log("recording.wav is in the way")])
        #expect(!opened, "a file in the way is never opened for writing")
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        let (end, _) = sink.finish()
        #expect(end == RecordingEnd(file: .none, errored: false, samples: sink.samples.count))
        #expect(!sink.samples.isEmpty)
    }

    @Test("a recording.wav moved out of the way says so in the log, and the file opens")
    func olderFileMoved() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url, makeRoom: { (true, "moved") })
        let fmt = try hardware()
        #expect(try sink.begin(inputFormat: fmt) == [.log("moved")])
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        #expect(sink.finish().end?.file == .complete)
    }

    /// The one failure that still stops the recording: without a converter
    /// there are no samples to keep. It comes first, so nothing on disk moves.
    @Test("a converter that does not open stops the recording before any file is touched")
    func converterDoesNotOpen() throws {
        let url = tempURL()
        var askedForRoom = false
        var opened = false
        let sink = RecordingSink(destination: url,
                                 makeRoom: { askedForRoom = true; return (true, nil) },
                                 open: { _ in opened = true; throw Refused() },
                                 converter: { _ in throw AudioError.converterUnavailable(from: "nowhere") })
        #expect(throws: AudioError.self) { try sink.begin(inputFormat: try hardware()) }
        #expect(!askedForRoom)
        #expect(!opened)
        #expect(!sink.isRecording)
    }

    /// A conversion error loses that buffer for real: it warns as before, and
    /// what was already in memory is still transcribed.
    @Test("a conversion error warns, loses only its own buffer, and the rest is kept")
    func conversionErrorMidway() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fmt = try hardware()
        let buffers = try speech(fmt)
        let sink = RecordingSink(destination: url, converter: { try FailingConverter($0, failingCalls: [2]) })
        _ = try sink.begin(inputFormat: fmt)
        var notices: [RecordingSink.Notice] = []
        for b in buffers { notices += sink.append(b) }
        let (end, last) = sink.finish()

        guard case .warning(let message) = notices.first, notices.count == 1 else {
            Issue.record("expected one warning, got \(notices)")
            return
        }
        #expect(message.hasPrefix("recording interrupted: "))
        #expect(last == [])
        let full = try healthySamples(buffers, fmt).count
        #expect(sink.samples.count > full - 2_000 && sink.samples.count < full,
                "one 0.1 s buffer lost of five: \(sink.samples.count) of \(full)")
        #expect(end == RecordingEnd(file: .complete, errored: true, samples: sink.samples.count))
        #expect(Int(try AVAudioFile(forReading: url).length) == sink.samples.count,
                "the file still holds what memory holds")
    }

    @Test("a conversion error at the release keeps what memory already had")
    func conversionErrorAtTheEnd() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fmt = try hardware()
        let sink = RecordingSink(destination: url,
                                 converter: { try FailingConverter($0, failingCalls: [], failsDrain: true) })
        _ = try sink.begin(inputFormat: fmt)
        for b in try speech(fmt) { _ = sink.append(b) }
        let before = sink.samples
        let (end, notices) = sink.finish()

        guard case .warning(let message) = notices.first, notices.count == 1 else {
            Issue.record("expected one warning, got \(notices)")
            return
        }
        #expect(message.hasPrefix("end of recording lost: "))
        #expect(!before.isEmpty)
        #expect(sink.samples == before)
        #expect(end == RecordingEnd(file: .complete, errored: true, samples: before.count))
    }

    // MARK: - Clear History

    /// "Clear History" forgets the samples; the files are `KeptAudio`'s.
    @Test("clearing forgets the previous dictation's samples and leaves its file to the kept audio")
    func forgetSamplesAfterFinish() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.2))
        _ = sink.finish()
        #expect(!sink.samples.isEmpty)

        #expect(sink.forgetSamples())
        #expect(sink.samples.isEmpty, "the samples in memory go")
    }

    /// In hands-free mode the menu opens with a recording in progress, so
    /// "Clear History" can be clicked mid-dictation.
    @Test("clearing during the recording keeps its samples and its file")
    func forgetSamplesRefusesWhileRecording() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let sink = RecordingSink(destination: url)
        let fmt = try hardware()
        _ = try sink.begin(inputFormat: fmt)
        _ = sink.append(try buffer(fmt, seconds: 0.2))

        #expect(!sink.forgetSamples(), "with a recording in progress the clearing is refused")
        #expect(!sink.samples.isEmpty, "its samples stay")
        #expect(sink.finish().end?.file == .complete, "the recording finishes normally after the refusal")
    }

    /// "The microphone did not open" leaves nothing: the file the recorder
    /// opened first goes with it, the `last.wav` before stays, and the next
    /// dictation records. The file used to stay open after `engine.start()`
    /// threw.
    @Test("a microphone that does not start takes its file with it, and the next dictation records")
    func microphoneThatDoesNotStart() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let last = folder.appendingPathComponent("last.wav")
        try TestWAV.write(to: last, frames: 800)
        let earlier = try Data(contentsOf: last)
        let recorder = AudioRecorder(destination: url)
        let fmt = try hardware()

        #expect(throws: Refused.self) {
            try recorder.open(inputFormat: fmt, startMicrophone: {
                #expect(FileManager.default.fileExists(atPath: url.path), "the file opens before the microphone")
                throw Refused()
            })
        }
        #expect(!recorder.isRecording)
        #expect(!recorder.sink.isRecording)
        #expect(!FileManager.default.fileExists(atPath: url.path), "no recording.wav is left")
        #expect(recorder.sink.samples.isEmpty)
        #expect(recorder.lastSamples.isEmpty)
        #expect(try Data(contentsOf: last) == earlier)

        try recorder.open(inputFormat: fmt, startMicrophone: {})
        #expect(recorder.isRecording)
        #expect(recorder.stop() == RecordingEnd(file: .complete, errored: false, samples: 0))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// On 2026-12-26 the built-in microphone woke up from sleep stuck, with
    /// another app holding it. macOS takes 10 s to say so, `engine.start()`
    /// ran on the main thread with no deadline, and seven presses froze the
    /// app for 71 s out of 97. This one is stuck the same way: silent for
    /// 10 s, then the error macOS gave, `kAudioHardwareNotRunningError`.
    @Test("a microphone that does not answer is given up long before macOS gives up on it")
    func stuckMicrophoneDoesNotFreezeTheApp() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = AudioRecorder(destination: url)
        let testOver = DispatchSemaphore(value: 0)
        defer { testOver.signal() }

        let format = try hardware()
        let waited = ContinuousClock().measure {
            #expect(throws: (any Error).self) {
                try recorder.open(inputFormat: format, startMicrophone: {
                    _ = testOver.wait(timeout: .now() + 10)
                    throw NSError(domain: "com.apple.coreaudio.avfaudio", code: 1_937_010_544)
                })
            }
        }
        #expect(waited < .seconds(5), "the caller is the main thread: it was held for \(waited)")
        #expect(!recorder.isRecording)
        #expect(!FileManager.default.fileExists(atPath: url.path), "no recording.wav is left")
    }

    /// The presses made while the app waited used to reach the microphone one
    /// by one as soon as the wait ended, and each one started it again.
    @Test("while a stuck microphone has not answered, a press touches neither CoreAudio nor the files")
    func pressDuringAStuckMicrophone() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let rooms = OSAllocatedUnfairLock(initialState: 0)
        let recorder = AudioRecorder(destination: url, makeRoom: {
            rooms.withLock { $0 += 1 }
            return (true, nil)
        }, microphone: MicrophoneStart(deadline: .milliseconds(50)))
        let testOver = DispatchSemaphore(value: 0)
        defer { testOver.signal() }

        #expect(throws: AudioError.self) {
            try recorder.open(inputFormat: try hardware(), startMicrophone: {
                _ = testOver.wait(timeout: .now() + 20)
            })
        }
        #expect(rooms.withLock { $0 } == 1)

        #expect(throws: AudioError.self) { try recorder.start() }
        #expect(rooms.withLock { $0 } == 1, "the press got as far as the recording file")
        #expect(!recorder.isRecording)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// The recorder forwards to the sink through the I/O queue. The refusal
    /// during a recording is not reachable from here without a microphone; it
    /// is covered in `RecordingSink`, where the real guard lives.
    @Test("the recorder forgets the samples and touches no file")
    func recorderForgetsLastRecording() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("RIFF".utf8).write(to: url)
        let recorder = AudioRecorder(destination: url)

        #expect(recorder.forgetLastSamples())
        #expect(recorder.lastSamples.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path), "files are the kept audio's to delete")
    }
}

/// The meter exists to answer one question: is sound coming in? So what gets
/// tested is precisely the distinction between silence and sound — not the looks.
@Suite("Microphone input level")
struct AudioLevelTests {

    @Test("absolute silence gives zero")
    func silenceIsZero() {
        #expect(AudioLevel.rms([Float](repeating: 0, count: 1024)) == 0)
        #expect(AudioLevel.normalized(rms: 0) == 0)
    }

    /// The case that motivates the item: a muted microphone delivers near-zero
    /// samples, and that has to show up as silence, not as a trembling bar.
    @Test("noise below the -50 dBFS floor counts as silence")
    func noiseFloorIsSilence() {
        // -60 dBFS: room noise on a laptop microphone.
        let quiet = AudioLevel.normalized(rms: 0.001)
        #expect(quiet == 0, "got \(quiet) — below the floor the bar cannot move")
    }

    @Test("normal speech sits mid-scale, not glued to the floor")
    func speechIsVisible() {
        // ~0.05 RMS is speech at conversation volume.
        let level = AudioLevel.normalized(rms: 0.05)
        #expect(level > 0.3 && level < 0.9,
                "got \(level) — a linear scale would leave speech nearly invisible")
    }

    @Test("clipping saturates at 1, does not go past")
    func clippingClamps() {
        #expect(AudioLevel.normalized(rms: 1.0) == 1)
        #expect(AudioLevel.normalized(rms: 4.0) == 1, "above 0 dBFS it stays 1")
    }

    @Test("the RMS follows the signal's energy")
    func rmsFollowsEnergy() {
        let low = AudioLevel.rms([Float](repeating: 0.1, count: 512))
        let high = AudioLevel.rms([Float](repeating: 0.5, count: 512))
        #expect(high > low)
        #expect(abs(low - 0.1) < 0.0001, "constant signal: the RMS is the value itself")
    }

    @Test("empty array does not break")
    func emptyIsSafe() {
        #expect(AudioLevel.rms([]) == 0)
    }
}
