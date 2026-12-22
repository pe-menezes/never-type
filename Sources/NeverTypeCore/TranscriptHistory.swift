import Foundation

/// A saved transcription.
public struct TranscriptEntry: Codable, Equatable, Sendable {
    public let text: String
    public let date: Date

    public init(text: String, date: Date) {
        self.text = text
        self.date = date
    }
}

/// The history of the last transcriptions.
///
/// There used to be only the last one, in an `ultima-transcricao.txt`, and it
/// served as a safety net for when the paste landed nowhere. One dictation after
/// another erased the previous one.
///
/// This is a record of what the user said, so three decisions are deliberate and
/// not inherited defaults:
///
/// - **Cap of 30.** It is not "keep everything": past 30, the oldest drops off.
/// - **Stays in plain text on disk**, inside the app's own Application Support.
///   Encrypting would require a key, and the key would live next to the file on
///   the same machine — ceremony with no gain. Whoever has local access to the
///   account already reads `last.wav`, which is the whole recording.
/// - **Can be deleted**, from the menu, without hunting for a file.
public final class TranscriptHistory {
    /// How many entries survive. Above this, the oldest goes.
    public static let limit = 30

    private let url: URL
    /// Most recent first: it is the order the menu shows and the one "the last"
    /// is read in.
    public private(set) var entries: [TranscriptEntry] = []
    /// What went wrong reading the file at launch, as one line for the log, or
    /// `nil` when the file was fine or did not exist. Names files, never their
    /// contents.
    public private(set) var loadProblem: String?
    /// False while an unreadable file could not be set aside: saving would
    /// overwrite the only copy, so the list lives in memory until a restart.
    private var canSave = true
    /// Whether the last save reached the disk. False when the write failed
    /// (a full disk) or when saving is blocked (`canSave`): the list in memory
    /// has the text either way, and until 2026-12-22 nobody could tell. Read
    /// by "Transcribe Again", whose audio leaves `pending/` only once its text
    /// is on disk.
    public private(set) var lastSaveReachedDisk = false

    public init(url: URL, unreadable: UnreadableFile = UnreadableFile()) {
        self.url = url
        load(unreadable)
    }

    public var last: TranscriptEntry? { entries.first }

    /// Saves a new transcription. Empty text does not go in.
    @discardableResult
    public func add(_ text: String, at date: Date = Date()) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        entries.insert(TranscriptEntry(text: trimmed, date: date), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
        return true
    }

    /// The set-aside unreadable histories in the folder, which "Clear
    /// History" deletes with the rest.
    public var setAsideCopies: [URL] { UnreadableFile.setAsideCopies(of: url) }

    /// Answers the files still on disk afterwards, read again: a removal that
    /// failed used to stay in silence.
    @discardableResult
    public func clear() -> [URL] {
        entries.removeAll()
        // Removes the file, not just the contents: an empty file named like a
        // history still says a history existed.
        try? FileManager.default.removeItem(at: url)
        // A set-aside unreadable history is one more copy of what the person
        // said, and "Clear History" promises none is left.
        for copy in setAsideCopies {
            try? FileManager.default.removeItem(at: copy)
        }
        // With the blocking file gone there is nothing left to overwrite.
        if !FileManager.default.fileExists(atPath: url.path) { canSave = true }
        let left = FileManager.default.fileExists(atPath: url.path) ? [url] : []
        return left + setAsideCopies.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Disk

    private func load(_ unreadable: UnreadableFile) {
        // An unreadable history cannot crash the app: it starts empty, and the
        // file is set aside first so the next save does not erase it.
        switch unreadable.load([TranscriptEntry].self, from: url, what: "history") {
        case .missing:
            break
        case .loaded(let decoded):
            entries = Array(decoded.prefix(Self.limit))
        case .setAside(let problem):
            loadProblem = problem
        case .blocked(let problem):
            loadProblem = problem
            canSave = false
        }
    }

    private func save() {
        lastSaveReachedDisk = canSave && write()
    }

    /// Whether the list reached the disk.
    private func write() -> Bool {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return false }
        // Atomic: a write interrupted midway would leave a truncated JSON, and
        // the whole history would be discarded on the next launch.
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
