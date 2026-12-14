import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import NeverTypeCore

@Suite("Dictation input routing")
struct InputRoutingTests {
    private let builtIn = InputRouting.Device(id: 1, name: "MacBook Microphone", transport: .builtIn)
    private let headset = InputRouting.Device(id: 2, name: "AirPods Pro", transport: .bluetooth)

    @MainActor
    private final class DiagnosticMessages {
        var lines: [String] = []
    }

    // Opening the default AirPods mic cost the first 1.4 s of the dictation in exact zeros.
    @Test("an open lid lets either kind of Bluetooth default use the built-in mic",
          arguments: [InputRouting.Transport.bluetooth, .bluetoothLE])
    func replacesBluetoothDefault(_ transport: InputRouting.Transport) {
        let device = InputRouting.Device(id: headset.id, name: headset.name, transport: transport)
        let choice = InputRouting.choose(defaultInput: device, inputs: [device, builtIn], lidClosed: false)
        #expect(choice == .useBuiltIn(builtIn, replacingBluetooth: device),
                "expected the built-in mic for \(transport), got \(choice)")
    }

    @Test("a closed lid keeps the default because the built-in mic is disconnected")
    func lidClosed() {
        let choice = InputRouting.choose(defaultInput: headset, inputs: [headset, builtIn], lidClosed: true)
        #expect(choice == .keepDefault(.lidClosed), "expected the closed-lid fallback, got \(choice)")
    }

    @Test("an unreadable lid state keeps the default")
    func lidUnreadable() {
        let choice = InputRouting.choose(defaultInput: headset, inputs: [headset, builtIn], lidClosed: nil)
        #expect(choice == .keepDefault(.lidStateUnavailable), "expected the unreadable-lid fallback, got \(choice)")
    }

    @Test("a Bluetooth default stays selected when there is no built-in mic")
    func noBuiltInInput() {
        let usb = InputRouting.Device(id: 3, name: "USB Microphone", transport: .usb)
        let choice = InputRouting.choose(defaultInput: headset, inputs: [headset, usb], lidClosed: false)
        #expect(choice == .keepDefault(.noBuiltInInput), "expected the Bluetooth default, got \(choice)")
    }

    @Test("a non-Bluetooth default stays selected",
          arguments: [InputRouting.Transport.usb, .builtIn, .virtual, .aggregate, .unknown])
    func keepsOtherDefaults(_ transport: InputRouting.Transport) {
        let device = transport == .builtIn
            ? builtIn
            : InputRouting.Device(id: 3, name: "Default Input", transport: transport)
        let choice = InputRouting.choose(defaultInput: device, inputs: [device, builtIn], lidClosed: false)
        #expect(choice == .keepDefault(.defaultIsNotBluetooth),
                "expected to keep the \(transport) default, got \(choice)")
    }

    @Test("an unreadable default keeps the engine's own device choice")
    func defaultUnreadable() {
        let choice = InputRouting.choose(defaultInput: nil, inputs: [builtIn], lidClosed: false)
        #expect(choice == .keepDefault(.defaultUnavailable), "expected the engine's default, got \(choice)")
    }

    @Test("a rejected switch leaves the default format available for recording and logs once",
          arguments: [-50, nil] as [OSStatus?])
    func continuesAfterSwitchFailure(_ status: OSStatus?) throws {
        let defaultFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        var attempted: [AudioDeviceID] = []
        var formatReads = 0
        var lines: [String] = []

        let format = InputRouting.prepare(defaultInput: headset, inputs: [headset, builtIn], lidClosed: false) { id in
            attempted.append(id)
            return status
        } readFormat: {
            #expect(attempted == [builtIn.id], "the switch must run before reading the format")
            formatReads += 1
            return defaultFormat
        } log: {
            lines.append($0)
        }

        #expect(format === defaultFormat, "recording should proceed with the default format after a failed switch")
        #expect(formatReads == 1, "expected one format read, got \(formatReads)")
        let failure = status.map { "OSStatus \($0)" } ?? "no input audio unit"
        let expected = "input: AirPods Pro (Bluetooth), 8000 Hz, 1 ch, "
            + "could not switch to built-in (\(failure)); using default"
        #expect(lines == [expected], "expected one fallback diagnostic, got \(lines)")
    }

    // Finder launches rely on the app's logger to record a rejected switch.
    @Test("the hook receives the bare line and stderr adds one prefix when the hook is absent")
    @MainActor
    func routesDiagnosticToHookOrStderr() async throws {
        let defaultFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let destination = URL(fileURLWithPath: "/unused.wav")
        let withHook = AudioRecorder(destination: destination)
        let withoutHook = AudioRecorder(destination: destination)
        let stderr = Pipe()
        let messages = DiagnosticMessages()
        withHook.onDiagnostic = { messages.lines.append($0) }

        _ = InputRouting.prepare(defaultInput: headset, inputs: [headset, builtIn], lidClosed: false) { _ in
            -50
        } readFormat: {
            defaultFormat
        } log: { line in
            withHook.reportDiagnostic(line, stderr: stderr.fileHandleForWriting)
            withoutHook.reportDiagnostic(line, stderr: stderr.fileHandleForWriting)
        }

        for _ in 0..<10_000 {
            if !messages.lines.isEmpty { break }
            await Task.yield()
        }
        try stderr.fileHandleForWriting.close()
        let stderrOutput = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let expected = "input: AirPods Pro (Bluetooth), 8000 Hz, 1 ch, "
            + "could not switch to built-in (OSStatus -50); using default"
        #expect(messages.lines == [expected], "expected the bare diagnostic on the hook, got \(messages.lines)")
        #expect(stderrOutput == "nevertype: \(expected)\n", "expected one prefixed line on stderr, got \(stderrOutput)")
    }

    @Test("a successful switch reads the new format and logs why it switched")
    func readsSwitchedFormat() throws {
        let builtInFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var selected: AudioDeviceID?
        var lines: [String] = []

        let format = InputRouting.prepare(defaultInput: headset, inputs: [headset, builtIn], lidClosed: false) { id in
            selected = id
            return 0
        } readFormat: {
            #expect(selected == builtIn.id, "expected the built-in mic to be selected before reading its format")
            return builtInFormat
        } log: {
            lines.append($0)
        }

        #expect(format === builtInFormat, "recording should receive the new format")
        let expected = "input: MacBook Microphone (Built-in), 48000 Hz, 2 ch, "
            + "default AirPods Pro is Bluetooth; using built-in"
        #expect(lines == [expected], "expected one diagnostic with the selected route, got \(lines)")
    }

    @Test("keeping the default leaves the audio unit alone and logs its format")
    func recordsWithDefault() throws {
        let defaultFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        var attempted: [AudioDeviceID] = []
        var lines: [String] = []

        let format = InputRouting.prepare(defaultInput: builtIn, inputs: [builtIn], lidClosed: false) { id in
            attempted.append(id)
            return 0
        } readFormat: {
            defaultFormat
        } log: {
            lines.append($0)
        }

        #expect(attempted.isEmpty, "expected the default to stay selected, got attempts for \(attempted)")
        #expect(format === defaultFormat, "recording should receive the default format")
        #expect(lines == ["input: MacBook Microphone (Built-in), 44100 Hz, 1 ch"],
                "expected one diagnostic for the default input, got \(lines)")
    }
}
