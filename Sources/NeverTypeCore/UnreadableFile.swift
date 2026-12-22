import Foundation

/// Reads a JSON file that holds the person's data, and sets aside one that
/// exists but cannot be read, before anything gets written over it.
///
/// Until 2026-12, `TranscriptHistory` and `Vocabulary` swallowed the error: the
/// app opened with an empty list and the first save wrote over the file, so a
/// history or vocabulary that a person could still rescue by hand was lost for
/// good, in silence. The rule lives here once, and both types use it.
///
/// - A missing file is the normal case on a first launch: nothing happens.
/// - A file that exists and cannot be read or decoded is renamed in the same
///   folder to `<stem>.unreadable-<YYYYMMDD-HHMMSS>.json`. A name already taken
///   gets a numeric suffix; an existing file is never overwritten.
/// - If the rename fails, the original stays untouched and the caller must not
///   save over it while the app runs (`Load.blocked`).
public struct UnreadableFile: Sendable {
    /// Renames a file. A parameter so the failure path can be exercised: without
    /// it, the only way to make the rename fail is to break the folder's
    /// permissions, which also breaks the read the test needs.
    public typealias Move = @Sendable (_ from: URL, _ to: URL) throws -> Void

    public enum Load<Value> {
        /// No file at the path.
        case missing
        case loaded(Value)
        /// Unreadable, and moved aside: the caller starts empty and saves freely.
        case setAside(problem: String)
        /// Unreadable, and the move failed: the caller starts empty and must not
        /// save, because saving would overwrite the only copy.
        case blocked(problem: String)
    }

    private let move: Move
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone

    public init(move: @escaping Move = { try FileManager.default.moveItem(at: $0, to: $1) },
                now: @escaping @Sendable () -> Date = { Date() },
                timeZone: TimeZone = .current) {
        self.move = move
        self.now = now
        self.timeZone = timeZone
    }

    /// Loads `url` as `Value`. `what` names the file in the problem line
    /// ("history", "vocabulary").
    ///
    /// The problem line goes to the log, so it carries the file names and the
    /// error code, never the contents: a history is what the person said, and
    /// the log has carried no dictated text since 2026-08-29.
    public func load<Value: Decodable>(_ type: Value.Type, from url: URL, what: String) -> Load<Value> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let failure: String
        if let data = try? Data(contentsOf: url) {
            if let value = try? JSONDecoder().decode(Value.self, from: data) { return .loaded(value) }
            failure = "could not be decoded"
        } else {
            failure = "could not be read"
        }
        let original = url.lastPathComponent
        do {
            let target = try setAside(url)
            return .setAside(problem: "\(what) file \(original) \(failure); "
                + "set aside as \(target.lastPathComponent), starting empty")
        } catch {
            let ns = error as NSError
            return .blocked(problem: "\(what) file \(original) \(failure) and could not be set aside "
                + "(\(ns.domain) \(ns.code)); left untouched, nothing is saved over it until the app restarts")
        }
    }

    /// Moves `url` to the first free `<stem>.unreadable-<stamp>[-n].json`.
    private func setAside(_ url: URL) throws -> URL {
        let folder = url.deletingLastPathComponent()
        let candidate = Self.firstFree(in: folder, named: Self.unreadableName(for: url, at: now(), timeZone: timeZone))
        // `moveItem` itself refuses an existing destination, so a file that
        // appears between the check and the move is not overwritten either.
        try move(url, candidate)
        return candidate
    }

    /// `historico.json` at 2026-12-21 21:13:05 → `historico.unreadable-20261221-211305.json`.
    public static func unreadableName(for url: URL, at date: Date, timeZone: TimeZone) -> String {
        "\(prefix(for: url))\(stamp(date, timeZone: timeZone)).\(url.pathExtension)"
    }

    /// `YYYYMMDD-HHMMSS` in `timeZone`. Also the name of an audio kept in
    /// `pending/` (`KeptAudio`): one stamp for every file the app sets aside.
    public static func stamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    /// `name` in `folder`, or the first `<stem>-<n>.<ext>` from 2 on that is
    /// free. The caller's move must still refuse an existing destination.
    static func firstFree(in folder: URL, named name: String) -> URL {
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(suffixed(name, n))
            n += 1
        }
        return candidate
    }

    /// The set-aside copies of `url` in its folder, in any order.
    public static func setAsideCopies(of url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let prefix = prefix(for: url)
        let suffix = "." + url.pathExtension
        return names
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
            .map { folder.appendingPathComponent($0) }
    }

    private static func prefix(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent + ".unreadable-"
    }

    private static func suffixed(_ name: String, _ n: Int) -> String {
        let url = URL(fileURLWithPath: name)
        return "\(url.deletingPathExtension().lastPathComponent)-\(n).\(url.pathExtension)"
    }
}
