import CoreAudio
import Darwin
import Foundation

/// Which other apps have the microphone open, for the alert of a microphone
/// that does not answer (`MicrophoneStart`).
///
/// On 2026-12-26 the microphone was stuck for 97 s while another app held it
/// open since before the Mac slept, and it opened in 34 ms the first instant
/// nobody held it. NeverType cannot make another app let go. The person can,
/// once they know which one it is: that day they quit and reopened NeverType,
/// which changes nothing.
public enum MicrophoneUsers {
    /// Read away from the main thread: the abandoned start is still inside
    /// CoreAudio, and a read could wait for it.
    public static func others() async -> [String] {
        await Task.detached(priority: .userInitiated) {
            names(of: processesRunningInput(), ownProcess: getpid(), path: executablePath)
        }.value
    }

    /// The alert's text. The interface is in English, and so is the list.
    public static func stuckText(apps: [String]) -> String {
        guard !apps.isEmpty else {
            return "Recording did not start. Stop any call or recording in other apps, then try again."
        }
        let list = apps.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return apps.count == 1
            ? "Recording did not start. \(list) has the microphone open. Stop it there or quit the app, then try again."
            : "Recording did not start. \(list) have the microphone open. Stop it there or quit those apps, then try again."
    }

    /// One name per app, in the order macOS lists the processes. NeverType is
    /// left out: its own abandoned start can be on the list.
    static func names(of processes: [pid_t], ownProcess: pid_t, path: (pid_t) -> String?) -> [String] {
        var names: [String] = []
        for process in processes where process != ownProcess {
            guard let name = path(process).flatMap(appName), !names.contains(name) else { continue }
            names.append(name)
        }
        return names
    }

    /// The outermost bundle in the path, because the process that records is
    /// often a helper inside the app the person knows. With no bundle, the
    /// name of the executable.
    static func appName(path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let bundle = parts.first(where: { $0.hasSuffix(".app") }) else { return parts.last }
        return String(bundle.dropLast(".app".count))
    }

    /// Empty when macOS does not answer, and the alert then names nobody.
    private static func processesRunningInput() -> [pid_t] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let idSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = InputRouting.property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size >= idSize else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size / idSize))
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size / idSize))
            .filter { InputRouting.readUInt32(kAudioProcessPropertyIsRunningInput, on: $0) == 1 }
            .compactMap { InputRouting.readUInt32(kAudioProcessPropertyPID, on: $0).map(pid_t.init(bitPattern:)) }
    }

    private static func executablePath(_ process: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(process, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}
