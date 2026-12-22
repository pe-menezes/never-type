import CWhisper
import Foundation

/// Where the model lives once installed.
public enum ModelStore {
    public static let fileName = "ggml-large-v3-turbo-q5_0.bin"
    public static let voiceActivityFileName = "ggml-silero-v6.2.0.bin"

    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NeverType/models")
    }

    public static var modelURL: URL { directory.appendingPathComponent(fileName) }

    /// The VAD model ships inside the app. During development it comes from the
    /// verified whisper.cpp vendor directory that `build-app.sh` produces.
    ///
    /// Silence at the end of a 28.6 s recording produced an invented final
    /// question in daily use on 2026-09-06. That recording is gone, and
    /// re-transcribing its 16-bit copy already dropped the question, so it
    /// cannot serve as an A/B for this filter.
    ///
    /// The reproduction that can: 26 s of `fixtures/04-long-dictation.wav`
    /// ending at a natural pause, followed by 2.2 s of low-level noise. Without
    /// VAD the text gains `E aí,` after the last real word; with VAD it stops
    /// at the word. Deterministic across repeated runs.
    ///
    /// Keeping this small model beside the executable also preserves the app's
    /// no-network-at-runtime guarantee.
    public static var voiceActivityModelURL: URL {
        if let bundled = Bundle.main.url(
            forResource: voiceActivityFileName.replacingOccurrences(of: ".bin", with: ""),
            withExtension: "bin"
        ) {
            return bundled
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("vendor/whisper")
            .appendingPathComponent(voiceActivityFileName)
    }

    /// Size floor, in bytes: 400 MB for a 547 MB model.
    ///
    /// The magic alone is not enough, and the gap is serious: a truncated file
    /// starts with the right 4 bytes, whisper.cpp accepts it as an "empty model
    /// for testing" and returns a **valid** context — and the first inference
    /// kills the process with `std::out_of_range`, a C++ exception no Swift `try`
    /// intercepts. The app warns about nothing: it simply does not open.
    ///
    /// Proportional to the real artifact, not to a theoretical minimum: until
    /// 2026-08-29 the floor was 50 MB, justified by the smallest candidate on the
    /// bench (181 MB) — but the app only loads `fileName`, which is 547 MB, and
    /// 50 MB approved a download interrupted at any point above that. The same
    /// 400 holds in `install.sh`, `verify-install.sh` and, for this model, `setup-bench.sh`;
    /// `fetch-model.sh` checks the pinned sha256. Changing it here requires changing it there.
    public static let minimumBytes = 400 * 1024 * 1024
    /// 864 KB for the Silero v6.2 model bundled by the pinned whisper.cpp tree.
    public static let minimumVoiceActivityBytes = 800 * 1024

    /// The ggml magic is written as a little-endian uint32, so the bytes in the
    /// file come out reversed: `6c6d6767`, which read as text becomes "lmgg",
    /// not "ggml". Checking the text directly rejects every valid model — a
    /// mistake already made in this project.
    public static func isValid(_ url: URL) -> Bool {
        isValid(url, minimumBytes: minimumBytes)
    }

    /// Applies the same structural check to the much smaller VAD model.
    public static func isValidVoiceActivityModel(_ url: URL) -> Bool {
        isValid(url, minimumBytes: minimumVoiceActivityBytes)
    }

    private static func isValid(_ url: URL, minimumBytes: Int) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        guard let size else { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let magic = (try? handle.read(upToCount: 4)) ?? Data()
        return isValid(magic: magic, size: size, minimumBytes: minimumBytes)
    }

    /// The rule itself, separated from the disk read.
    ///
    /// That way the size floor can be tested without writing 400 MB on every run
    /// of the suite. (The test for the on-disk path uses a sparse file for the
    /// same reason.)
    public static func isValid(magic: Data, size: Int) -> Bool {
        isValid(magic: magic, size: size, minimumBytes: minimumBytes)
    }

    private static func isValid(magic: Data, size: Int, minimumBytes: Int) -> Bool {
        guard size >= minimumBytes else { return false }
        guard magic.count == 4 else { return false }
        return magic.map { String(format: "%02x", $0) }.joined() == "6c6d6767"
    }
}

