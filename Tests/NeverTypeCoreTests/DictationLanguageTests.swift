import Foundation
import os
import Testing
@testable import NeverTypeCore

/// The pure rule. No model, so it runs in CI too.
@Suite("Dictation language, the rule")
struct DictationLanguageRuleTests {

    @Test("the larger logit wins, from either side")
    func largerLogitWins() {
        for current in DictationLanguage.allCases {
            #expect(DictationLanguage.heard(portugueseLogit: 1, englishLogit: 2, current: current) == .english)
            #expect(DictationLanguage.heard(portugueseLogit: 2, englishLogit: 1, current: current) == .portuguese)
        }
        // Logits are not probabilities: negative values and a suppressed
        // token at minus infinity are ordinary inputs, not failures.
        #expect(DictationLanguage.heard(portugueseLogit: -9, englishLogit: -3, current: .portuguese) == .english)
        #expect(DictationLanguage.heard(portugueseLogit: -.infinity, englishLogit: -40, current: .portuguese) == .english)
    }

    @Test("a tie keeps the current language")
    func tieKeepsCurrent() {
        for current in DictationLanguage.allCases {
            #expect(DictationLanguage.heard(portugueseLogit: 3.5, englishLogit: 3.5, current: current) == current)
        }
    }

    @Test("a value that is not a number keeps the current language")
    func notANumberKeepsCurrent() {
        for current in DictationLanguage.allCases {
            #expect(DictationLanguage.heard(portugueseLogit: .nan, englishLogit: 9, current: current) == current)
            #expect(DictationLanguage.heard(portugueseLogit: 9, englishLogit: .nan, current: current) == current)
        }
    }

    /// `nil` is the decoder step that failed. The language stays where it was
    /// instead of the dictation paying a second pass on no evidence.
    @Test("a failed decoder step keeps the current language")
    func failedStepKeepsCurrent() {
        for current in DictationLanguage.allCases {
            #expect(DictationLanguage.heard(portugueseLogit: nil, englishLogit: 9, current: current) == current)
            #expect(DictationLanguage.heard(portugueseLogit: 9, englishLogit: nil, current: current) == current)
        }
    }

    @Test("the raw values are whisper's language codes")
    func rawValuesAreWhisperCodes() {
        #expect(DictationLanguage.portuguese.rawValue == "pt")
        #expect(DictationLanguage.english.rawValue == "en")
    }
}

// The model-backed half. The speech is synthesized by macOS voices from
// sentences written for these tests, into a temporary folder per test.
//
// The two English sentences are the ones that went wrong with the language
// fixed at "pt" (measured 2026-12-22 with the app's model and parameters):
// "My email is not working, can you reset the password?" came back as
// "Meu email não está funcionando, você pode resetar o password?", and the
// invoice sentence as "O invoice é feita no 15 de março.". Whisper with the
// wrong language token sometimes transcribes and sometimes translates, so
// these assertions name the words a translation replaces.

private let englishVoice = "Samantha"
private let portugueseVoice = "Luciana"

private func voicesInstalled() -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = ["-v", "?"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let voices = String(decoding: data, as: UTF8.self)
    return voices.contains(englishVoice) && voices.contains(portugueseVoice)
}

private func languageTestsRunnable() -> Bool {
    modelInstalled() && voicesInstalled()
}

/// A temporary folder that dies with the test.
private final class Scratch {
    let url: URL
    private var count = 0
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-language-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// `say` writes AIFF at the voice's own rate; `afconvert` brings it to the
    /// 16 kHz mono the recorder produces.
    func speak(_ text: String, voice: String) throws -> [Float] {
        count += 1
        let script = url.appendingPathComponent("\(count).txt")
        let aiff = url.appendingPathComponent("\(count).aiff")
        let wav = url.appendingPathComponent("\(count).wav")
        try text.write(to: script, atomically: true, encoding: .utf8)
        if let failure = runTool("/usr/bin/say", ["-v", voice, "-r", "175", "-o", aiff.path, "-f", script.path])
            ?? runTool("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]) {
            throw FixtureError.synthesisFailed(failure)
        }
        return try readWavSamples(wav)
    }
}

/// Runs a tool and answers with the tail of its stderr when it fails.
private func runTool(_ tool: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    do { try process.run() } catch { return "could not start \(tool): \(error)" }
    let data = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let tail = String(decoding: data, as: UTF8.self)
        .split(separator: "\n").suffix(3).joined(separator: " / ")
    return "\(tool) exited \(process.terminationStatus): \(tail)"
}

