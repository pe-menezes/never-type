import Foundation

/// Which lines the menu bar menu is made of, apart from the AppKit that draws
/// them.
///
/// The menu used to open with six lines of grey text you could not click before
/// anything you could: the trigger, its summary, both permissions, the model and
/// the version. Twelve lines, half of them unclickable. A permission that is
/// fine now says nothing, and the diagnostic lines come back with the Option
/// key held, which is where macOS puts diagnostics.
///
/// What the lean menu cannot do on its own is tell anyone the app is there:
/// reading a menu means having already found it. So the instruction lives in
/// three places at once. The two titles here carry the gesture, `Hotkey: Right ⌘`
/// and `Hands-free: double tap`; the full cycle sits inside those two submenus,
/// found by whoever goes looking; and the tooltip on the icon and on the orb
/// (`main.swift`) is the one that reaches somebody who never clicked anything.
///
/// Separated from `NSMenu` so that "which lines, given what state" is a function
/// whose answer a test can compare: the same split as `PasteTarget.decide(_:)`.
public enum MenuLayout {

    /// The Vocabulary item's title, with how many of each the person entered.
    ///
    /// The one title written here and not in the AppKit that draws it: the
    /// counts were pasted into a plural in `main.swift`, the menu said
    /// "1 terms, 1 replacements", and no test could read the result.
    public static func vocabularyTitle(terms: Int, replacements: Int) -> String {
        guard terms + replacements > 0 else { return "Vocabulary…" }
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        return "Vocabulary (\(count(terms, "term")), \(count(replacements, "replacement")))…"
    }

    /// The title of the line that sends the audio in `pending/` back to the
    /// model. With the count, so the person sees how many never became text.
    public static func transcribeAgainTitle(count: Int) -> String {
        "Transcribe Again (\(count))"
    }

    /// The question "Clear History…" asks before deleting, with how many
    /// transcriptions and how many audio files that never became text go.
    /// Written here so the singular, the plural and the two cases with no
    /// count are under test. With `changed`, the question comes back after a
    /// "Delete" because the lists moved, and says so first: the person just
    /// clicked and would otherwise see the same alert again.
    public static func clearQuestion(transcriptions: Int, pendingAudio: Int, changed: Bool = false) -> String {
        let why = changed ? "The history changed while this was open. " : ""
        return why + clearQuestionNumbers(transcriptions: transcriptions, pendingAudio: pendingAudio)
    }

    private static func clearQuestionNumbers(transcriptions: Int, pendingAudio: Int) -> String {
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
        var parts: [String] = []
        if transcriptions > 0 { parts.append(count(transcriptions, "transcription", "transcriptions")) }
        if pendingAudio > 0 {
            parts.append(count(pendingAudio, "recording that was never transcribed",
                               "recordings that were never transcribed"))
        }
        guard !parts.isEmpty else {
            return "This deletes the copy of what you said that is still on disk: the audio of the last "
                + "dictation, or a history that could not be read. It cannot be undone."
        }
        let audio = pendingAudio > 0 ? "any other audio" : "any audio"
        return "This deletes \(parts.joined(separator: " and ")), along with \(audio) NeverType kept. "
            + "It cannot be undone."
    }

    /// What "Clear History" deletes by name, as read at one moment: the
    /// transcriptions and the audio in `pending/`. Compared whole, not by
    /// count: with 30 transcriptions kept, a new one drops the oldest and
    /// the count stays 30.
    public struct ClearReading: Equatable, Sendable {
        public let transcriptions: [TranscriptEntry]
        public let pendingAudio: [URL]

        public init(transcriptions: [TranscriptEntry], pendingAudio: [URL]) {
            self.transcriptions = transcriptions
            self.pendingAudio = pendingAudio
        }
    }

