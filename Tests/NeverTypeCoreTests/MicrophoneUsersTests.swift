import Foundation
import Testing
@testable import NeverTypeCore

/// Who holds a microphone that does not answer, by the name the person knows.
@Suite("Apps using the microphone")
struct MicrophoneUsersTests {

    @Test("a helper counts as the app it ships in, once, and NeverType is left out")
    func namesByApp() {
        let paths: [pid_t: String] = [
            10: "/Applications/Zoom.app/Contents/Frameworks/Zoom Helper.app/Contents/MacOS/Zoom Helper",
            11: "/Applications/Zoom.app/Contents/MacOS/Zoom",
            12: "/Applications/NeverType.app/Contents/MacOS/NeverType",
            13: "/usr/libexec/corespeechd",
            14: "/Users/someone/Applications/Voice Memos.app/Contents/MacOS/VoiceMemos",
        ]
        // 99 quit between the list and the path.
        let names = MicrophoneUsers.names(of: [10, 11, 12, 99, 13, 14], ownProcess: 12) { paths[$0] }
        #expect(names == ["Zoom", "corespeechd", "Voice Memos"])
    }

    @Test("the alert names the apps, and with none it still says what to do", arguments: [
        ([String](), "Recording did not start. Stop any call or recording in other apps, then try again."),
        (["Zoom"], "Recording did not start. Zoom has the microphone open. Stop it there or quit the app, then try again."),
        (["Zoom", "FaceTime"],
         "Recording did not start. Zoom and FaceTime have the microphone open. Stop it there or quit those apps, then try again."),
        (["Zoom", "FaceTime", "Safari"],
         "Recording did not start. Zoom, FaceTime, and Safari have the microphone open. Stop it there or quit those apps, then try again."),
    ])
    func alertText(apps: [String], text: String) {
        #expect(MicrophoneUsers.stuckText(apps: apps) == text)
    }

    /// The real list, whoever is on it: the read ends and never names this process.
    @Test("reading the list from macOS ends, without this process on it")
    func readsTheSystem() async {
        let names = await MicrophoneUsers.others()
        #expect(!names.contains(ProcessInfo.processInfo.processName))
    }
}
