import Foundation
import os
import Testing
@testable import NeverTypeCore

/// The wait for the microphone has a deadline, and a start that runs past it
/// is closed by itself. Born from 2026-12-26, when a microphone stuck since
/// the Mac woke up froze the app for 10 s at each press.
@Suite("Waiting for the microphone")
struct MicrophoneStartTests {
    private struct Refused: Error, Equatable {}

    /// A microphone the test holds stuck, and lets go when it wants to.
    private final class StuckMicrophone: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let ending: Result<Void, any Error>
        let events = OSAllocatedUnfairLock(initialState: [String]())

        init(ending: Result<Void, any Error>) { self.ending = ending }

        func start() throws {
            events.withLock { $0.append("start") }
            // The limit only bounds a broken test: `answer()` comes long before.
            _ = gate.wait(timeout: .now() + 20)
            try ending.get()
        }

        /// Says whether a press would still be refused at that moment.
        func close(refusing: Bool) { events.withLock { $0.append(refusing ? "close" : "close too late") } }
        func answer() { gate.signal() }
        var log: [String] { events.withLock { $0 } }
    }

    /// Waits for a condition, with a limit and an explicit failure.
    private func eventually(_ what: Comment, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
    }

    @Test("a microphone that opens in time is not closed, and the next one is accepted")
    func opensInTime() throws {
        let microphone = MicrophoneStart()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        for _ in 0..<3 {
            try microphone.run({ events.withLock { $0.append("start") } },
                               close: { events.withLock { $0.append("close") } })
            #expect(!microphone.isPending)
        }
        #expect(events.withLock { $0 } == ["start", "start", "start"])
    }

    @Test("the start does not run on the thread that waits for it")
    func startsOnAnotherThread() throws {
        let caller = pthread_mach_thread_np(pthread_self())
        let starter = OSAllocatedUnfairLock(initialState: caller)
        try MicrophoneStart().run({
            let here = pthread_mach_thread_np(pthread_self())
            starter.withLock { $0 = here }
        }, close: {})
        #expect(starter.withLock { $0 } != caller)
    }

    @Test("a refusal in time arrives as it came, and closing it stays with the caller")
    func refusesInTime() {
        let microphone = MicrophoneStart()
        let closed = OSAllocatedUnfairLock(initialState: false)
        #expect(throws: Refused()) {
            try microphone.run({ throw Refused() }, close: { closed.withLock { $0 = true } })
        }
        #expect(!closed.withLock { $0 })
        #expect(!microphone.isPending)
    }

    /// Both endings of a late answer. An open microphone nobody records from
    /// would keep the system's indicator lit, so the success is closed too.
    @Test("past the deadline every press is refused at once, until the late answer has been closed",
          arguments: [true, false])
    func isAbandonedAndClosed(opensLate: Bool) async throws {
        let stuck = StuckMicrophone(ending: opensLate ? .success(()) : .failure(Refused()))
        let microphone = MicrophoneStart(deadline: .milliseconds(50))

        let close: @Sendable () -> Void = { stuck.close(refusing: microphone.isPending) }

        #expect(throws: AudioError.self) { try microphone.run(stuck.start, close: close) }
        #expect(microphone.isPending)

        // The presses that piled up during the wait: none reaches the
        // microphone, and none waits for another deadline.
        let presses = ContinuousClock().measure {
            for _ in 0..<20 {
                #expect(throws: AudioError.self) { try microphone.run(stuck.start, close: close) }
            }
        }
        #expect(presses < .milliseconds(500), "20 presses took \(presses)")
        #expect(stuck.log == ["start"], "only the first press reached the microphone")

        stuck.answer()
        try await eventually("the late answer was never closed") { !microphone.isPending }
        #expect(stuck.log == ["start", "close"], "closed once, before the next start is accepted")

        let healthy = OSAllocatedUnfairLock(initialState: false)
        try microphone.run({ healthy.withLock { $0 = true } }, close: {})
        #expect(healthy.withLock { $0 }, "the next press opens the microphone")
    }
}