public enum TranscriberError: Error, CustomStringConvertible {
    case modelMissing(URL)
    case modelInvalid(URL)
    case voiceActivityModelMissing(URL)
    case voiceActivityModelInvalid(URL)
    case contextFailed
    case inferenceFailed(Int32)

    public var description: String {
        switch self {
        case .modelMissing(let u):
            return "model not found at \(u.path). Run scripts/fetch-model.sh"
        case .modelInvalid(let u):
            return "the file at \(u.path) is not a complete ggml model (truncated or corrupt). Run scripts/fetch-model.sh"
        case .voiceActivityModelMissing(let u):
            return "voice activity model not found at \(u.path). Rebuild and reinstall NeverType"
        case .voiceActivityModelInvalid(let u):
            return "the voice activity model at \(u.path) is truncated or corrupt. Rebuild and reinstall NeverType"
        case .contextFailed:
            return "could not load the model into memory. Close other apps to free memory or, if that does not help, run scripts/fetch-model.sh"
        case .inferenceFailed(let code):
            return "transcription failed (code \(code))"
        }
    }
}

/// Carries the progress closure across the C boundary.
///
/// A `@convention(c)` function pointer cannot capture anything, and whisper
/// takes the context as a `void *` beside it. This holds one immutable
/// `@Sendable` closure, which is what lets it be `Sendable` with nothing
/// asserted by hand.
private final class ProgressRelay: Sendable {
    let report: @Sendable (Int) -> Void
    init(_ report: @escaping @Sendable (Int) -> Void) { self.report = report }
}

/// Carries the language question into whisper's encoder callback.
///
/// Not `Sendable`, and it does not need to be: whisper calls the callback on
/// the thread that called `whisper_full`, inside that call, the same as the
/// progress callback above. The object is created, read and dropped there.
private final class LanguageProbe {
    let current: DictationLanguage
    /// Windows whisper has started to encode in this pass.
    var windows = 0
    /// The answer, once asked. `nil` means the question was not asked.
    var heard: DictationLanguage?
    init(current: DictationLanguage) { self.current = current }
}

/// Transcribes audio locally, with the model loaded once and kept warm.
///
/// Not safe for concurrent use: the whisper.cpp context must be used serially.
/// The caller serializes — in the app, the `TranscriptionService` actor
/// (main.swift), which makes the compiler guarantee it instead of relying on
/// dispatching through a queue.
public final class Transcriber {
    private let context: OpaquePointer
    private let voiceActivityModelURL: URL
    public private(set) var backend: String = ""
    /// Number of speech regions VAD found in the most recent real dictation.
    /// Internal so the model-backed regression test can verify that filtering
    /// ran. An empty transcript alone would also pass with VAD accidentally off.
    private(set) var voiceActivitySegmentCount = 0
    /// The language the next dictation is decoded in first: the one the
    /// previous dictation turned out to be in. Internal for the model-backed
    /// tests, which have no other way to tell a switch from a lucky decode.
    private(set) var language: DictationLanguage = .portuguese
    /// How many times the most recent dictation went through the model: 1
    /// when it was in `language`, 2 when it switched. Internal for the same
    /// tests: the redecode is the cost of a switch, and a second pass on a
    /// dictation that did not switch would double latency with no other trace.
    private(set) var passCount = 0
    /// How many times the most recent dictation asked the model for its
    /// language: 0 for silence, 1 otherwise. A pass that asks after a switch
    /// could answer the other way and cut its own text short at the second
    /// window, and with a steady voice it costs a decoder step with no trace
    /// in the text or in `passCount`.
    private(set) var questionCount = 0

