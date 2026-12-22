import Testing
@testable import NeverTypeCore

@Suite("Dictation attempt prerequisites")
struct DictationAttemptTests {
    /// Regression: global modifier monitoring can still deliver the trigger while
    /// Accessibility is off. Starting the recorder in that state spends the whole
    /// dictation and transcription before the final ⌘V silently goes nowhere.
    @Test("missing Accessibility returns a warning decision that cannot start recording")
    func accessibilityMissingBlocksBeforeRecording() {
        let decision = DictationAttempt.decide(
            microphone: .authorized,
            accessibilityAuthorized: false)

        #expect(decision == .showAccessibilityWarning)
        #expect(!decision.startsRecording)
    }

    /// Regression, 2026-10-15: a person installed through an agent, macOS showed
    /// the Accessibility prompt and never the microphone one, and from then on
    /// the trigger did nothing and nothing said why. A microphone nobody has
    /// answered for yet is a question still open, so the trigger asks it again;
    /// the system prompt is the only place it can be answered.
    @Test("a microphone never answered asks again, and does not start recording")
    func undeterminedMicrophoneAsksAgain() {
        let decision = DictationAttempt.decide(
            microphone: .notDetermined,
            accessibilityAuthorized: true)

        #expect(decision == .requestMicrophoneAccess,
                "expected the system prompt again, got \(decision)")
        #expect(!decision.startsRecording)
    }

    /// Denied or restricted, macOS no longer shows its prompt: asking again is a
    /// call that returns at once and changes nothing. The way out is the
    /// Settings page, so the trigger shows the warning that opens it.
    @Test("a denied or restricted microphone shows the warning with the way to Settings",
          arguments: [MicrophoneAccess.denied, .restricted])
    func refusedMicrophoneWarns(access: MicrophoneAccess) {
        let decision = DictationAttempt.decide(
            microphone: access,
            accessibilityAuthorized: true)

        #expect(decision == .showMicrophoneWarning,
                "\(access): expected the warning, got \(decision)")
        #expect(!decision.startsRecording)
    }

    @Test("both permissions in place start the recording")
    func everythingGrantedRecords() {
        let decision = DictationAttempt.decide(
            microphone: .authorized,
            accessibilityAuthorized: true)

        #expect(decision == .startRecording)
    }

    /// Accessibility keeps its place in front: without it the paste cannot
    /// land, and that holds whatever the microphone says.
    @Test("missing Accessibility comes first, whatever the microphone says",
          arguments: [MicrophoneAccess.notDetermined, .denied, .restricted])
    func accessibilityBeforeMicrophone(access: MicrophoneAccess) {
        let decision = DictationAttempt.decide(
            microphone: access,
            accessibilityAuthorized: false)

        #expect(decision == .showAccessibilityWarning)
    }

    /// Audit D1, 2026-10-15: with the launch prompt still open, a second
    /// request joins the first and shows nothing, so the trigger was the
    /// slashed icon and nothing else. With a request in flight the trigger
    /// says so in the app's own words instead.
    @Test("with a microphone request in flight, the trigger shows the waiting alert",
          arguments: [true, false])
    func pendingRequestShowsTheWaitingAlert(accessibility: Bool) {
        let decision = DictationAttempt.decide(
            microphone: .notDetermined,
            accessibilityAuthorized: accessibility,
            microphoneRequestPending: true)

        #expect(decision == .showMicrophoneWaitingAlert,
                "accessibility \(accessibility): expected the waiting alert, got \(decision)")
        #expect(!decision.startsRecording)
    }

    /// The Accessibility alert opens System Settings on top of everything, and
    /// with the microphone prompt still up that covers it: the same race the
    /// launch order removed. Microphone first, as at launch.
    @Test("with no microphone request in flight, missing Accessibility keeps its place")
    func noPendingRequestKeepsAccessibilityFirst() {
        let decision = DictationAttempt.decide(
            microphone: .notDetermined,
            accessibilityAuthorized: false,
            microphoneRequestPending: false)

        #expect(decision == .showAccessibilityWarning)
    }

    /// The flag is the app's own and can lag the system by one turn: the
    /// answer has arrived, the request has not returned yet. The system's
    /// reading wins.
    @Test("a microphone already answered ignores a request still marked in flight",
          arguments: [MicrophoneAccess.authorized, .denied, .restricted])
    func answeredMicrophoneIgnoresThePendingFlag(access: MicrophoneAccess) {
        let decision = DictationAttempt.decide(
            microphone: access,
            accessibilityAuthorized: true,
            microphoneRequestPending: true)

        #expect(decision == DictationAttempt.decide(microphone: access, accessibilityAuthorized: true),
                "\(access): got \(decision)")
    }

    @Test("a transcription in progress waits, even with a microphone request in flight")
    func transcriptionWaitsBeforeThePendingRequest() {
        let decision = DictationAttempt.decide(
            microphone: .notDetermined,
            accessibilityAuthorized: true,
            isTranscribing: true,
            microphoneRequestPending: true)

        #expect(decision == .waitForTranscription)
    }

    @Test("a transcription in progress waits, before any permission is asked")
    func transcriptionWaitsFirst() {
        let decision = DictationAttempt.decide(
            microphone: .notDetermined,
            accessibilityAuthorized: false,
            isTranscribing: true)

        #expect(decision == .waitForTranscription)
    }

    // MARK: - The model

    /// Every state the model load can be in, in the order the app goes
    /// through them.
    static let modelStates: [ModelState] = [.loading, .ready, .notLoaded, .noMetal]

    /// Decided on 2026-12-21 by the person who uses the app (never-type-nucleo
    /// part 2b): without a model the key used to record, and the failure only
    /// came once the person had finished speaking. The model loads only at
    /// launch, so a model that did not load will not be there at the release
    /// either. Still loading, it may be by then, and without Metal it is slow
    /// but works: both record as before.
    @Test("with both permissions, only a model that did not load refuses the recording",
          arguments: modelStates)
    func modelWithBothPermissions(model: ModelState) {
        let decision = DictationAttempt.decide(
            microphone: .authorized,
            accessibilityAuthorized: true,
            model: model)

        let expected: DictationAttempt = model == .notLoaded ? .showModelWarning : .startRecording
        #expect(decision == expected, "\(model): got \(decision)")
        #expect(decision.startsRecording == (model != .notLoaded))
    }

    /// The reads a key press can come with, apart from the model, where
    /// something other than the model stands in the way.
    enum Blocker: CaseIterable, Sendable {
        case accessibility, microphoneUnanswered, microphoneDenied, microphoneRestricted,
             requestInFlight, transcribing

        var microphone: MicrophoneAccess {
            switch self {
            case .accessibility: return .authorized
            case .microphoneUnanswered, .requestInFlight, .transcribing: return .notDetermined
            case .microphoneDenied: return .denied
            case .microphoneRestricted: return .restricted
            }
        }
        var accessibility: Bool { self != .accessibility }
        var pending: Bool { self == .requestInFlight }
        var isTranscribing: Bool { self == .transcribing }
    }

    /// A permission missing keeps its own answer whatever the model says: its
    /// alert has a way out the person can take now, and the model's says to
    /// quit and open again, which would not fix the permission.
    @Test("with a permission missing or a transcription running, the model changes nothing",
          arguments: modelStates, Blocker.allCases)
    func modelBehindTheOtherAnswers(model: ModelState, blocker: Blocker) {
        let withModel = DictationAttempt.decide(
            microphone: blocker.microphone,
            accessibilityAuthorized: blocker.accessibility,
            isTranscribing: blocker.isTranscribing,
            microphoneRequestPending: blocker.pending,
            model: model)
        let withoutModel = DictationAttempt.decide(
            microphone: blocker.microphone,
            accessibilityAuthorized: blocker.accessibility,
            isTranscribing: blocker.isTranscribing,
            microphoneRequestPending: blocker.pending)

        #expect(withModel == withoutModel, "\(model), \(blocker): got \(withModel)")
        #expect(withModel != .showModelWarning && !withModel.startsRecording)
    }

    /// The reason is the one the load gave back, which names the script when
    /// there is one, and the way out is to reopen, because the model loads
    /// only at launch.
    @Test("the model warning says recording did not start, gives the reason, and says to reopen")
    func modelWarningText() {
        let reason = "model not found at /Applications/NeverType.app/model.bin. Run scripts/fetch-model.sh"
        #expect(DictationAttempt.modelWarningText(reason: reason)
            == "Recording did not start, because the transcription model did not load: "
            + "model not found at /Applications/NeverType.app/model.bin. Run scripts/fetch-model.sh. "
            + "Once that is fixed, quit NeverType and open it again: the model only loads at launch.")
    }

    @Test("a visible warning rejects reentrant presentation until it ends")
    func warningPresentationRejectsReentry() {
        var gate = PresentationGate()

        let first = gate.begin()
        let reentrant = gate.begin()
        gate.end()
        let afterEnding = gate.begin()

        #expect(first)
        #expect(!reentrant)
        #expect(afterEnding)
    }
}