    /// Asks the question of "Clear History…" until what the person confirmed
    /// is still what is on disk, and answers that reading, or `nil` on
    /// Cancel at any round.
    ///
    /// A dictation can end while the alert is open: the hotkey reaches the
    /// modal loop and the transcription's task runs on the main queue. Until
    /// 2026-12-22 the question counted before the alert and the deletion read
    /// again after "Delete", so it showed N and N+1 went, the extra one
    /// sometimes the only copy of audio that never became text (audit 3, D1).
    /// Whoever calls this deletes in the same turn, with no suspension, so
    /// nothing changes between the last read and the deletion.
    public static func confirmClear(read: () -> ClearReading, ask: (String) -> Bool) -> ClearReading? {
        var shown = read()
        var changed = false
        while ask(clearQuestion(transcriptions: shown.transcriptions.count,
                                pendingAudio: shown.pendingAudio.count, changed: changed)) {
            let now = read()
            if now == shown { return now }
            shown = now
            changed = true
        }
        return nil
    }

    /// The names of what "Clear History" could not delete, as the person
    /// finds them in the app's folder: `last.wav`, `pending/<name>.wav`.
    public static func leftoverNames(_ files: [URL], in folder: URL) -> [String] {
        let base = folder.standardizedFileURL.path + "/"
        return files.map { url in
            let path = url.standardizedFileURL.path
            return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent
        }
    }

    /// The alert after a "Clear History" that left files behind, with the
    /// names and where to find them.
    public static func leftoverText(_ names: [String]) -> String {
        "These files are still on disk: \(names.joined(separator: ", ")). "
            + "They are in ~/Library/Application Support/NeverType/, and can be deleted by hand."
    }

    /// Everything the menu asks about, as read at the moment it opens.
    ///
    /// Values, not the sources of them. Both permissions and the login item are
    /// queried from the system on every rebuild, because all three change from
    /// outside the app, and this type is the snapshot of one such reading.
    public struct Conditions: Equatable, Sendable {
        /// The four answers, not a yes or no: never answered and denied have
        /// different ways out (audit B2).
        public let microphone: MicrophoneAccess
        public let accessibilityAuthorized: Bool
        /// The Option key, held as the menu opens.
        public let showsDiagnostics: Bool
        /// Transcriptions kept, at most 30. Zero means nothing has been
        /// dictated yet in any session that kept history.
        public let historyCount: Int
        /// Whether a copy of what the person said is on disk apart from the
        /// transcriptions: `last.wav`, audio in `pending/`, a set-aside
        /// `historico.unreadable-*.json`, or a `recording.wav` left with no
        /// dictation using it. Read from disk at every rebuild.
        public let keptFiles: Bool
        /// How many audio files are in `pending/`, never transcribed.
        public let pendingAudio: Int
        /// A dictation records or is transcribed (`DictationCycle.isTranscribing`).
        public let dictating: Bool
        /// "Transcribe Again" runs its queue (`DictationCycle.transcribingAgain`).
        public let transcribingAgain: Bool
        /// The chosen key's name, `Trigger.label`.
        ///
        /// A value read from the state, the same as `historyCount`. The sentence
        /// the user reads is still assembled by the AppKit that draws it. The
        /// key reaches this file because the item is where the gesture is
        /// taught, and a gesture with no key named teaches nothing.
        public let triggerLabel: String
        /// Whether two taps lock the recording. Off, the key only records while
        /// it is held.
        public let handsFreeEnabled: Bool
        /// The second key's name, `Trigger.label`, or nil with none chosen.
        /// Read from the monitor at every rebuild, the same as `triggerLabel`:
        /// the title is where the gesture is taught, and a title that kept
        /// saying "double tap" with a key chosen taught half of the way in.
        public let handsFreeKeyLabel: String?
        /// `LoginItem.State` flattened into the two answers the menu draws: the
        /// checkmark, and whether macOS is the one holding it off. The
        /// three-state enum stays in `LoginItem`, and this file stays free of
        /// everything except the rule.
        public let startsAtLogin: Bool
        public let loginItemNeedsApproval: Bool
        /// Whether the pill stays on screen while idle, or only while a
        /// dictation is in progress. Queried at every rebuild, like the other
        /// toggles here; `PillVisibility` holds the rule and what turning it
        /// off costs.
        public let pillAlwaysVisible: Bool
        /// Whether a recording pauses the app that is playing. Queried at
        /// every rebuild, like the other toggles here. `MediaPause.firstValue`
        /// holds the rule for its first value on a Mac.
        public let pausesMedia: Bool
        /// Whether the checkout this build came from is still there, with
        /// `scripts/update.sh` in it: `UpdateCheck.isAvailable`, read on every
        /// rebuild. A copy with no checkout has nothing to check against, so
        /// the line is left out rather than shown disabled.
        public let updateCheckAvailable: Bool

