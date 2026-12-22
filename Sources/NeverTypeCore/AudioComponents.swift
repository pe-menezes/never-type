import AudioToolbox
import Foundation

/// Asks macOS for the audio component list at launch, off the main thread.
///
/// The first `AudioRecorder.start()` of a process creates the engine and reads
/// its input node on the main thread, and that is when macOS hands over the
/// component list. When the system service that answers it is down, launchd
/// starts it and it scans the Carbon components before replying. Measured on
/// 2026-12-22: 1,527 ms from the key to the microphone on the first dictation
/// after launch, 68 to 72 ms on the next three, with 1.31 s of that wait spent
/// in the scan. The speech in that window was not recorded, and two taps made
/// during it arrived together: a dictation of 0 samples and a refusal. The
/// service goes down and comes back by itself through the day (12 scans of
/// 1.1 to 2.8 s between 07:20 and 16:03), so the wait moves to launch, where
/// nobody is speaking. With the service up the lookup costs 3 to 14 ms in a
/// fresh process and 0.001 ms the second time.
public enum AudioComponents {

    /// The unit the engine's input node stands on. Finding it creates no
    /// engine, opens no microphone and asks for no permission.
    public static func findHALOutput() -> Bool {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        return AudioComponentFindNext(nil, &description) != nil
    }

    /// Runs `find` on a detached task and returns the line for the session log.
    ///
    /// Detached, so a caller on the main actor does not carry the lookup onto
    /// the main thread. High priority because a key pressed while the scan is
    /// still running makes the main thread wait on this same lookup, and a
    /// low priority task would hold it back further.
    public static func warmUp(find: @escaping @Sendable () -> Bool = findHALOutput) async -> String {
        await Task.detached(priority: .high) {
            var found = false
            let elapsed = ContinuousClock().measure { found = find() }
            return line(found: found, elapsed: elapsed)
        }.value
    }

    public static func line(found: Bool, elapsed: Duration) -> String {
        let ms = Int((elapsed / .milliseconds(1)).rounded())
        if found {
            return "audio components: ready in \(ms) ms"
        }
        return "audio components: HAL output unit not found after \(ms) ms;"
            + " dictation cannot open the microphone until macOS lists it"
    }
}
