import AudioToolbox
import AVFoundation
import os

/// The format Whisper consumes: 16 kHz, mono.
public enum AudioSpec {
    public static let sampleRate: Double = 16_000
    public static let channels: AVAudioChannelCount = 1

    /// In-memory processing format: float32, which is what AVAudioConverter produces.
    public static var processing: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: sampleRate,
                      channels: channels,
                      interleaved: false)!
    }

    /// On-disk format: 16-bit little-endian PCM. AVAudioFile converts from
    /// float32 to integer when writing.
    public static var fileSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }
}

// The cases hold text, not AVFoundation objects: `Error` implies `Sendable` in
// Swift 6, and AVAudioFormat is not. The text is all the message uses.
public enum AudioError: Error, CustomStringConvertible {
    case converterUnavailable(from: String)
    case bufferAllocationFailed
    case conversionFailed(String)
    case microphoneNotAnswering

    public var description: String {
        switch self {
        case .converterUnavailable(let f):
            return "could not convert from \(f) to 16 kHz mono"
        case .bufferAllocationFailed:
            return "failed to allocate audio buffer"
        case .conversionFailed(let e):
            return "audio conversion failed: \(e)"
        case .microphoneNotAnswering:
            return "the microphone is not answering. Stop any other app that is using it, then try again"
        }
    }
}

extension AVAudioFormat {
    /// Short description for error messages: "48000 Hz / 2 channel(s)".
    var shortDescription: String {
        "\(Int(sampleRate)) Hz / \(channelCount) channel(s)"
    }
}

/// Converts audio from the hardware format to 16 kHz mono.
///
/// A separate unit from the recorder on purpose: it is the part that can be
/// tested without a microphone, and it is where the easy-to-make mistake lives.
public final class Resampler {
    public let inputFormat: AVAudioFormat
    public let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    public init(inputFormat: AVAudioFormat) throws {
        let output = AudioSpec.processing
        guard let converter = AVAudioConverter(from: inputFormat, to: output) else {
            throw AudioError.converterUnavailable(from: inputFormat.shortDescription)
        }
        self.inputFormat = inputFormat
        self.outputFormat = output
        self.converter = converter
    }

    /// Converts one buffer, returning everything the converter produced.
    ///
    /// Returns a list because a single `convert` call does not exhaust the
    /// converter: it fills up to the output buffer's capacity and keeps the
    /// rest. Going up from 8 kHz to 16 kHz that overflowed and the excess was
    /// silently lost.
    public func convert(_ input: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer] {
        // The buffer sits in a lock, not in a `var` captured by the block.
        //
        // Since the macOS 26.0 SDK, `AVAudioConverterInputBlock` reaches Swift as
        // `@Sendable`, and a `@Sendable` block cannot capture a `var` nor an
        // `AVAudioPCMBuffer`, which is not `Sendable`. The previous version — with
        // `var supplied` and `input` captured directly — compiled on the toolchain
        // the project was born on (version not recorded) and gives three errors on
        // SDK 26.2 with Swift 6.2.3, without a line having changed. See
        // docs/pitfalls.md.
        //
        // `OSAllocatedUnfairLock` is `Sendable` and holds non-Sendable state via
        // `uncheckedState`: the hop stays compiler-checked, with no `@unchecked
        // Sendable` asserted by me. The block's contract does not change — it
        // hands over the buffer once and answers `.noDataNow` on later calls.
        //
        // What Apple documents: the `convert(to:error:withInputFrom:)` parameter
        // is non-escaping, so the block only runs while the call is in progress.
        // What it does not document: on which thread. The lock costs nanoseconds
        // per call and makes the answer irrelevant.
        let pending = OSAllocatedUnfairLock<AVAudioPCMBuffer?>(uncheckedState: input)
        return try pump { _, status in
            let buffer = pending.withLockUnchecked { slot -> AVAudioPCMBuffer? in
                let taken = slot
                slot = nil
                return taken
            }
            guard let buffer else {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return buffer
        }
    }

    /// Empties the filter at the end of the recording.
    ///
    /// The converter holds samples inside the resampling filter between calls.
    /// During recording that does not matter: the residue comes out on the next
    /// call. At the end, it matters — without emptying, the last piece of speech
    /// is discarded, and that is where the end of the sentence usually is.
    ///
    /// After draining the converter is no longer usable; the instance dies with the recording.
    public func drain() throws -> [AVAudioPCMBuffer] {
        try pump { _, status in
            status.pointee = .endOfStream
            return nil
        }
    }

    /// Calls the converter until it stops producing.
    private func pump(_ block: @escaping AVAudioConverterInputBlock) throws -> [AVAudioPCMBuffer] {
        var produced: [AVAudioPCMBuffer] = []
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 8192) else {
                throw AudioError.bufferAllocationFailed
            }
            var conversionError: NSError?
            let status = converter.convert(to: out, error: &conversionError, withInputFrom: block)
            if let conversionError {
                throw AudioError.conversionFailed(conversionError.localizedDescription)
            }
            if out.frameLength > 0 { produced.append(out) }
            // .haveData with a full buffer means there is still output held back.
            guard status == .haveData, out.frameLength > 0 else { break }
        }
        return produced
    }
}