        public init(microphone: MicrophoneAccess,
                    accessibilityAuthorized: Bool,
                    showsDiagnostics: Bool,
                    historyCount: Int,
                    keptFiles: Bool = false,
                    pendingAudio: Int = 0,
                    dictating: Bool = false,
                    transcribingAgain: Bool = false,
                    triggerLabel: String,
                    handsFreeEnabled: Bool,
                    handsFreeKeyLabel: String? = nil,
                    startsAtLogin: Bool,
                    loginItemNeedsApproval: Bool,
                    pillAlwaysVisible: Bool,
                    pausesMedia: Bool,
                    updateCheckAvailable: Bool = false) {
            self.microphone = microphone
            self.accessibilityAuthorized = accessibilityAuthorized
            self.showsDiagnostics = showsDiagnostics
            self.historyCount = historyCount
            self.keptFiles = keptFiles
            self.pendingAudio = pendingAudio
            self.dictating = dictating
            self.transcribingAgain = transcribingAgain
            self.triggerLabel = triggerLabel
            self.handsFreeEnabled = handsFreeEnabled
            self.handsFreeKeyLabel = handsFreeKeyLabel
            self.startsAtLogin = startsAtLogin
            self.loginItemNeedsApproval = loginItemNeedsApproval
            self.pillAlwaysVisible = pillAlwaysVisible
            self.pausesMedia = pausesMedia
            self.updateCheckAvailable = updateCheckAvailable
        }
    }

    /// One line of the menu. The titles stay with the AppKit that draws them,
    /// since a title is text for a person and this enum is a decision.
    public enum Row: Equatable, Sendable {
        case accessibilityMissing
        case openAccessibilitySettings
        case microphoneMissing
        case openMicrophoneSettings
        /// The microphone never answered. The app may not be in the Microphone
        /// list yet, and that page has no + button, so the way out is the
        /// prompt (audit B2).
        case askForMicrophone
        case trigger
        case gestureHint
        /// Carries the chosen key, because the title is where the gesture is
        /// taught: a menu you have to open to learn the menu exists reaches
        /// nobody who has not opened it.
        case hotkey(trigger: String)
        /// Carries the second key for the same reason `hotkey` carries the
        /// first. Nil with none chosen, and nil with the mode off: the title
        /// then says "off", and a key it does not listen to is not taught.
        case handsFree(enabled: Bool, key: String? = nil)
        case vocabulary
        /// Whether the pill stays on screen while idle. It sits at the root
        /// because it governs the pill everywhere. A place under Hotkey would
        /// say it applies while dictating with that key.
        case pillAlwaysVisible(enabled: Bool)
        /// Whether a recording pauses the app that is playing. At the root for
        /// the reason `pillAlwaysVisible` is: it applies to every dictation,
        /// whichever key starts it. It shipped under Hotkey, beside Sounds,
        /// and the author opened the menu after updating and did not find it
        /// (2026-10-03).
        case pauseMedia(enabled: Bool)
        /// The audio in `pending/` back to the model, oldest first, into the
        /// history (part 3b). Greyed during a dictation, which comes first.
        case transcribeAgain(count: Int, enabled: Bool)
        /// The same place while the queue runs, greyed.
        case transcribingAgain
        case copyLastTranscription
        case history(count: Int)
        /// At the root, under the history block, whenever anything is kept.
        /// It lived in the History submenu, which only appears from the second
        /// transcription on, so an audio in `pending/` or a lone `last.wav`
        /// had no way to be deleted (decided 2026-08-29 that the person can
        /// delete what they said, and 2026-12-21 that a failed audio is kept).
        case clearHistory
        case model
        case version
        case startAtLogin(enabled: Bool)
        case loginItemTurnedOff
        case openLoginItems
        /// A check the person starts, never the app: `git fetch` on the source
        /// checkout, and an alert with the answer. The only line whose click
        /// reaches the network, which is why there is no automatic version of
        /// it (`.vibeflow/decisions.md`, 2026-09-18).
        case checkForUpdates
        case quit
        case separator
    }

