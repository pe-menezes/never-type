import Foundation
import Testing
@testable import NeverTypeCore

/// Audit probe for never-type-textos, part 1 (2026-12-21).
///
/// The reasoning for each case (contract, regression that breaks it, why the
/// executor's tests miss it) is in `.vibeflow/audits/never-type-textos-1-audit.md`.
/// Every case works in its own temporary folder; none touches the app's
/// Application Support.
@Suite("Unreadable file, part 1 audit")
struct UnreadableFileAuditTests {

    private static let stamp = ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z")!
    private static let utc = TimeZone(identifier: "UTC")!
    private static let guarded = UnreadableFile(now: { stamp }, timeZone: utc)

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @discardableResult
    private func write(_ text: String, to url: URL) throws -> Data {
        let data = Data(text.utf8)
        try data.write(to: url)
        return data
    }

    /// Every regular file in the folder, by name, with its bytes. Symbolic links
    /// are listed by their destination, so a moved link is still told apart.
    private func snapshot(_ folder: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let path = folder.appendingPathComponent(name).path
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                out[name] = Data("link:\(link)".utf8)
            } else {
                out[name] = try Data(contentsOf: URL(fileURLWithPath: path))
            }
        }
        return out
    }

    private func setPermissions(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    // MARK: - A real folder without write permission, no injected error

    /// The executor's tests make the rename fail by injection. Here the folder
    /// really refuses it, and the problem line carries a real `NSError`, the one
    /// whose description holds the full path.
    @Test("a folder without write permission leaves both files untouched, and the line names no path")
    func readOnlyFolderBlocksForReal() throws {
        let folder = try tempFolder()
        defer {
            try? setPermissions(0o755, folder)
            try? FileManager.default.removeItem(at: folder)
        }
        let historyURL = folder.appendingPathComponent("historico.json")
        let vocabularyURL = folder.appendingPathComponent("vocabulario.json")
        try write("[{\"text\":\"half a dictation", to: historyURL)
        try write("{\"terms\":[\"NeverType\"],\"replacements\":", to: vocabularyURL)
        let before = try snapshot(folder)
        try setPermissions(0o555, folder)

        let history = TranscriptHistory(url: historyURL, unreadable: Self.guarded)
        history.add("lives in memory")
        history.clear()
        history.add("still in memory after clearing")
        let vocabulary = Vocabulary(url: vocabularyURL, unreadable: Self.guarded)
        vocabulary.setTerms(["Pix"])

        try setPermissions(0o755, folder)
        #expect(try snapshot(folder) == before, "nothing renamed, deleted or written over")
        #expect(history.entries.map(\.text) == ["still in memory after clearing"])
        #expect(vocabulary.terms == ["Pix"])
        for line in [history.loadProblem, vocabulary.loadProblem] {
            let problem = try #require(line)
            #expect(problem.contains("could not be set aside"))
            #expect(!problem.contains("/"), "no path, so no user name: \(problem)")
            #expect(!problem.contains(folder.lastPathComponent))
            #expect(problem.allSatisfy { $0.isASCII && $0 != "\n" })
        }
    }

    // MARK: - The problem line does not depend on what the file holds

    /// Two unreadable files that fail in different places must produce the same
    /// line. If any part of the decoder's message gets in, it carries a piece of
    /// the file (the unexpected character, the key, the index), and the lines differ.
    @Test("the problem line is the same whatever the unreadable bytes are", arguments: [
        ("historico.json", ["Zebra dictated words", "[{\"text\":\"half", "[{\"text\":42,\"date\":0}]", "{}"]),
        ("vocabulario.json", ["Zebra dictated words", "{\"terms\":[\"secret\"", "{\"terms\":[1],\"replacements\":[]}", "[]"]),
    ])
    func problemLineIgnoresContents(name: String, contents: [String]) throws {
        var setAsideLines: Set<String> = []
        var blockedLines: Set<String> = []
        let refusing = UnreadableFile(move: { _, _ in throw CocoaError(.fileWriteNoPermission) },
                                      now: { Self.stamp }, timeZone: Self.utc)
        for text in contents {
            for (guardrail, isBlocked) in [(Self.guarded, false), (refusing, true)] {
                let folder = try tempFolder()
                defer { try? FileManager.default.removeItem(at: folder) }
                let url = folder.appendingPathComponent(name)
                try write(text, to: url)
                let problem = name == "historico.json"
                    ? TranscriptHistory(url: url, unreadable: guardrail).loadProblem
                    : Vocabulary(url: url, unreadable: guardrail).loadProblem
                let line = try #require(problem)
                if isBlocked { blockedLines.insert(line) } else { setAsideLines.insert(line) }
            }
        }
        #expect(setAsideLines.count == 1, "\(setAsideLines)")
        #expect(blockedLines.count == 1, "\(blockedLines)")
    }

    // MARK: - Files that are fine must stay where they are

    /// A file written by a newer build can carry a field this one does not know.
    /// Moving it aside would make the person's list vanish from the menu and the
    /// window, with nothing wrong in it.
    @Test("a readable file with an extra field loads in place and reports nothing")
    func extraFieldIsNotUnreadable() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let historyURL = folder.appendingPathComponent("historico.json")
        let vocabularyURL = folder.appendingPathComponent("vocabulario.json")
        try write("[{\"text\":\"kept\",\"date\":0,\"app\":\"Notes\"}]", to: historyURL)
        try write("{\"terms\":[\"NeverType\"],\"replacements\":[{\"from\":\"pix\",\"to\":\"Pix\",\"note\":\"x\"}],\"version\":2}",
                  to: vocabularyURL)
        let before = try snapshot(folder)

        let history = TranscriptHistory(url: historyURL, unreadable: Self.guarded)
        let vocabulary = Vocabulary(url: vocabularyURL, unreadable: Self.guarded)

        #expect(history.entries.map(\.text) == ["kept"])
        #expect(vocabulary.terms == ["NeverType"])
        #expect(vocabulary.replacements == [Replacement(from: "pix", to: "Pix")])
        #expect(history.loadProblem == nil)
        #expect(vocabulary.loadProblem == nil)
        #expect(try snapshot(folder) == before)
    }

    /// The second copy of the app builds both objects before it finds the lock
    /// taken and quits. Loading a good file has to leave the disk exactly as it
    /// was, even when the file holds more than the cap and the list is trimmed.
    @Test("loading a good file writes nothing, even past the cap")
    func loadingWritesNothing() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let historyURL = folder.appendingPathComponent("historico.json")
        let vocabularyURL = folder.appendingPathComponent("vocabulario.json")
        let many = (0..<(TranscriptHistory.limit + 5)).map { TranscriptEntry(text: "entry \($0)", date: Date(timeIntervalSinceReferenceDate: Double($0))) }
        try JSONEncoder().encode(many).write(to: historyURL)
        try write("{\"terms\":[\"NeverType\"],\"replacements\":[]}", to: vocabularyURL)
        let before = try snapshot(folder)

        let history = TranscriptHistory(url: historyURL, unreadable: Self.guarded)
        _ = Vocabulary(url: vocabularyURL, unreadable: Self.guarded)

        #expect(history.entries.count == TranscriptHistory.limit)
        #expect(try snapshot(folder) == before, "the second copy of the app must not touch the files")
    }

    // MARK: - Symbolic links

    /// Someone keeps the vocabulary in a repository of their own and links it
    /// into Application Support. An unreadable target is set aside as the link,
    /// and the bytes it points to are never touched.
    @Test("an unreadable file behind a symbolic link keeps its bytes, and the link is what moves")
    func unreadableBehindALink() throws {
        let folder = try tempFolder()
        let elsewhere = try tempFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let target = elsewhere.appendingPathComponent("my-vocabulary.json")
        let original = try write("{\"terms\":[\"NeverType\"],\"replacements\":", to: target)
        let url = folder.appendingPathComponent("vocabulario.json")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        let vocabulary = Vocabulary(url: url, unreadable: Self.guarded)
        vocabulary.setTerms(["Pix"])

        #expect(try Data(contentsOf: target) == original, "the linked file is never written")
        let aside = folder.appendingPathComponent("vocabulario.unreadable-20261221-211305.json")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: aside.path) == target.path)
        #expect(Vocabulary(url: url).terms == ["Pix"])
    }

    /// A link whose target is gone (a volume not mounted, a repository moved)
    /// is a missing file: no problem line, and opening creates nothing.
    @Test("a broken symbolic link is a missing file, and opening leaves the link alone")
    func brokenLinkIsMissing() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("historico.json")
        try FileManager.default.createSymbolicLink(
            at: url, withDestinationURL: folder.appendingPathComponent("gone/historico.json"))
        let before = try snapshot(folder)

        let history = TranscriptHistory(url: url, unreadable: Self.guarded)
        let vocabulary = Vocabulary(url: folder.appendingPathComponent("vocabulario.json"), unreadable: Self.guarded)

        #expect(history.entries.isEmpty)
        #expect(history.loadProblem == nil)
        #expect(vocabulary.loadProblem == nil)
        #expect(try snapshot(folder) == before)
    }
}