extension AVAudioPCMBuffer {
    /// Independent copy of the contents.
    ///
    /// The buffer handed to the tap is reused by AVAudioEngine as soon as the
    /// callback returns. Taking it to another queue without copying is reading
    /// memory that has already been overwritten.
    func deepCopy() -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32,
              let source = floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength),
              let destination = copy.floatChannelData else { return nil }
        copy.frameLength = frameLength
        for channel in 0..<Int(format.channelCount) {
            destination[channel].update(from: source[channel], count: Int(frameLength))
        }
        return copy
    }
}

/// How a recording ended, as the recorder saw it: what the file holds, whether
/// anything went wrong, and how many samples are in memory.
///
/// The cycle decides from this, at the release. `stop()` used to give a `nil`
/// URL when closing the file failed, and the dictation was dropped with every
/// sample still in memory.
public struct RecordingEnd: Equatable, Sendable {
    public enum File: Equatable, Sendable {
        /// Everything in memory is in `recording.wav` too.
        case complete
        /// The file failed midway: it holds what was written before.
        case incomplete
        /// No file this dictation: it did not open, or an older one was in the way.
        case none
    }

    public let file: File
    /// A write, a conversion, the file or its folder: any error this dictation.
    public let errored: Bool
    public let samples: Int

    public init(file: File, errored: Bool, samples: Int) {
        self.file = file
        self.errored = errored
        self.samples = samples
    }
}

/// Where the converted samples are written. `AVAudioFile` in the app; a
/// parameter so a test can refuse a write in the middle, the way a full disk
/// does, without filling one.
public protocol AudioFileWriting: AnyObject {
    func write(from buffer: AVAudioPCMBuffer) throws
}

extension AVAudioFile: AudioFileWriting {}

/// The hardware-to-16 kHz conversion. `Resampler` in the app; a parameter so a
/// conversion error, which loses that buffer for real, can be exercised.
public protocol AudioConverting: AnyObject {
    func convert(_ input: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer]
    func drain() throws -> [AVAudioPCMBuffer]
}

extension Resampler: AudioConverting {}

/// Writes the WAV: conversion, drain and discard.
///
/// Separated from `AudioRecorder` on purpose. The part that decides whether the
/// file survives or is deleted is exactly the one the DoD says to guarantee, and
/// it does not need a microphone to be exercised. Before, it could only be
/// tested by speaking.
///
/// Memory comes before the disk (2026-12-21). The file is the dictation's
/// backup copy, kept until the audio becomes text, and the lack of it never
/// stops or shortens a dictation. Each sample goes into memory before the file
/// is written; after the first error writing, the file is dropped for the rest
/// of that dictation, one warning goes up, and the samples go on. A file or a
/// folder that does not open at the start is the same. Before, a write error
/// skipped the sample, and a file that did not open stopped the recording.
///
/// Not safe for concurrent use: the caller serializes access.
public final class RecordingSink {
    /// What `begin`, `append` and `finish` have to say. A warning reaches the
    /// icon (`recorderFailed`, by the `falha-alta` pattern, since log alone
    /// does not count); a log line only reaches the log.
    public enum Notice: Equatable, Sendable {
        case warning(String)
        case log(String)
    }

