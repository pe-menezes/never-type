import Foundation
import Testing
@testable import NeverTypeCore

/// The rule both `TranscriptHistory` and `Vocabulary` use for a file that
/// exists and cannot be read. The behavior each type shows is tested in its own
/// suite; this one covers the naming and the read failure, which is not a
/// decoding failure.
@Suite("Unreadable file set aside")
struct UnreadableFileTests {

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("nevertype-unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("the name carries the date and time in the zone it is given")
    func nameCarriesTheStamp() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z"))
        let url = URL(fileURLWithPath: "/nowhere/historico.json")

        #expect(UnreadableFile.unreadableName(for: url, at: date, timeZone: TimeZone(identifier: "UTC")!)
                == "historico.unreadable-20261221-211305.json")
        #expect(UnreadableFile.unreadableName(for: url, at: date,
                                              timeZone: TimeZone(identifier: "America/Sao_Paulo")!)
                == "historico.unreadable-20261221-181305.json")
    }

    /// Without read permission, `Data(contentsOf:)` fails before any decoding:
    /// the file still exists and still holds the person's data.
    @Test("a file that cannot be read is set aside like one that cannot be decoded")
    func unreadablePermissionsAreSetAside() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("vocabulario.json")
        let original = Data("{\"terms\":[],\"replacements\":[]}".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-21T21:13:05Z"))
        let guarded = UnreadableFile(now: { date }, timeZone: TimeZone(identifier: "UTC")!)
        let result = guarded.load([String].self, from: url, what: "vocabulary")

        guard case .setAside(let problem) = result else {
            Issue.record("expected the file to be set aside, got \(result)")
            return
        }
        #expect(problem.contains("could not be read"))
        let aside = folder.appendingPathComponent("vocabulario.unreadable-20261221-211305.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
        #expect(try Data(contentsOf: aside) == original)
    }

    @Test("only the set-aside copies of that file count as copies")
    func copiesMatchStemAndExtension() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["historico.json", "historico.unreadable-20261221-211305.json",
                     "historico.unreadable-20261221-211305-2.json", "historico.unreadable-x.txt",
                     "vocabulario.unreadable-20261221-211305.json", "last.wav"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }

        let copies = UnreadableFile.setAsideCopies(of: folder.appendingPathComponent("historico.json"))
        #expect(copies.map(\.lastPathComponent).sorted()
                == ["historico.unreadable-20261221-211305-2.json", "historico.unreadable-20261221-211305.json"])
    }
}
