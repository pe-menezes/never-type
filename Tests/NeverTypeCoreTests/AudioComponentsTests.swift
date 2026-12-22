import Foundation
import Testing
@testable import NeverTypeCore

/// Asking macOS for the audio component list at launch, off the main thread.
///
/// On 2026-12-22 the first dictation after launch took 1,527 ms from the key
/// to the microphone, against 68 to 72 ms for the next three: `start()` asked
/// for the list on the main thread while the system service that answers it
/// was still scanning. The warm-up moves that wait to launch. No test here
/// reads a clock: the lookup is passed in, and the elapsed time only shapes
/// the text of the line.
@Suite("Audio components warm-up")
struct AudioComponentsTests {

    @Test("a unit found writes the ready line with the milliseconds")
    func found() async {
        let line = await AudioComponents.warmUp(find: { true })
        #expect(line.hasPrefix("audio components: ready in "), "\(line)")
        #expect(line.hasSuffix(" ms"), "\(line)")
    }

    @Test("a unit not found says so, and what it means for the person")
    func notFound() async {
        let line = await AudioComponents.warmUp(find: { false })
        #expect(line.hasPrefix("audio components: HAL output unit not found after "), "\(line)")
        #expect(line.contains("dictation cannot open the microphone"), "\(line)")
    }

    @Test("the line carries the elapsed time it is given, rounded to whole ms")
    func lineText() {
        #expect(AudioComponents.line(found: true, elapsed: .milliseconds(1310))
                == "audio components: ready in 1310 ms")
        #expect(AudioComponents.line(found: true, elapsed: .microseconds(1))
                == "audio components: ready in 0 ms")
        #expect(AudioComponents.line(found: false, elapsed: .milliseconds(7)).hasPrefix(
            "audio components: HAL output unit not found after 7 ms"))
    }

    /// The point of the warm-up: a lookup on the main thread is the 1.5 s
    /// freeze it exists to move. The caller here is on the main actor, like
    /// the launch in `main.swift`.
    @MainActor
    @Test("the lookup runs off the main thread when the caller is on the main actor")
    func offMain() async {
        let onMain = Flag()
        _ = await AudioComponents.warmUp(find: {
            onMain.set(pthread_main_np() != 0)
            return true
        })
        #expect(onMain.value == false)
    }

    /// The real call, on the Mac that runs the suite: the unit the input node
    /// stands on has to be in the list.
    @Test("the real lookup finds the HAL output unit on this Mac")
    func realLookup() async {
        #expect(AudioComponents.findHALOutput())
        let line = await AudioComponents.warmUp()
        #expect(line.hasPrefix("audio components: ready in "), "\(line)")
    }
}

/// Written by the lookup's thread, read by the test after the await.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?
    func set(_ newValue: Bool) { lock.withLock { stored = newValue } }
    var value: Bool? { lock.withLock { stored } }
}