/// Lowercased and without accents, so `não` and `nao` compare equal.
private func fold(_ text: String) -> String {
    text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
}

/// Whether `word` appears as a whole word.
private func hasWord(_ word: String, in text: String) throws -> Bool {
    try fold(text).firstMatch(of: Regex("\\b\(word)\\b")) != nil
}

private let englishSentences = [
    "My email is not working, can you reset the password?",
    "The invoice is due on the fifteenth of March.",
]
private let portugueseSentences = [
    "Eu vou mandar o relatório para a equipe amanhã de manhã.",
    "A reunião de hoje foi remarcada para quinta-feira à tarde.",
]

/// Portuguese words none of the English speech contains. Any of them in an
/// English transcript is a translation, or text left from a pass in "pt".
private let portugueseMarkers = ["que", "nao", "voce", "para", "uma", "meu", "esta", "senha", "marcador", "numero"]

@Suite("Dictation language, with the model", .enabled(if: languageTestsRunnable()), .serialized)
struct DictationLanguageModelTests {

    /// Items 1 to 3 of the change, off one Transcriber, because the language
    /// carries from one dictation to the next and that is the behavior.
    @Test("English switches a new Transcriber to English, and Portuguese switches it back")
    func switchesBothWays() throws {
        let scratch = try Scratch()
        let transcriber = try Transcriber()
        #expect(transcriber.language == .portuguese, "a new Transcriber starts in Portuguese")

        let email = try transcriber.transcribe(try scratch.speak(englishSentences[0], voice: englishVoice))
        #expect(transcriber.language == .english, "English speech left the language at \(transcriber.language): \(email)")
        #expect(transcriber.passCount == 2, "a switch decodes twice, this took \(transcriber.passCount): \(email)")
        #expect(transcriber.questionCount == 1, "a switch asks once, this asked \(transcriber.questionCount) times")
        #expect(try hasWord("password", in: email) && hasWord("working", in: email),
                "the English sentence did not come back in English: \(email)")
        for word in portugueseMarkers {
            #expect(try !hasWord(word, in: email), "Portuguese word \"\(word)\" in English speech: \(email)")
        }

