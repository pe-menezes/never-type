import Foundation
import Testing
@testable import NeverTypeCore

/// The two lists solve different problems, and the tests treat them so: the
/// prompt is a hint, the replacement is a guarantee.
@Suite("Vocabulary and replacements")
struct VocabularyTests {

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-vocab-\(UUID().uuidString)")
            .appendingPathComponent("vocabulario.json")
    }

    private func fresh() -> (Vocabulary, URL) {
        let url = tempURL()
        return (Vocabulary(url: url), url)
    }

    // MARK: - Prompt

    @Test("without terms there is no prompt, and whisper runs as always")
    func emptyMeansNoPrompt() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(v.prompt == nil, "an empty prompt would still be a prompt, and would bias the model for nothing")
    }

    @Test("the terms become a sentence, not a raw list")
    func promptReadsAsLanguage() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setTerms(["NeverType", "whisper.cpp"])
        #expect(v.prompt == "NeverType, whisper.cpp.")
    }

    @Test("an empty or whitespace-only term does not enter the list")
    func blankTermsAreDropped() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setTerms(["NeverType", "", "   ", "  Pix  "])
        #expect(v.terms == ["NeverType", "Pix"], "and what remains comes without surrounding whitespace")
    }

    // MARK: - Replacements

    // The sentences below stay in Portuguese on purpose: the app only transcribes
    // Portuguese, and these are the real cases (accented word boundary, "PIX"
    // casing, the "vibe flow" mishearing) that motivated the rules under test.

    @Test("the swap happens and respects the case requested in the target")
    func replacesWithRequestedCase() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "transcrição", to: "transação")])
        #expect(v.apply(to: "essa transcrição foi negada") == "essa transação foi negada")
    }

    @Test("the search ignores case, but writes the target exactly")
    func searchIsCaseInsensitive() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "pix", to: "Pix")])
        #expect(v.apply(to: "manda um PIX, um Pix ou um pix") == "manda um Pix, um Pix ou um Pix",
                "fixing a word's case is precisely one of the uses")
    }

    /// Without a word boundary, swapping "ia" for "IA" would wreck "família".
    @Test("only matches whole words")
    func matchesWholeWordsOnly() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "ia", to: "IA")])
        #expect(v.apply(to: "a família ia embora") == "a família IA embora")
    }

    @Test("a special character in the term is treated as text, not as regex")
    func specialCharactersAreLiteral() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "whisper.cpp", to: "$1\\engine")])
        #expect(v.apply(to: "whisper.cpp and whisperXcpp") == "$1\\engine and whisperXcpp",
                "the dot cannot become a wildcard and match the X")
    }

    @Test("terms can start or end with punctuation", arguments: ["C++", "C#", ".NET"])
    func matchesTermsWithSymbols(term: String) {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: term, to: "technology")])
        #expect(v.apply(to: "\(term) e (\(term.lowercased())), \(term).")
                == "technology e (technology), technology.")
    }

    @Test("symbol terms do not match inside identifiers or accented words", arguments: ["C++", "C#", ".NET"])
    func symbolTermsRespectWordEdges(term: String) {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: term, to: "technology")])
        let text = "prefix\(term) \(term)suffix _\(term) \(term)2 é\(term) \(term)á"
        #expect(v.apply(to: text) == text)
    }

    @Test("a combining accent belongs to the surrounding word")
    func combiningAccentPreventsPartialMatch() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "cafe", to: "coffee")])
        #expect(v.apply(to: "cafe\u{301} e cafe") == "cafe\u{301} e coffee")
    }

    @Test("a replacement with an empty source or target does not go in")
    func blankReplacementsAreDropped() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([
            Replacement(from: "", to: "something"),
            Replacement(from: "something", to: ""),
            Replacement(from: "good", to: "great"),
        ])
        #expect(v.replacements == [Replacement(from: "good", to: "great")],
                "an empty source would match everything")
    }

    @Test("several replacements apply in list order")
    func replacementsChain() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([
            Replacement(from: "vibe flow", to: "vibeflow"),
            Replacement(from: "fala flow", to: "NeverType"),
        ])
        #expect(v.apply(to: "o vibe flow e o fala flow") == "o vibeflow e o NeverType")
    }

    @Test("text with nothing to swap comes out identical")
    func untouchedTextIsIdentical() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setReplacements([Replacement(from: "pix", to: "Pix")])
        #expect(v.apply(to: "nothing here changes") == "nothing here changes")
    }

    // MARK: - Disk

    @Test("both lists survive quitting and reopening")
    func survivesRestart() {
        let (v, url) = fresh()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        v.setTerms(["NeverType"])
        v.setReplacements([Replacement(from: "pix", to: "Pix")])

        let reopened = Vocabulary(url: url)
        #expect(reopened.terms == ["NeverType"])
        #expect(reopened.replacements == [Replacement(from: "pix", to: "Pix")])
    }

    @Test("a corrupt file starts empty instead of breaking")
    func corruptFileStartsEmpty() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("this is not json".utf8).write(to: url)

        let v = Vocabulary(url: url)
        #expect(v.terms.isEmpty)
        #expect(v.prompt == nil)
    }

    /// Until 2026-12, an unreadable vocabulary started empty and the first
    /// edit wrote over it, so a single bad byte cost the whole list.
    @Test("an unreadable vocabulary survives the next save, byte for byte")
    func unreadableBytesSurviveTheNextSave() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = Data("{\"terms\":[\"NeverType\"],\"replacements\":".utf8)
        try original.write(to: url)

        let v = Vocabulary(url: url)
        v.setTerms(["Pix"])

        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let kept = try names.filter {
            try Data(contentsOf: folder.appendingPathComponent($0)) == original
        }
        #expect(kept.count == 1, "the original bytes have to be somewhere in the folder")
    }

    // MARK: - Unreadable file

    /// A fixed clock and zone, so the set-aside name is known in advance.
    private static let stamp = ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z")!
    private static let guarded = UnreadableFile(now: { stamp }, timeZone: TimeZone(identifier: "UTC")!)
    private static let setAsideName = "vocabulario.unreadable-20261221-211305.json"

    private func writeGarbage(_ bytes: String, at url: URL) throws -> Data {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(bytes.utf8)
        try data.write(to: url)
        return data
    }

    @Test("an unreadable vocabulary is renamed with the date, and the lists start empty")
    func unreadableIsSetAsideWithTheDate() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try writeGarbage("{\"terms\":[\"NeverType\"]}", at: url)

        let v = Vocabulary(url: url, unreadable: Self.guarded)
        #expect(v.terms.isEmpty)
        #expect(v.replacements.isEmpty)
        let aside = folder.appendingPathComponent(Self.setAsideName)
        #expect(try Data(contentsOf: aside) == original)
        #expect(!FileManager.default.fileExists(atPath: url.path), "moved, not copied")

        v.setReplacements([Replacement(from: "pix", to: "Pix")])
        #expect(try Data(contentsOf: aside) == original, "saving afterwards does not touch it")
        #expect(Vocabulary(url: url).replacements == [Replacement(from: "pix", to: "Pix")])
    }

    @Test("a set-aside name already taken gets a suffix and is never overwritten")
    func takenNameGetsASuffix() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try writeGarbage("first", at: folder.appendingPathComponent(Self.setAsideName))
        let second = try writeGarbage("second", at: folder.appendingPathComponent(
            "vocabulario.unreadable-20261221-211305-2.json"))
        let original = try writeGarbage("third", at: url)

        _ = Vocabulary(url: url, unreadable: Self.guarded)
        #expect(try Data(contentsOf: folder.appendingPathComponent(Self.setAsideName)) == first)
        #expect(try Data(contentsOf: folder.appendingPathComponent(
            "vocabulario.unreadable-20261221-211305-2.json")) == second)
        #expect(try Data(contentsOf: folder.appendingPathComponent(
            "vocabulario.unreadable-20261221-211305-3.json")) == original)
    }

    @Test("a missing vocabulary is the normal case: no problem, no file")
    func missingFileIsNormal() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let v = Vocabulary(url: url, unreadable: Self.guarded)
        #expect(v.terms.isEmpty)
        #expect(v.loadProblem == nil)
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path),
                "opening does not create anything")
    }

    @Test("a readable vocabulary reports no problem")
    func readableFileReportsNothing() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        Vocabulary(url: url).setTerms(["NeverType"])

        let v = Vocabulary(url: url, unreadable: Self.guarded)
        #expect(v.terms == ["NeverType"])
        #expect(v.loadProblem == nil)
    }

    /// If the rename fails, saving would overwrite the only copy.
    @Test("when the rename fails, the original stays untouched while the app runs")
    func failedRenameBlocksSaving() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try writeGarbage("not json at all", at: url)
        let refusing = UnreadableFile(move: { _, _ in throw CocoaError(.fileWriteNoPermission) },
                                      now: { Self.stamp }, timeZone: TimeZone(identifier: "UTC")!)

        let v = Vocabulary(url: url, unreadable: refusing)
        v.setTerms(["NeverType"])
        v.setReplacements([Replacement(from: "pix", to: "Pix")])

        #expect(v.prompt == "NeverType.", "the lists work in memory")
        #expect(v.apply(to: "um pix") == "um Pix")
        #expect(try Data(contentsOf: url) == original, "nothing was written over it")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["vocabulario.json"])
        let problem = try #require(v.loadProblem)
        #expect(problem.contains("vocabulario.json"))
        #expect(problem.contains("could not be set aside"))
    }

    @Test("the problem line names the set-aside file and carries none of its contents")
    func problemLineNamesTheFileOnly() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try writeGarbage("{\"terms\":[\"secretword\"", at: url)

        let v = Vocabulary(url: url, unreadable: Self.guarded)
        let problem = try #require(v.loadProblem)
        #expect(problem.contains(Self.setAsideName))
        #expect(problem.contains("vocabulary"))
        #expect(!problem.contains("secretword"))
        #expect(problem.allSatisfy { $0.isASCII }, "a log line in English")
        #expect(!problem.contains("\n"), "one line")
    }
}