    /// The whole menu, in order.
    ///
    /// A missing permission opens the menu, above Hotkey and Vocabulary: with
    /// one of the two missing the app does not dictate at all, so it is the
    /// first thing to read and the way out is the line under it. Accessibility
    /// comes before the microphone because it is the one that blocks the
    /// trigger before any audio is captured.
    public static func rows(for conditions: Conditions) -> [Row] {
        var rows: [Row] = []

        if !conditions.accessibilityAuthorized {
            rows.append(.accessibilityMissing)
            rows.append(.openAccessibilitySettings)
        }
        // With its way out under it, like Accessibility. It used to come alone,
        // on the idea that macOS asks once at launch and that settles it; on
        // 2026-10-15 a person never saw that prompt and the menu offered
        // nothing.
        // Never answered, the way out is the prompt: the Microphone page may
        // not list the app yet, and it has no + button to add it.
        switch conditions.microphone {
        case .authorized:
            break
        case .notDetermined:
            rows.append(.microphoneMissing)
            rows.append(.askForMicrophone)
        case .denied, .restricted:
            rows.append(.microphoneMissing)
            rows.append(.openMicrophoneSettings)
        }
        if !rows.isEmpty { rows.append(.separator) }

        if conditions.showsDiagnostics {
            rows.append(.trigger)
            // The summary describes the double tap, so it goes where the double
            // tap goes. With hands-free off it would be a line of grey text
            // teaching a gesture that does nothing, and the line above it,
            // hold and speak, is by then the whole cycle.
            if conditions.handsFreeEnabled { rows.append(.gestureHint) }
        }

        rows.append(.hotkey(trigger: conditions.triggerLabel))
        rows.append(.handsFree(enabled: conditions.handsFreeEnabled,
                               key: conditions.handsFreeEnabled ? conditions.handsFreeKeyLabel : nil))
        rows.append(.vocabulary)
        rows.append(.pillAlwaysVisible(enabled: conditions.pillAlwaysVisible))
        rows.append(.pauseMedia(enabled: conditions.pausesMedia))

        // The block appears with the first transcription and the submenu with
        // the second: a "History (1)" holding the same text as the line above it
        // is a second copy of one item, not a history.
        if conditions.historyCount > 0 || conditions.keptFiles || conditions.transcribingAgain {
            rows.append(.separator)
            // Above the history, because it is what the history is missing.
            if conditions.transcribingAgain {
                rows.append(.transcribingAgain)
            } else if conditions.pendingAudio > 0 {
                rows.append(.transcribeAgain(count: conditions.pendingAudio, enabled: !conditions.dictating))
            }
            if conditions.historyCount > 0 {
                rows.append(.copyLastTranscription)
            }
            if conditions.historyCount > 1 {
                rows.append(.history(count: conditions.historyCount))
            }
            rows.append(.clearHistory)
        }

        if conditions.showsDiagnostics {
            rows.append(.separator)
            rows.append(.model)
            rows.append(.version)
        }

        rows.append(.separator)
        rows.append(.startAtLogin(enabled: conditions.startsAtLogin))
        if conditions.loginItemNeedsApproval {
            rows.append(.loginItemTurnedOff)
            rows.append(.openLoginItems)
        }
        // Same block as the login item: both are about the app itself, and
        // neither opens on a day the checkout is gone.
        if conditions.updateCheckAvailable {
            rows.append(.checkForUpdates)
        }
        rows.append(.quit)
        return rows
    }
}