    public typealias Open = (URL) throws -> AudioFileWriting
    public typealias MakeConverter = (AVAudioFormat) throws -> AudioConverting

    public let destination: URL
    private let makeRoom: () -> (free: Bool, note: String?)
    private let open: Open
    private let makeConverter: MakeConverter
    private var file: AudioFileWriting?
    private var converter: AudioConverting?
    private var discarded = false
    /// Whether this dictation opened `destination`, so a cancel deletes only
    /// a file it wrote and never an older one left in the way.
    private var opened = false
    private var fileState = RecordingEnd.File.none
    private var errored = false

    /// The already-converted samples, accumulated in memory.
    ///
    /// The transcription reads from here, not by re-reading the WAV. A 30 s
    /// dictation is ~1.9 MB.
    public private(set) var samples: [Float] = []

    /// `makeRoom` runs before the file opens, and says whether `destination`
    /// is free: `KeptAudio.makeRoom` moves an older `recording.wav` out of the
    /// way, and a file it could not move is never written over.
    public init(destination: URL,
                makeRoom: @escaping () -> (free: Bool, note: String?) = { (true, nil) },
                open: @escaping Open = { try AVAudioFile(forWriting: $0, settings: AudioSpec.fileSettings) },
                converter: @escaping MakeConverter = { try Resampler(inputFormat: $0) }) {
        self.destination = destination
        self.makeRoom = makeRoom
        self.open = open
        self.makeConverter = converter
    }

    /// A recording is in progress: from `begin` to `finish`.
    public var isRecording: Bool { converter != nil }

    /// Throws only when the converter does not open: without it there are no
    /// samples, and nothing on disk has been touched yet.
    public func begin(inputFormat: AVAudioFormat) throws -> [Notice] {
        converter = try makeConverter(inputFormat)
        file = nil
        opened = false
        fileState = .none
        discarded = false
        errored = false
        samples.removeAll(keepingCapacity: true)

        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            errored = true
            return [.warning("the folder for the recording file could not be created (\(KeptAudio.code(error))): "
                + "the recording goes on in memory")]
        }
        var notices: [Notice] = []
        let room = makeRoom()
        if let note = room.note { notices.append(.log(note)) }
        guard room.free else { return notices }
        do {
            file = try open(destination)
            opened = true
            fileState = .complete
        } catch {
            errored = true
            notices.append(.warning("the recording file could not be opened (\(KeptAudio.code(error))): "
                + "the recording goes on in memory"))
        }
        return notices
    }

    public func append(_ buffer: AVAudioPCMBuffer) -> [Notice] {
        guard let converter else { return [] }
        do {
            return store(try converter.convert(buffer))
        } catch {
            errored = true
            return [.warning("recording interrupted: \(error)")]
        }
    }

    /// Memory first, then the file while it still takes writes.
    private func store(_ chunks: [AVAudioPCMBuffer]) -> [Notice] {
        var notices: [Notice] = []
        for chunk in chunks where chunk.frameLength > 0 {
            collect(chunk)
            guard let file else { continue }
            do {
                try file.write(from: chunk)
            } catch {
                self.file = nil
                fileState = .incomplete
                errored = true
                notices.append(.warning("the recording file could not be written (\(KeptAudio.code(error))): "
                    + "the recording goes on in memory"))
            }
        }
        return notices
    }

    private func collect(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    public func discard() { discarded = true }

    /// Forgets the last dictation's samples. "Clear History" calls this; the
    /// files are `KeptAudio`'s to delete. Refuses while recording: in
    /// hands-free mode the menu opens with a recording in progress, and those
    /// samples are the dictation the person is making.
    @discardableResult
    public func forgetSamples() -> Bool {
        guard !isRecording else { return false }
        samples.removeAll(keepingCapacity: false)
        return true
    }

    /// Closes the file and says how the recording ended, or nil when it was
    /// discarded or never began. Idempotent.
    public func finish() -> (end: RecordingEnd?, notices: [Notice]) {
        guard let converter else { return (nil, []) }
        defer { self.converter = nil; self.file = nil }
        if discarded {
            file = nil
            samples.removeAll(keepingCapacity: false)
            if opened { try? FileManager.default.removeItem(at: destination) }
            return (nil, [])
        }
        var notices: [Notice]
        do {
            notices = store(try converter.drain())
        } catch {
            errored = true
            notices = [.warning("end of recording lost: \(error)")]
        }
        // Releasing the `AVAudioFile` is what writes the sizes into the header.
        file = nil
        return (RecordingEnd(file: fileState, errored: errored, samples: samples.count), notices)
    }
}

