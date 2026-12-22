import Foundation
import Testing
@testable import NeverTypeCore

/// The history keeps what the user said. The tests cover the cap, survival
/// across app restarts, and deletion — which is the only way out for whoever no
/// longer wants that on disk.
@Suite("Transcription history")
struct TranscriptHistoryTests {

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-hist-\(UUID().uuidString)")
            .appendingPathComponent("historico.json")
    }

    @Test("the most recent comes first")
    func mostRecentFirst() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let h = TranscriptHistory(url: url)

        h.add("first")
        h.add("second")
        #expect(h.entries.map(\.text) == ["second", "first"])
        #expect(h.last?.text == "second")
    }

    @Test("empty or whitespace-only text does not go in")
    func emptyIsRejected() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let h = TranscriptHistory(url: url)

        #expect(h.add("") == false)
        #expect(h.add("   \n  ") == false)
        #expect(h.entries.isEmpty)
    }

    @Test("the text is saved without surrounding whitespace")
    func trimsWhitespace() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let h = TranscriptHistory(url: url)

        h.add("  dictated text \n")
        #expect(h.last?.text == "dictated text")
    }

    /// It is not "keep everything": going past the cap drops the oldest.
    @Test("the cap drops the oldest, not the newest")
    func limitDropsOldest() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let h = TranscriptHistory(url: url)

        for i in 1...(TranscriptHistory.limit + 5) { h.add("dictation \(i)") }

        #expect(h.entries.count == TranscriptHistory.limit)
        #expect(h.last?.text == "dictation \(TranscriptHistory.limit + 5)")
        #expect(!h.entries.contains { $0.text == "dictation 1" }, "the oldest has to have dropped")
    }

    /// The reason the file exists: quitting the app cannot erase what was said.
    @Test("survives quitting and reopening the app")
    func survivesRestart() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let first = TranscriptHistory(url: url)
        first.add("what I said before quitting")

        let reopened = TranscriptHistory(url: url)
        #expect(reopened.last?.text == "what I said before quitting")
    }

    @Test("clearing deletes the file, not just the memory")
    func clearRemovesTheFile() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let h = TranscriptHistory(url: url)
        h.add("secret")
        #expect(FileManager.default.fileExists(atPath: url.path))

        h.clear()
        #expect(h.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path),
                "an empty file named like a history still says a history existed")
        #expect(TranscriptHistory(url: url).entries.isEmpty, "and it does not come back on reopen")
    }

    /// A corrupt file cannot crash the app nor prevent saving afterwards.
    @Test("unreadable JSON starts empty instead of breaking")
    func corruptFileStartsEmpty() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("this is not json".utf8).write(to: url)

        let h = TranscriptHistory(url: url)
        #expect(h.entries.isEmpty)
        h.add("after the corrupt file")
        #expect(h.last?.text == "after the corrupt file")
        #expect(TranscriptHistory(url: url).entries.count == 1, "the new save fixed the file")
    }

    /// Until 2026-12, an unreadable history started empty and the first
    /// dictation wrote over it: whatever could still be rescued from it was gone.
    @Test("an unreadable history survives the next save, byte for byte")
    func unreadableBytesSurviveTheNextSave() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = Data("[{\"text\":\"half a dictation".utf8)
        try original.write(to: url)

        let h = TranscriptHistory(url: url)
        h.add("after the unreadable file")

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
    private static let setAsideName = "historico.unreadable-20261221-211305.json"

    private func writeGarbage(_ bytes: String, at url: URL) throws -> Data {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(bytes.utf8)
        try data.write(to: url)
        return data
    }

    @Test("an unreadable history is renamed with the date, and the list starts empty")
    func unreadableIsSetAsideWithTheDate() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try writeGarbage("not json at all", at: url)

        let h = TranscriptHistory(url: url, unreadable: Self.guarded)
        #expect(h.entries.isEmpty)
        let aside = folder.appendingPathComponent(Self.setAsideName)
        #expect(try Data(contentsOf: aside) == original)
        #expect(!FileManager.default.fileExists(atPath: url.path), "moved, not copied")

        h.add("next dictation")
        #expect(try Data(contentsOf: aside) == original, "saving afterwards does not touch it")
        #expect(TranscriptHistory(url: url).last?.text == "next dictation")
    }

    @Test("a set-aside name already taken gets a suffix and is never overwritten")
    func takenNameGetsASuffix() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let earlier = try writeGarbage("earlier garbage", at: folder.appendingPathComponent(Self.setAsideName))
        let original = try writeGarbage("later garbage", at: url)

        _ = TranscriptHistory(url: url, unreadable: Self.guarded)
        #expect(try Data(contentsOf: folder.appendingPathComponent(Self.setAsideName)) == earlier)
        #expect(try Data(contentsOf: folder.appendingPathComponent(
            "historico.unreadable-20261221-211305-2.json")) == original)
    }

    @Test("a missing history is the normal case: no problem, no file")
    func missingFileIsNormal() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let h = TranscriptHistory(url: url, unreadable: Self.guarded)
        #expect(h.entries.isEmpty)
        #expect(h.loadProblem == nil)
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path),
                "opening does not create anything")
    }

    @Test("a readable history reports no problem")
    func readableFileReportsNothing() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        TranscriptHistory(url: url).add("fine")

        let h = TranscriptHistory(url: url, unreadable: Self.guarded)
        #expect(h.last?.text == "fine")
        #expect(h.loadProblem == nil)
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

        let h = TranscriptHistory(url: url, unreadable: refusing)
        h.add("lives in memory")
        h.add("and still works")

        #expect(h.entries.map(\.text) == ["and still works", "lives in memory"])
        #expect(try Data(contentsOf: url) == original, "nothing was written over it")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["historico.json"])
        let problem = try #require(h.loadProblem)
        #expect(problem.contains("historico.json"))
        #expect(problem.contains("could not be set aside"))
    }

    @Test("the problem line names the set-aside file and carries none of its contents")
    func problemLineNamesTheFileOnly() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try writeGarbage("[{\"text\":\"secret words", at: url)

        let h = TranscriptHistory(url: url, unreadable: Self.guarded)
        let problem = try #require(h.loadProblem)
        #expect(problem.contains(Self.setAsideName))
        #expect(problem.contains("history"))
        #expect(!problem.contains("secret"))
        #expect(problem.allSatisfy { $0.isASCII }, "a log line in English")
        #expect(!problem.contains("\n"), "one line")
    }

    /// The set-aside file is one more copy of what the person said.
    @Test("clearing also deletes the set-aside histories, and only those")
    func clearDeletesSetAsideHistories() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try writeGarbage("old", at: folder.appendingPathComponent(Self.setAsideName))
        _ = try writeGarbage("older", at: folder.appendingPathComponent("historico.unreadable-20260101-000000-2.json"))
        let vocab = try writeGarbage("vocab", at: folder.appendingPathComponent("vocabulario.unreadable-20261221-211305.json"))
        let other = try writeGarbage("wav", at: folder.appendingPathComponent("historico.unreadable-notes.txt"))
        _ = try writeGarbage("broken", at: url)

        let h = TranscriptHistory(url: url, unreadable: Self.guarded)
        h.add("said")
        #expect(h.setAsideCopies.count == 3, "the two old ones and the one set aside at this launch")
        #expect(h.clear().isEmpty, "nothing of the history is left to name")
        #expect(h.setAsideCopies.isEmpty)

        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left == ["historico.unreadable-notes.txt", "vocabulario.unreadable-20261221-211305.json"])
        #expect(try Data(contentsOf: folder.appendingPathComponent("vocabulario.unreadable-20261221-211305.json")) == vocab)
        #expect(try Data(contentsOf: folder.appendingPathComponent("historico.unreadable-notes.txt")) == other)
    }

    /// With the blocking file deleted by the person, there is nothing left to overwrite.
    @Test("clearing after a failed rename deletes the original and lets saving resume")
    func clearAfterFailedRenameResumesSaving() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try writeGarbage("not json at all", at: url)
        let refusing = UnreadableFile(move: { _, _ in throw CocoaError(.fileWriteNoPermission) })

        let h = TranscriptHistory(url: url, unreadable: refusing)
        h.clear()
        h.add("after clearing")
        #expect(TranscriptHistory(url: url).last?.text == "after clearing")
    }

    // MARK: - Whether the text reached the disk

    /// "Transcribe Again" takes the audio out of `pending/` on this answer:
    /// a save that failed in silence left the text only in memory, and the
    /// audio was gone with the next file of the queue.
    @Test("a save that reaches the disk says so, and the file holds the text")
    func saveReachesTheDisk() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let h = TranscriptHistory(url: url)

        #expect(h.add("said"))
        #expect(h.lastSaveReachedDisk)
        #expect(TranscriptHistory(url: url).last?.text == "said")
    }

    @Test("a write that fails says the text did not reach the disk, and the text stays in memory")
    func failedWriteIsReported() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let h = TranscriptHistory(url: url)
        h.add("before")
        let onDisk = try Data(contentsOf: url)
        // A folder that takes no new file: the atomic write cannot land, as
        // on a full disk.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        #expect(h.add("after"), "the text is in the list")
        #expect(!h.lastSaveReachedDisk)
        #expect(h.entries.map(\.text) == ["after", "before"])
        #expect(try Data(contentsOf: url) == onDisk, "the file on disk does not have it")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        h.add("once it can")
        #expect(h.lastSaveReachedDisk, "the answer is the last save's, not a latch")
    }

    @Test("a blocked history says no text reaches the disk")
    func blockedHistoryIsReported() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try writeGarbage("not json at all", at: url)
        let refusing = UnreadableFile(move: { _, _ in throw CocoaError(.fileWriteNoPermission) })

        let h = TranscriptHistory(url: url, unreadable: refusing)
        #expect(h.add("lives in memory"))
        #expect(!h.lastSaveReachedDisk)
    }

    /// A removal that fails used to stay in silence, and the menu said the
    /// history was cleared. Now the files left are handed back, read again.
    @Test("clearing hands back what it could not delete")
    func clearHandsBackWhatIsLeft() throws {
        let url = tempURL()
        let folder = url.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let h = TranscriptHistory(url: url)
        h.add("said")
        _ = try writeGarbage("old", at: folder.appendingPathComponent(Self.setAsideName))
        // A folder that takes no change: nothing in it can be deleted.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        #expect(h.clear().map(\.lastPathComponent) == ["historico.json", Self.setAsideName])
        #expect(h.entries.isEmpty)
    }
}
