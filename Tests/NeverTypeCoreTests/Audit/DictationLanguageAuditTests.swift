import Foundation
import Testing
@testable import NeverTypeCore

// Audit probes for never-type-ingles, part 1. Behavior only: each one reads the
// text and the language a real Transcriber leaves, with speech synthesized by
// macOS voices from sentences written here, never from a personal recording.

private let auditEnglishVoice = "Samantha"
private let auditPortugueseVoice = "Luciana"

private func auditVoicesInstalled() -> Bool {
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
    return voices.contains(auditEnglishVoice) && voices.contains(auditPortugueseVoice)
}

private func auditRunnable() -> Bool { modelInstalled() && auditVoicesInstalled() }

private func auditRun(_ tool: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return "could not start \(tool)" }
    process.waitUntilExit()
    return process.terminationStatus == 0 ? nil : "\(tool) exited \(process.terminationStatus)"
}

private final class AuditScratch {
    let url: URL
    private var count = 0
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-language-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    func speak(_ text: String, voice: String) throws -> [Float] {
        count += 1
        let script = url.appendingPathComponent("\(count).txt")
        let aiff = url.appendingPathComponent("\(count).aiff")
        let wav = url.appendingPathComponent("\(count).wav")
        try text.write(to: script, atomically: true, encoding: .utf8)
        if let failure = auditRun("/usr/bin/say", ["-v", voice, "-r", "175", "-o", aiff.path, "-f", script.path])
            ?? auditRun("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]) {
            throw FixtureError.synthesisFailed(failure)
        }
        return try readWavSamples(wav)
    }
}

private func auditFold(_ text: String) -> String {
    text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
}

private func auditHasWord(_ word: String, in text: String) throws -> Bool {
    try auditFold(text).firstMatch(of: Regex("\\b\(word)\\b")) != nil
}

/// Everyday Portuguese, each sentence numbered, for the dictations above one
/// window. The numbered marker is what gets counted.
private let auditPortugueseSentences = [
    "eu abri o terminal e rodei o build de novo para ver se o erro continuava aparecendo",
    "a gente precisa medir o tempo de resposta antes de decidir qualquer coisa sobre o modelo",
    "o teste passou na minha máquina mas quebrou no pipeline por causa da versão do compilador",
    "o microfone do notebook capta bem mas o ventilador entra no áudio quando a máquina esquenta",
    "eu prefiro falar do que digitar porque o pensamento flui muito melhor dessa forma",
    "a documentação está desatualizada em pelo menos três lugares que eu encontrei hoje de manhã",
    "o modelo roda localmente então nenhuma informação sai da máquina em momento nenhum",
    "a gente vai precisar de um pacote que as pessoas instalem sem compilar na própria máquina",
    "eu tentei reproduzir o problema gravando uma mensagem bem longa e o resultado voltou cortado",
    "o histórico guarda as últimas trinta transcrições e depois disso as mais antigas saem",
]

/// English words a Portuguese transcript of these sentences never needs.
private let auditEnglishMarkers = ["the", "and", "marker", "number", "we", "my", "machine", "test", "that"]

private func markerCounts(_ text: String, upTo n: Int) throws -> [Int: Int] {
    let folded = auditFold(text)
    var counts: [Int: Int] = [:]
    for number in 1...n {
        counts[number] = folded.matches(of: try Regex("marcador,? (numero )?\(number)\\b")).count
    }
    return counts
}

@Suite("Audit: dictation language", .enabled(if: auditRunnable()), .serialized)
struct DictationLanguageAuditTests {