/// Input level for the recording indicator, from 0 to 1.
///
/// Exists because the overlay drew exactly the same thing — static red dot and
/// "listening…" — with the microphone working, muted, or pointed at the wrong
/// input. The result was an empty transcription with no clue as to why, which is
/// silent degradation and this project treats it as an error.
///
/// Pure on purpose: silence, speech and clipping are exercisable without a microphone.
public enum AudioLevel {
    /// Below this is silence for drawing purposes.
    ///
    /// -50 dBFS, not -60: on a laptop microphone the room noise and the fan sit
    /// around -55 dBFS, and with the lower floor the bar moved on its own in a
    /// silent room — which would destroy precisely the question the meter exists
    /// to answer.
    public static let floorDB: Float = -50

    /// Converts energy into bar height, on the scale the ear measures with.
    ///
    /// Linear does not work: normal speech sits around 0.05 RMS, and a linear bar
    /// would barely leave the floor with someone speaking loudly.
    public static func normalized(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        guard db > floorDB else { return 0 }
        let linear = min(1, (db - floorDB) / -floorDB)
        // Exponent < 1 opens up the bottom of the scale.
        //
        // With dB alone, conversational speech sat at 0.48 and the drawing barely
        // left the middle: the bars varied by a few pixels and the meter looked
        // dead even with someone speaking.
        return pow(linear, 0.65)
    }

    public static func rms(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            return rms(base, count: buffer.count)
        }
    }

    /// The pointer version is the one the tap uses: it runs on the real-time
    /// audio thread and cannot allocate an array per buffer.
    static func rms(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count { sum += samples[i] * samples[i] }
        return (sum / Float(count)).squareRoot()
    }
}

/// Records from the microphone into memory, and to a 16 kHz mono WAV as the
/// backup copy.
public final class AudioRecorder {
    public let destination: URL

    // The engine is born and dies with each dictation, instead of living with the
    // app. A stopped but alive AVAudioEngine keeps the input node configured, and
    // macOS keeps counting the app as a microphone user — the orange indicator in
    // the menu bar stays lit the whole time. In an app whose argument is privacy
    // that is unacceptable even if it is only an indicator.
    private var engine: AVAudioEngine?

    /// Serial queue that owns the sink: its file, its converter and its samples.
    ///
    /// The tap runs on the real-time audio thread and the shutdown runs on main.
    /// Before, both touched the same file and the same converter with no
    /// synchronization — and the compiler did not complain, because
    /// `AVAudioNodeTapBlock` is not marked `Sendable`. Concentrating all mutation
    /// on this queue fixes the race without blocking the audio thread: the tap
    /// only copies and dispatches.
    private let io = DispatchQueue(label: "com.nevertype.audio-io")
    let sink: RecordingSink

    /// Bounds the wait for the microphone, and owns a start that ran past it.
    private let microphone: MicrophoneStart

    public private(set) var isRecording = false

    /// Samples of the last completed dictation, in 16 kHz mono. Empty if cancelled.
    public private(set) var lastSamples: [Float] = []

    /// Called when the recording fails midway. Without this, the error died in a
    /// stderr that goes nowhere when the app is opened from Finder: the icon
    /// stayed red and `stop()` returned the URL as if it had worked.
    /// Set once, before the first recording.
    public var onError: (@MainActor @Sendable (String) -> Void)?

    /// Input level during recording, from 0 to 1. Same contract as `onError`:
    /// set once, before the first recording.
    public var onLevel: (@MainActor @Sendable (Float) -> Void)?

    /// Lets the app persist the input-routing diagnostic for Finder launches.
    /// Set once before the first recording. Receives the message without a log prefix.
    public var onDiagnostic: (@MainActor @Sendable (String) -> Void)?

