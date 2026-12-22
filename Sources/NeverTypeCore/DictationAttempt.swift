/// Decides whether a trigger may start a dictation.
///
/// This is deliberately evaluated on every key press. Both permissions can be
/// changed in System Settings while the app is running, and a value captured at
/// launch would go stale. In particular, macOS may still deliver the modifier
/// event while Accessibility is off; what fails later is the synthetic paste.
public enum DictationAttempt: Equatable, Sendable {
    case startRecording
    /// Nobody answered the microphone prompt yet, so the trigger shows it
    /// again. On 2026-10-15 it never appeared at launch for one person, and
    /// the trigger stayed silent with nothing saying why.
    case requestMicrophoneAccess
    /// Denied or restricted: macOS will not show the prompt again, so the way
    /// out is the warning that opens the Microphone page in System Settings.
    case showMicrophoneWarning
    /// A microphone request is already in flight, at launch or from an
    /// earlier trigger. Asking again joins it and shows nothing, so the app
    /// says it is waiting (audit D1, 2026-10-15).
    case showMicrophoneWaitingAlert
    case showAccessibilityWarning
    /// Both permissions are in place and the model did not load. It loads only
    /// at launch, so recording would spend the whole dictation and fail at the
    /// end: until 2026-12-21 that is what happened, and the person learned it
    /// only after speaking (decided that day by the person who uses the app).
    case showModelWarning
    case waitForTranscription

    public static func decide(
        microphone: MicrophoneAccess,
        accessibilityAuthorized: Bool,
        isTranscribing: Bool = false,
        microphoneRequestPending: Bool = false,
        model: ModelState = .ready
    ) -> Self {
        guard !isTranscribing else { return .waitForTranscription }
        // Ahead of Accessibility, as at launch: its alert opens System Settings
        // on top of everything, and with the microphone prompt still up that
        // rebuilt, from the trigger, the race the launch order removed.
        if microphone == .notDetermined && microphoneRequestPending {
            return .showMicrophoneWaitingAlert
        }
        guard accessibilityAuthorized else { return .showAccessibilityWarning }
        switch microphone {
        // Only with both permissions: their alerts have a way out the person
        // can take now, and this one says to reopen, which fixes neither.
        // Still loading, the model may be there by the release; without Metal
        // it is slow and works. Both record as before.
        case .authorized: return model == .notLoaded ? .showModelWarning : .startRecording
        case .notDetermined: return .requestMicrophoneAccess
        case .denied, .restricted: return .showMicrophoneWarning
        }
    }

    public var startsRecording: Bool { self == .startRecording }

    /// The text of the alert the key shows without a model. `reason` is what
    /// the load gave back (`TranscriberError`), which names the script to run
    /// when there is one. The model loads only at launch, so the way out ends
    /// with reopening the app.
    public static func modelWarningText(reason: String) -> String {
        "Recording did not start, because the transcription model did not load: \(reason). "
            + "Once that is fixed, quit NeverType and open it again: the model only loads at launch."
    }
}

/// Rejects recursive presentation while an AppKit modal loop is already active.
///
/// `NSAlert.runModal()` continues pumping events. Without an explicit gate, a
/// second hotkey press can enter the same alert method and stack another modal
/// session before the first one returns.
public struct PresentationGate: Sendable {
    private var isPresenting = false

    public init() {}

    public mutating func begin() -> Bool {
        guard !isPresenting else { return false }
        isPresenting = true
        return true
    }

    public mutating func end() {
        isPresenting = false
    }
}