        let invoice = try transcriber.transcribe(try scratch.speak(englishSentences[1], voice: englishVoice))
        #expect(transcriber.language == .english)
        #expect(transcriber.passCount == 1, "English after English decoded \(transcriber.passCount) times: \(invoice)")
        #expect(try hasWord("due", in: invoice) && hasWord("march", in: invoice),
                "the invoice sentence did not come back in English: \(invoice)")
        #expect(try !hasWord("marco", in: invoice), "the month was translated: \(invoice)")

        let report = try transcriber.transcribe(try scratch.speak(portugueseSentences[0], voice: portugueseVoice))
        #expect(transcriber.language == .portuguese, "Portuguese speech left the language at \(transcriber.language): \(report)")
        #expect(transcriber.passCount == 2, "a switch decodes twice, this took \(transcriber.passCount): \(report)")
        #expect(try hasWord("relatorio", in: report) && hasWord("amanha", in: report),
                "the Portuguese sentence did not come back in Portuguese: \(report)")
        #expect(try !hasWord("tomorrow", in: report) && !hasWord("report", in: report),
                "the Portuguese sentence was translated: \(report)")

        let meeting = try transcriber.transcribe(try scratch.speak(portugueseSentences[1], voice: portugueseVoice))
        #expect(transcriber.language == .portuguese)
        #expect(transcriber.passCount == 1, "Portuguese after Portuguese decoded \(transcriber.passCount) times: \(meeting)")
        #expect(try hasWord("reuniao", in: meeting), "the Portuguese sentence did not come back: \(meeting)")
    }

    /// Item 5. Silence never reaches the question: VAD hands the decoder no
    /// samples, the encoder still holds the previous audio, and asking it then
    /// would answer about a dictation that is over.
    @Test("silence comes back empty and leaves the language alone")
    func silenceKeepsLanguage() throws {
        let scratch = try Scratch()
        let transcriber = try Transcriber()
        let silence = [Float](repeating: 0, count: 3 * 16_000)

        // The warm-up leaves the encoder holding a second of silence, which is
        // how the app starts every session.
        #expect(transcriber.warmUp())
        let first = try transcriber.transcribe(silence)
        #expect(first.isEmpty, "three seconds of silence became: \(first)")
        #expect(transcriber.language == .portuguese, "silence after the warm-up switched to \(transcriber.language)")
        #expect(transcriber.passCount == 1, "silence decoded \(transcriber.passCount) times")
        #expect(transcriber.questionCount == 0, "silence asked for its language \(transcriber.questionCount) times")

        let email = try transcriber.transcribe(try scratch.speak(englishSentences[0], voice: englishVoice))
        #expect(transcriber.language == .english, "English speech left the language at \(transcriber.language): \(email)")

        let after = try transcriber.transcribe(silence)
        #expect(after.isEmpty, "three seconds of silence became: \(after)")
        #expect(transcriber.language == .english, "silence after English switched to \(transcriber.language)")
        #expect(transcriber.passCount == 1, "silence decoded \(transcriber.passCount) times")
        #expect(transcriber.questionCount == 0, "silence asked for its language \(transcriber.questionCount) times")
    }

    /// Item 4. Above 30 s the question is asked before the second window is
    /// encoded, while the encoder still holds the first. A switch aborts that
    /// pass there, and nothing it decoded may reach the text.
    @Test("a dictation longer than one window switches at its second window and keeps nothing of the abandoned pass")
    func longDictationSwitchesAtSecondWindow() throws {
        let sentences = [
            "I opened the terminal and ran the build again to see whether the error was still there",
            "we need to measure the response time before deciding anything about the model",
            "the test passed on my machine but broke in the pipeline because of the compiler version",
            "the laptop microphone picks up my voice well but the fan gets into the audio when it heats up",
            "I would rather talk than type because my thinking flows much better that way",
            "the documentation is out of date in at least three places that I found this morning",
            "the model runs locally so no information ever leaves the machine at any point",
            "we are going to need a package people can install without compiling it on their own machine",
            "I tried to reproduce the problem by recording a very long message and the result came back cut short",
            "the history keeps the last thirty transcriptions and after that the oldest ones drop off",
        ]
        let script = sentences.enumerated()
            .map { "Marker number \($0.offset + 1). \($0.element)." }
            .joined(separator: " ")

        let scratch = try Scratch()
        let samples = try scratch.speak(script, voice: englishVoice)
        #expect(samples.count > 45 * 16_000,
                "the speech needs to cross a 30 s window, it has \(samples.count / 16_000) s")

        let transcriber = try Transcriber()
        let seen = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let text = try transcriber.transcribe(samples) { percent in
            seen.withLock { $0.append(percent) }
        }
        let progress = seen.withLock { $0 }

        #expect(transcriber.language == .english, "long English speech left the language at \(transcriber.language)")
        #expect(transcriber.passCount == 2, "a switch decodes twice, this took \(transcriber.passCount)")
        #expect(transcriber.questionCount == 1, "a switch asks once, this asked \(transcriber.questionCount) times")

        // whisper reports progress at the top of every window, so the raw
        // numbers restart once when the second pass begins. The abandoned pass
        // has to stop before reaching the end: a pass that ran every window in
        // Portuguese and switched afterwards gives the same text and the same
        // two counts, at twice the cost of the long dictation.
        let restarts = zip(progress, progress.dropFirst()).filter { $0.1 < $0.0 }.count
        #expect(restarts == 1, "progress restarted \(restarts) times: \(progress)")
        let restart = progress.indices.dropFirst().first { progress[$0] < progress[$0 - 1] } ?? progress.endIndex
        let abandoned = progress[..<restart]
        #expect((abandoned.max() ?? 100) < 90,
                "the abandoned pass ran to \(abandoned.max() ?? -1)% instead of stopping at its second window: \(progress)")

        for word in portugueseMarkers {
            #expect(try !hasWord(word, in: text), "Portuguese word \"\(word)\" in English speech: \(text)")
        }

        // Each marker once: text kept from the abandoned pass would repeat the
        // first window's markers, translated or not.
        let spell = NumberFormatter()
        spell.numberStyle = .spellOut
        spell.locale = Locale(identifier: "en_US")
        let haystack = fold(text)
        var missing: [Int] = []
        for number in 1...sentences.count {
            let written = fold(spell.string(from: NSNumber(value: number)) ?? "")
            let found = haystack.matches(of: try Regex("marker,? number (\(number)|\(written))\\b")).count
            #expect(found <= 1, "marker \(number) came back \(found) times: \(text)")
            if found == 0 { missing.append(number) }
        }
        #expect(missing.count <= 1, "markers \(missing) did not come back: \(text)")
    }
}