    /// `makeRoom` is `KeptAudio.makeRoom` in the app: run on the I/O queue
    /// before each dictation opens `destination`.
    public convenience init(destination: URL,
                            makeRoom: @escaping @Sendable () -> (free: Bool, note: String?) = { (true, nil) }) {
        self.init(destination: destination, makeRoom: makeRoom, microphone: MicrophoneStart())
    }

    /// `microphone` is a parameter so a test can set a short deadline.
    init(destination: URL,
         makeRoom: @escaping @Sendable () -> (free: Bool, note: String?) = { (true, nil) },
         microphone: MicrophoneStart) {
        self.destination = destination
        self.sink = RecordingSink(destination: destination, makeRoom: makeRoom)
        self.microphone = microphone
    }

    public func start() throws {
        guard !isRecording else { return }
        // Before anything of CoreAudio: a start that ran past the deadline is
        // still inside it, and reading a device could wait on the same thing.
        guard !microphone.isPending else { throw AudioError.microphoneNotAnswering }

        let engine = AVAudioEngine()
        self.engine = engine
        // If anything below throws, `isRecording` stays false and `stop()` exits
        // through the guard without releasing anything — the engine would stay
        // alive at rest, with the microphone indicator lit, which is exactly what
        // per-dictation creation exists to avoid. The file goes with it, in
        // `open(inputFormat:startMicrophone:closeMicrophone:)`.
        //
        // Past the deadline the engine is not this thread's to reset: it is
        // inside `start()` in another, and the reset would wait for it. The
        // abandoned start closes it.
        var started = false
        defer {
            if !started {
                if !microphone.isPending { self.engine?.reset() }
                self.engine = nil
            }
        }

        // Opening the AirPods Pro mic switched the headset from A2DP to HFP on
        // each dictation. The measured WAV began with 1.4 s of exact zeros, and
        // speech started at 1.5 s. Route this engine alone so playback stays
        // in A2DP, then read the format the converter will actually receive.
        // Switching microphones between dictations can change the input node's
        // format. Reading it at each start keeps the converter from using a
        // format cached for the previous microphone.
        let defaultInput = InputRouting.defaultInput()
        let inputs = InputRouting.inputDevices()
        let lidClosed = InputRouting.lidClosed()
        let input = engine.inputNode
        let hardwareFormat = InputRouting.prepare(defaultInput: defaultInput, inputs: inputs, lidClosed: lidClosed) { id in
            guard let unit = input.audioUnit else { return nil }
            var deviceID = id
            return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                        0, &deviceID, UInt32(MemoryLayout.size(ofValue: deviceID)))
        } readFormat: {
            input.outputFormat(forBus: 0)
        } log: { line in
            reportDiagnostic(line)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: hardwareFormat) { [weak self] buffer, _ in
            // On the audio thread, only copy and leave. Converting and writing
            // happen on the I/O queue.
            guard let self else { return }
            // The level comes from here, before the copy: it is 4096
            // multiplications, and waiting for the I/O queue would lag the
            // indicator behind the voice. `Task { @MainActor in }` and not
            // `assumeIsolated`: the audio thread is definitely not main.
            if let onLevel = self.onLevel, let channel = buffer.floatChannelData?[0] {
                // Four readings per buffer, not one.
                //
                // The tap's buffer has 4096 frames, 85 ms at ~48 kHz. One level
                // per buffer gave 12 frames per second, and the meter looked
                // frozen even during speech. Slicing here quadruples the rate
                // without touching the buffer size, that is, without touching the
                // path that records the audio.
                let total = Int(buffer.frameLength)
                let slices = 4
                let size = total / slices
                guard size > 0 else { return }
                var levels: [Float] = []
                for i in 0..<slices {
                    levels.append(AudioLevel.normalized(
                        rms: AudioLevel.rms(channel + i * size, count: size)))
                }
                Task { @MainActor in for level in levels { onLevel(level) } }
            }
            guard let copy = buffer.deepCopy() else { return }
            self.io.async { self.append(copy) }
        }
        engine.prepare()

