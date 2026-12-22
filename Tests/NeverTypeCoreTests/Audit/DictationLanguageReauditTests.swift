import Foundation
import Testing
@testable import NeverTypeCore

// Reaudit probes for never-type-ingles, part 1, fix 1. Behavior only: each one
// reads the language a real Transcriber leaves, with speech synthesized by a
// macOS voice from sentences written here, never from a personal recording.

private let reauditPortugueseVoice = "Luciana"

private func reauditVoiceInstalled() -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = ["-v", "?"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self).contains(reauditPortugueseVoice)
}

private func reauditRunnable() -> Bool { modelInstalled() && reauditVoiceInstalled() }

private func reauditRun(_ tool: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return "could not start \(tool)" }
    process.waitUntilExit()
    return process.terminationStatus == 0 ? nil : "\(tool) exited \(process.terminationStatus)"
}

private final class ReauditScratch {
    let url: URL
    private var count = 0
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-language-reaudit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    func speak(_ text: String) throws -> [Float] {
        count += 1
        let script = url.appendingPathComponent("\(count).txt")
        let aiff = url.appendingPathComponent("\(count).aiff")
        let wav = url.appendingPathComponent("\(count).wav")
        try text.write(to: script, atomically: true, encoding: .utf8)
        if let failure = reauditRun("/usr/bin/say", ["-v", reauditPortugueseVoice, "-r", "175", "-o", aiff.path, "-f", script.path])
            ?? reauditRun("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]) {
            throw FixtureError.synthesisFailed(failure)
        }
        return try readWavSamples(wav)
    }
}

@Suite("Reaudit: dictation language", .enabled(if: reauditRunnable()), .serialized)
struct DictationLanguageReauditTests {

    /// Question 2 of the reaudit. The length gate reads the seconds VAD kept,
    /// padding included, so short Portuguese answers strung together with
    /// pauses add up to more than 1.5 s while each word alone is still the
    /// kind that leans English. On a fresh Transcriber, the app just opened,
    /// none of them may move the language to English.
    @Test("short Portuguese answers with pauses between them keep a fresh Transcriber in Portuguese",
          arguments: [
              "Não. [[slnc 700]] Tá. [[slnc 700]] Não.",
              "Tá. [[slnc 900]] Tá. [[slnc 900]] Valeu.",
              "Não, não. [[slnc 600]] Tá bom.",
          ])
    func pausedShortPortugueseStaysPortuguese(_ utterance: String) throws {
        let scratch = try ReauditScratch()
        let transcriber = try Transcriber()
        let text = try transcriber.transcribe(try scratch.speak(utterance))
        #expect(transcriber.language == .portuguese,
                "\"\(utterance)\" moved a fresh Transcriber to \(transcriber.language): \(text)")
        #expect(transcriber.passCount == 1, "\"\(utterance)\" decoded \(transcriber.passCount) times: \(text)")
    }
}