    public init(modelURL: URL = ModelStore.modelURL,
                voiceActivityModelURL: URL = ModelStore.voiceActivityModelURL) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw TranscriberError.modelMissing(modelURL)
        }
        guard ModelStore.isValid(modelURL) else {
            throw TranscriberError.modelInvalid(modelURL)
        }
        guard FileManager.default.fileExists(atPath: voiceActivityModelURL.path) else {
            throw TranscriberError.voiceActivityModelMissing(voiceActivityModelURL)
        }
        guard ModelStore.isValidVoiceActivityModel(voiceActivityModelURL) else {
            throw TranscriberError.voiceActivityModelInvalid(voiceActivityModelURL)
        }

        // `ggml_backend_load_all()` was removed from here.
        //
        // It scans the executable's directory **and the current working
        // directory** looking for `libggml-<name>-*.so` to `dlopen`. With dynamic
        // linking it was necessary; with the static build the three backends
        // already come registered by the ggml registry's constructor — the audit
        // proved it with a probe that does not call it and still lists MTL, BLAS
        // and CPU. Today the hardened runtime blocks the load, but the call only
        // opened surface without delivering anything: one more entitlement line
        // and it would become arbitrary code execution in a process that holds
        // Accessibility.
        //
        // The check below is what guarantees Metal is really active.

        var params = whisper_context_default_params()
        params.use_gpu = true
        guard let ctx = whisper_init_from_file_with_params(modelURL.path, params) else {
            throw TranscriberError.contextFailed
        }
        context = ctx
        self.voiceActivityModelURL = voiceActivityModelURL

        // Enumerates the devices ggml actually registered, instead of looking
        // for the word "metal" in a log — which was the false negative caught in
        // the Part 1 audit: a CPU run's log contains dozens of lines with
        // "metal", coming from the device enumeration.
        var devices: [String] = []
        for i in 0..<ggml_backend_dev_count() {
            guard let dev = ggml_backend_dev_get(i) else { continue }
            devices.append(String(cString: ggml_backend_dev_name(dev)))
        }
        self.devices = devices
        self.usesMetal = devices.contains { $0.uppercased().contains("MTL") || $0.uppercased().contains("METAL") }
        backend = devices.joined(separator: ", ")
    }

    /// Devices registered by ggml.
    public private(set) var devices: [String] = []

    /// Whether the warm-up ran successfully. Set by whoever calls `warmUp()`.
    public var warmedUp = false

    /// If false, inference runs on the CPU — about 11x slower, measured. Not a
    /// cosmetic warning: it is the difference between the app being useful or not.
    public private(set) var usesMetal = false

    deinit { whisper_free(context) }

    /// Runs a throwaway inference before the first real dictation.
    ///
    /// **The original justification was wrong and is worth recording.** The
    /// spike measured 968 ms on the first transcription against 664 ms on the
    /// second and I attributed the difference to Metal pipeline compilation. An
    /// A/B from the audit, in cold processes, showed the real gain: ~25 ms
    /// (without warm-up 617–655 ms, with warm-up 619–634 ms). The spike's 304 ms
    /// were something else — the true "first time" cost is
    /// `ggml_metal_library_init`, measured at 6.4 s with the OS shader cache
    /// cold, and it happens inside `init`, not here.
    ///
    /// Kept anyway: it costs ~600 ms of readiness in the background, at launch,
    /// and buys ~25 ms on the first dictation. Cheap, invisible, and the return
    /// value now says whether it worked instead of pretending.
    @discardableResult
    public func warmUp() -> Bool {
        let silence = [Float](repeating: 0, count: 16_000)
        do {
            // VAD would correctly reject silence before Whisper runs. Warm-up
            // needs the opposite: one actual decoder pass so the first real
            // dictation does not pay that cost.
            //
            // It does not ask for the language either: there is no speech to
            // ask about, and the answer would set the first dictation's.
            _ = try decode(silence, useVoiceActivityDetection: false, language: language, asksLanguage: false)
            return true
        } catch {
            return false
        }
    }

    /// `prompt` is whisper's `initial_prompt`: terms the model should expect to
    /// hear. A recognition hint, not a guarantee — the guarantee comes from the
    /// replacement, which runs afterwards and does not go through the model.
    public func transcribe(_ samples: [Float],
                           prompt: String? = nil,
                           onProgress: (@Sendable (Int) -> Void)? = nil) throws -> String {
        // Portuguese or English, whichever the audio is in.
        //
        // The dictation is decoded in the language of the previous one, then
        // the model is asked which of the two it heard. Only a switch pays a
        // second pass, and that pass does not ask again: one question per
        // dictation, so a borderline voice cannot bounce between languages.
        //
        // Not `language = "auto"`, which whisper.cpp answers by running the
        // encoder a second time over the first window: ~500 ms more on every
        // dictation, measured 2026-12-22. The question here is one decoder
        // step over what the encoder already holds, 2 to 25 ms on a loaded
        // machine. With the language fixed at "pt", 6 of 24 native English
        // utterances came back translated into Portuguese.
        passCount = 1
        questionCount = 0
        let first = try decode(samples, prompt: prompt, onProgress: onProgress,
                               useVoiceActivityDetection: true, language: language, asksLanguage: true)
        if first.heard != nil { questionCount += 1 }
        guard let heard = first.heard, heard != language else { return first.text }
        passCount = 2
        let second = try decode(samples, prompt: prompt, onProgress: onProgress,
                                useVoiceActivityDetection: true, language: heard, asksLanguage: false)
        // Only after the second pass came back: a pass that throws leaves the
        // next dictation in the language this one started in.
        language = heard
        if second.heard != nil { questionCount += 1 }
        return second.text
    }

    /// Which of the two languages the audio the encoder last processed is in.
    ///
    /// One decoder step from the start-of-transcript token, then the logits of
    /// the two language tokens, which is how whisper.cpp's own detection reads
    /// them (`whisper_lang_auto_detect_with_state`, v1.9.2) minus its encoder
    /// run. A failed step keeps `current`.
    private static func askLanguage(_ context: OpaquePointer, speechSeconds: Double,
                                    current: DictationLanguage) -> DictationLanguage {
        var start = whisper_token_sot(context)
        guard whisper_decode(context, &start, 1, 0, 4) == 0, let logits = whisper_get_logits(context) else {
            return DictationLanguage.heard(portugueseLogit: nil, englishLogit: nil, speechSeconds: speechSeconds, current: current)
        }
        func logit(_ language: DictationLanguage) -> Float {
            logits[Int(whisper_token_lang(context, whisper_lang_id(language.rawValue)))]
        }
        return DictationLanguage.heard(portugueseLogit: logit(.portuguese),
                                       englishLogit: logit(.english),
                                       speechSeconds: speechSeconds,
                                       current: current)
    }

    private func decode(_ samples: [Float],
                        prompt: String? = nil,
                        onProgress: (@Sendable (Int) -> Void)? = nil,
                        useVoiceActivityDetection: Bool,
                        language: DictationLanguage,
                        asksLanguage: Bool) throws -> (text: String, heard: DictationLanguage?) {
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        // Timestamps stay on, and the text still comes out without them.
        //
        // `whisper_full_get_segment_text` returns the segment's text, so no
        // timestamp reaches the output. What they decide is where the next 30 s
        // window starts. With `no_timestamps = true` whisper.cpp has nothing to
        // compute that advance from and steps a blind 30 s, cutting mid
        // sentence. The next window then opens with no sentence boundary, the
        // decoder degenerates into repetition, and when confidence drops the
        // whole window is discarded (`whisper_full_with_state`, v1.9.2).
        //
        // Inside a single window nothing changes, which is why this shipped:
        // every dictation until then was shorter than 30 s. Measured 2026-09-05
        // over 460 s of speech, same model and same audio: 645 of 1120 words
        // with it on, 1101 with it off. It was also slower, 23.7 s of wall clock
        // against 15.2 s, because the repetition loop burns tokens and trips the
        // temperature fallback.
        params.no_timestamps = false
        params.n_threads = 4

        // Whisper is trained to continue plausible text and can do exactly
        // that over silence. A 2.2 s tail repeatedly became a question the
        // speaker never said. Silero removes non-speech before decoding. Half
        // a second is kept as a natural pause boundary, and 200 ms of padding
        // protects quiet consonants at both edges of every detected region.
        params.vad = useVoiceActivityDetection
        params.vad_params.min_speech_duration_ms = 100
        params.vad_params.min_silence_duration_ms = 500
        params.vad_params.speech_pad_ms = 200

        // Progress, from 0 to 100, so a long dictation is not a still dot.
        //
        // whisper calls this on the thread that called `whisper_full`, inside
        // the seek loop, so the relay is read on the same thread that set it up
        // and dies with the call. Under a second nobody sees the value move. On
        // the 404 s recording the suite transcribes it runs for 13 s, and until
        // 2026-09-05 that whole time was a pulsing dot with nothing behind it.
        let relay = onProgress.map(ProgressRelay.init)
        if let relay {
            params.progress_callback_user_data = Unmanaged.passUnretained(relay).toOpaque()
            params.progress_callback = { _, _, progress, context in
                guard let context else { return }
                Unmanaged<ProgressRelay>.fromOpaque(context).takeUnretainedValue().report(Int(progress))
            }
        }

        // Above one window, the question is asked before the second window is
        // encoded, while the encoder still holds the first. Asking at the end
        // instead would pay every window in the wrong language before the
        // redecode. A switch returns `false`, which breaks whisper's window
        // loop and makes `whisper_full` return 0 with a partial text; `decode`
        // hands back the answer and `transcribe` throws that text away by
        // decoding the whole dictation again. Measured 2026-12-22 on a 46 s
        // Portuguese dictation: the text came out identical with and without
        // the question in the middle.
        let probe = asksLanguage ? LanguageProbe(current: language) : nil
        if let probe {
            params.encoder_begin_callback_user_data = Unmanaged.passUnretained(probe).toOpaque()
            params.encoder_begin_callback = { context, _, data in
                guard let context, let data else { return true }
                let probe = Unmanaged<LanguageProbe>.fromOpaque(data).takeUnretainedValue()
                probe.windows += 1
                guard probe.windows == 2 else { return true }
                // The first window behind this one holds 30 s of speech, so
                // the length never limits the answer here.
                let heard = Transcriber.askLanguage(context, speechSeconds: 30, current: probe.current)
                probe.heard = heard
                return heard == probe.current
            }
        }

        var text = ""
        var failure: Int32 = 0

        // The C pointers need to stay alive during `whisper_full`, which is why
        // the call happens inside the nested `withCString` instead of keeping the
        // pointers in variables.
        func run(_ params: whisper_full_params) {
            voiceActivitySegmentCount = 0
            let code = whisper_full(context, params, samples, Int32(samples.count))
            guard code == 0 else { failure = code; return }
            let textSegmentCount = whisper_full_n_segments(context)
            // Read only when this call produced text, because whisper.cpp keeps
            // the previous VAD result when a run finds no speech.
            //
            // In the pinned v1.9.2, `whisper_vad_filter` clears
            // `state->vad_segments` inside the branch it takes when at least one
            // segment was found, so a silent run leaves the earlier vector in
            // place and `whisper_full_n_vad_segments` reports it. Measured on
            // one reused Transcriber, which is how `main.swift` holds it: 6.1 s
            // of speech reports 1, and the two silent dictations after it report
            // 1 again while returning empty text.
            //
            // An empty transcript means VAD handed the decoder no samples, so 0
            // is the honest answer. `silenceAfterSpeechReportsZero` pins this.
            //
            // The seconds of speech for the language question come from the
            // same place and under the same guard: the sum of the regions VAD
            // kept, whose bounds whisper.cpp gives in hundredths of a second.
            var speechSeconds = 0.0
            if useVoiceActivityDetection, textSegmentCount > 0 {
                voiceActivitySegmentCount = Int(whisper_full_n_vad_segments(context))
                for i in 0..<Int32(voiceActivitySegmentCount) {
                    let hundredths = whisper_full_get_vad_segment_t1(context, i) - whisper_full_get_vad_segment_t0(context, i)
                    speechSeconds += Double(hundredths) / 100
                }
            }
            for i in 0..<textSegmentCount {
                text += String(cString: whisper_full_get_segment_text(context, i))
            }
            // A single window is asked here, after its text is read. Silence
            // has no window at all, and the encoder still holds the audio of
            // the dictation before it. Noise that passes VAD and gives no words
            // has no language to report, and would set the next dictation's.
            if let probe, probe.windows == 1, !text.isEmpty {
                probe.heard = Transcriber.askLanguage(context, speechSeconds: speechSeconds, current: language)
            }
        }

        // `withExtendedLifetime` and not a plain local: the relay and the probe
        // are reachable only through raw pointers inside `params`, so nothing
        // here tells the compiler they are still in use, and they may be
        // released before the call that reads them returns.
        withExtendedLifetime((relay, probe)) {
            voiceActivityModelURL.path.withCString { voiceActivityModelPath in
                params.vad_model_path = useVoiceActivityDetection ? voiceActivityModelPath : nil
                language.rawValue.withCString { language in
                    params.language = language
                    if let prompt, !prompt.isEmpty {
                        prompt.withCString { hint in
                            params.initial_prompt = hint
                            run(params)
                        }
                    } else {
                        run(params)
                    }
                }
            }
        }
        guard failure == 0 else { throw TranscriberError.inferenceFailed(failure) }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), probe?.heard)
    }
}