        // In a lock, like the buffer in `Resampler.convert`: the engine is not
        // `Sendable`, and the hop to the thread that starts it stays checked by
        // the compiler. This thread waits while that one uses it, and lets go
        // of it for good at the deadline.
        let handedOver = OSAllocatedUnfairLock<AVAudioEngine?>(uncheckedState: engine)
        try open(inputFormat: hardwareFormat, startMicrophone: {
            try handedOver.withLockUnchecked { $0 }?.start()
        }, closeMicrophone: {
            handedOver.withLockUnchecked { engine in
                engine?.inputNode.removeTap(onBus: 0)
                engine?.stop()
                engine?.reset()
                // Releasing the instance is what frees the microphone.
                engine = nil
            }
        })
        started = true
    }

    /// The file opens before the microphone, and a microphone that does not
    /// start takes the file with it: it used to stay open after
    /// `engine.start()` threw, and the next "Clear History" found a recording
    /// in progress that was not. A file that does not open is a warning, not a
    /// refusal: the dictation records to memory (`RecordingSink`). Separate
    /// from `start()` so a test can hand in a microphone that refuses, or one
    /// that does not answer (`MicrophoneStart`): then `closeMicrophone` closes
    /// whatever it opened after everybody stopped waiting.
    func open(inputFormat: AVAudioFormat,
              startMicrophone: @escaping @Sendable () throws -> Void,
              closeMicrophone: @escaping @Sendable () -> Void = {}) throws {
        let notices = try io.sync { try self.sink.begin(inputFormat: inputFormat) }
        deliver(notices)
        do {
            try microphone.run(startMicrophone, close: closeMicrophone)
        } catch {
            io.sync { self.sink.discard(); _ = self.sink.finish() }
            throw error
        }
        isRecording = true
    }

    /// Converts and writes. Always on the I/O queue.
    private func append(_ buffer: AVAudioPCMBuffer) {
        deliver(sink.append(buffer))
    }

    private func deliver(_ notices: [RecordingSink.Notice]) {
        for notice in notices {
            switch notice {
            case .warning(let message): report(message)
            case .log(let message): reportDiagnostic(message)
            }
        }
    }

    private func report(_ message: String) {
        FileHandle.standardError.write(Data("nevertype: \(message)\n".utf8))
        // `Task { @MainActor in }` instead of assuming isolation: the hop is
        // checked by the compiler, not asserted by me.
        if let onError { Task { @MainActor in onError(message) } }
    }

    func reportDiagnostic(_ message: String, stderr: FileHandle = .standardError) {
        if let onDiagnostic {
            Task { @MainActor in onDiagnostic(message) }
        } else {
            stderr.write(Data("nevertype: \(message)\n".utf8))
        }
    }

    /// Stops and says how the recording ended. Nil if it was cancelled.
    @discardableResult
    public func stop() -> RecordingEnd? {
        guard isRecording else { return nil }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        // Releasing the instance is what makes macOS actually free the microphone.
        engine = nil
        isRecording = false

        // `sync` works as a barrier: waits for any in-flight append to finish
        // before draining and closing. `removeTap` does not guarantee that no
        // callback is running.
        var result: (end: RecordingEnd?, notices: [RecordingSink.Notice]) = (nil, [])
        io.sync {
            result = self.sink.finish()
            self.lastSamples = self.sink.samples
        }
        deliver(result.notices)
        return result.end
    }

    /// Cancels: stops and deletes the file, leaving no trace.
    public func cancel() {
        guard isRecording else { return }
        io.sync { self.sink.discard() }
        stop()
    }

    /// Forgets the last dictation's samples. Called by "Clear History"; the
    /// files are `KeptAudio`'s. Does nothing during a recording: those samples
    /// are the dictation in progress. The guard that counts is the
    /// `RecordingSink`'s, exercised in tests; this one reads the same fact from
    /// the recorder's side, so as not to even enter the I/O queue, and it is the
    /// only part of this path the test cannot reach without a microphone.
    @discardableResult
    public func forgetLastSamples() -> Bool {
        guard !isRecording else { return false }
        var forgot = false
        io.sync { forgot = self.sink.forgetSamples() }
        lastSamples = []
        return forgot
    }
}