    /// Scenario 1. Short Portuguese, foreign names and a dictation that opens
    /// in English words must not move a Portuguese Transcriber to English: a
    /// switch would decode that dictation with the English token, which is
    /// what ruins Portuguese text.
    @Test("short Portuguese, foreign names and an English opening keep a Portuguese dictation in Portuguese")
    func shortPortugueseStaysPortuguese() throws {
        let scratch = try AuditScratch()
        let transcriber = try Transcriber()
        let utterances = [
            "Sim.",
            "Beleza, pode mandar.",
            "Fala com o Jonathan Williams sobre o Google Meet de amanhã.",
            "Okay, so, amanhã eu mando o relatório do deploy para a equipe.",
            "Não.",
        ]
        for utterance in utterances {
            let text = try transcriber.transcribe(try scratch.speak(utterance, voice: auditPortugueseVoice))
            #expect(transcriber.language == .portuguese,
                    "\"\(utterance)\" moved the language to \(transcriber.language): \(text)")
            #expect(transcriber.passCount == 1, "\"\(utterance)\" decoded \(transcriber.passCount) times: \(text)")
        }
    }

    /// Scenario 1, isolated. A one-word Portuguese answer is the first
    /// dictation of a fresh Transcriber, so nothing before it can be blamed.
    /// Before this change each of these came out decoded in "pt".
    @Test("a one-word Portuguese answer on a fresh Transcriber stays Portuguese",
          arguments: ["Não.", "Sim.", "Tá.", "Valeu.", "Pode ser.", "Não sei."])
    func oneWordPortugueseStaysPortuguese(_ utterance: String) throws {
        let scratch = try AuditScratch()
        let transcriber = try Transcriber()
        let text = try transcriber.transcribe(try scratch.speak(utterance, voice: auditPortugueseVoice))
        #expect(transcriber.language == .portuguese,
                "\"\(utterance)\" moved a fresh Transcriber to \(transcriber.language): \(text)")
        #expect(try !auditHasWord("no", in: text) && !auditHasWord("yes", in: text),
                "\"\(utterance)\" came out in English: \(text)")
    }

    /// Scenario 1, the second half. After one English dictation the next
    /// Portuguese one, even a one-word answer, has to come back in Portuguese.
    @Test("a short Portuguese answer after English switches back and comes out in Portuguese")
    func shortPortugueseAfterEnglishRecovers() throws {
        let scratch = try AuditScratch()
        let transcriber = try Transcriber()
        _ = try transcriber.transcribe(try scratch.speak("My email is not working, can you reset the password?",
                                                         voice: auditEnglishVoice))
        try #require(transcriber.language == .english)

        let text = try transcriber.transcribe(try scratch.speak("Não, obrigado.", voice: auditPortugueseVoice))
        #expect(transcriber.language == .portuguese, "a Portuguese answer left the language at \(transcriber.language): \(text)")
        #expect(try auditHasWord("obrigado", in: text), "the Portuguese answer did not come back in Portuguese: \(text)")
        #expect(try !auditHasWord("thanks", in: text) && !auditHasWord("thank", in: text),
                "the Portuguese answer was translated: \(text)")
    }

    /// Scenarios 2 and 3. The same long Portuguese audio, twice: once on a
    /// fresh Transcriber, which asks at the second window and keeps going, and
    /// once on a Transcriber left in English, which abandons its first pass at
    /// the second window and decodes the whole dictation again in Portuguese
    /// with no question in the middle. Equal texts mean the question left the
    /// model's state as it found it; the counts mean nothing of the abandoned
    /// pass reached the text.
    @Test("a long Portuguese dictation comes out the same with the question in the middle and after a switch")
    func longPortugueseSameWithAndWithoutQuestion() throws {
        let scratch = try AuditScratch()
        let script = auditPortugueseSentences.enumerated()
            .map { "Marcador \($0.offset + 1). \($0.element)." }
            .joined(separator: " ")
        let samples = try scratch.speak(script, voice: auditPortugueseVoice)
        try #require(samples.count > 45 * 16_000, "the speech needs to cross a window, it has \(samples.count / 16_000) s")

        let fresh = try Transcriber()
        let asked = try fresh.transcribe(samples)
        #expect(fresh.language == .portuguese)
        #expect(fresh.passCount == 1, "Portuguese on a Portuguese Transcriber decoded \(fresh.passCount) times")
        #expect(fresh.questionCount == 1)

        let switched = try Transcriber()
        _ = try switched.transcribe(try scratch.speak("The invoice is due on the fifteenth of March.", voice: auditEnglishVoice))
        try #require(switched.language == .english)
        let redone = try switched.transcribe(samples)
        #expect(switched.language == .portuguese, "long Portuguese left the language at \(switched.language)")
        #expect(switched.passCount == 2)
        #expect(switched.questionCount == 1)

        #expect(asked == redone, "the question in the middle changed the text.\nwith: \(asked)\nwithout: \(redone)")

        for (label, text) in [("fresh", asked), ("switched", redone)] {
            let counts = try markerCounts(text, upTo: auditPortugueseSentences.count)
            for (number, found) in counts.sorted(by: { $0.key < $1.key }) {
                #expect(found <= 1, "\(label): marker \(number) came back \(found) times: \(text)")
            }
            #expect(counts.values.filter { $0 == 0 }.count <= 1, "\(label): markers missing: \(counts) in \(text)")
            for word in auditEnglishMarkers {
                #expect(try !auditHasWord(word, in: text), "\(label): English word \"\(word)\" in Portuguese speech: \(text)")
            }
        }
    }

    /// Scenario 2, near 30 s. Speech just over one window has a second window
    /// of a few seconds; the question still has to be asked there, and the
    /// switch back to Portuguese has to hold.
    @Test("Portuguese just over one window, after English, switches back and keeps each sentence once")
    func justOverOneWindowSwitchesBack() throws {
        let scratch = try AuditScratch()
        var samples: [Float] = []
        var used = 0
        for (index, sentence) in auditPortugueseSentences.enumerated() where samples.count < 31 * 16_000 {
            samples += try scratch.speak("Marcador \(index + 1). \(sentence).", voice: auditPortugueseVoice)
            used = index + 1
        }
        try #require(samples.count > 30 * 16_000 && samples.count < 40 * 16_000,
                     "the speech needs to be just over 30 s, it has \(samples.count / 16_000) s")

        let transcriber = try Transcriber()
        _ = try transcriber.transcribe(try scratch.speak("My email is not working, can you reset the password?",
                                                         voice: auditEnglishVoice))
        try #require(transcriber.language == .english)

        let text = try transcriber.transcribe(samples)
        #expect(transcriber.language == .portuguese, "Portuguese just over 30 s left the language at \(transcriber.language): \(text)")
        #expect(transcriber.passCount == 2)
        #expect(transcriber.questionCount == 1)
        let counts = try markerCounts(text, upTo: used)
        for (number, found) in counts.sorted(by: { $0.key < $1.key }) {
            #expect(found <= 1, "marker \(number) came back \(found) times: \(text)")
        }
        #expect(counts.values.filter { $0 == 0 }.count <= 1, "markers missing: \(counts) in \(text)")
        for word in auditEnglishMarkers {
            #expect(try !auditHasWord(word, in: text), "English word \"\(word)\" in Portuguese speech: \(text)")
        }
    }
}
