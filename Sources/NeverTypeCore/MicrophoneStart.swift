import Foundation
import os

/// Opens the microphone away from the main thread, and waits only so long.
///
/// `AVAudioEngine.start()` is synchronous, and with a microphone that gives no
/// audio macOS takes 10 s to answer. On 2026-12-26 the built-in one woke up
/// from sleep stuck, with another app holding it: seven presses froze the app
/// for 71 s out of 97, and the presses made during one wait arrived together
/// and started the next.
///
/// A start still running at the deadline is abandoned. It goes on in its own
/// thread, nobody waits for it, and whatever it opened is closed there as soon
/// as it returns, so the microphone is never left open between uses. Until
/// then every press is refused at once: a second engine on a microphone that
/// is not answering would only wait behind the first.
final class MicrophoneStart: Sendable {
    /// Six times the slowest healthy start seen: 96 starts on 25 and 26
    /// December 2026 took 40 ms at the median and 511 ms at most. The room is
    /// for a Bluetooth headset, which switches profile when its mic opens.
    static let deadline: DispatchTimeInterval = .seconds(3)

    private enum Phase {
        case idle, starting, abandoned
        case answered(Result<Void, any Error>)
    }

    private let deadline: DispatchTimeInterval
    private let phase = OSAllocatedUnfairLock(initialState: Phase.idle)
    private let queue = DispatchQueue(label: "com.nevertype.microphone-start", qos: .userInteractive)

    init(deadline: DispatchTimeInterval = MicrophoneStart.deadline) {
        self.deadline = deadline
    }

    /// An abandoned start has not returned yet. Asked before touching
    /// CoreAudio at all: the app's own start is still inside it.
    var isPending: Bool {
        phase.withLock { if case .idle = $0 { false } else { true } }
    }

    /// Runs `start` and gives back what it gave, or throws
    /// `AudioError.microphoneNotAnswering` at the deadline.
    ///
    /// `close` runs only for an abandoned start, after it returns, whether it
    /// opened the microphone or not, and before the next one is accepted.
    func run(_ start: @escaping @Sendable () throws -> Void, close: @escaping @Sendable () -> Void) throws {
        let accepted = phase.withLock { phase in
            guard case .idle = phase else { return false }
            phase = .starting
            return true
        }
        guard accepted else { throw AudioError.microphoneNotAnswering }

        let answered = DispatchSemaphore(value: 0)
        queue.async { [phase] in
            let result = Result { try start() }
            let abandoned = phase.withLock { phase in
                if case .abandoned = phase { return true }
                phase = .answered(result)
                return false
            }
            if abandoned {
                close()
                phase.withLock { $0 = .idle }
            } else {
                answered.signal()
            }
        }

        // The phase decides, and the semaphore only wakes this thread up: an
        // answer in the same instant as the deadline is an answer.
        _ = answered.wait(timeout: .now() + deadline)
        let result = phase.withLock { phase -> Result<Void, any Error>? in
            if case .answered(let result) = phase {
                phase = .idle
                return result
            }
            phase = .abandoned
            return nil
        }
        guard let result else { throw AudioError.microphoneNotAnswering }
        try result.get()
    }
}
