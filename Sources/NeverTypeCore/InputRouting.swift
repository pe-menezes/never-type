import AVFoundation
import CoreAudio
import IOKit

/// Keeps the headset in A2DP when the Mac's own microphone can take the dictation.
public enum InputRouting {
    /// The HAL transport identifies Bluetooth even when the device has been renamed.
    public enum Transport: Equatable, Sendable {
        case builtIn, bluetooth, bluetoothLE, usb, virtual, aggregate, unknown
        case other(String)

        fileprivate init(coreAudioValue: UInt32) {
            switch coreAudioValue {
            case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
            case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
            case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
            case kAudioDeviceTransportTypeUSB: self = .usb
            case kAudioDeviceTransportTypeVirtual: self = .virtual
            case kAudioDeviceTransportTypeAggregate: self = .aggregate
            case kAudioDeviceTransportTypeUnknown: self = .unknown
            case kAudioDeviceTransportTypePCI: self = .other("PCI")
            case kAudioDeviceTransportTypeFireWire: self = .other("FireWire")
            case kAudioDeviceTransportTypeHDMI: self = .other("HDMI")
            case kAudioDeviceTransportTypeDisplayPort: self = .other("DisplayPort")
            case kAudioDeviceTransportTypeAirPlay: self = .other("AirPlay")
            case kAudioDeviceTransportTypeAVB: self = .other("AVB")
            case kAudioDeviceTransportTypeThunderbolt: self = .other("Thunderbolt")
            default: self = .other(String(format: "0x%08X", coreAudioValue))
            }
        }

        fileprivate var logLabel: String {
            switch self {
            case .builtIn: return "Built-in"
            case .bluetooth: return "Bluetooth"
            case .bluetoothLE: return "Bluetooth LE"
            case .usb: return "USB"
            case .virtual: return "Virtual"
            case .aggregate: return "Aggregate"
            case .unknown: return "Unknown"
            case .other(let label): return label
            }
        }
    }

    /// The fields needed to select the route and identify it in the diagnostic.
    public struct Device: Equatable, Sendable {
        let id: AudioDeviceID
        let name: String
        let transport: Transport

        /// Allows the routing rule to be exercised without CoreAudio hardware.
        public init(id: AudioDeviceID, name: String, transport: Transport) {
            self.id = id
            self.name = name
            self.transport = transport
        }

        fileprivate var logName: String {
            name.components(separatedBy: .newlines).joined(separator: " ")
        }
    }

    /// Records why overriding the default would be unsafe or unnecessary.
    public enum KeepReason: Equatable, Sendable {
        case defaultUnavailable, defaultIsNotBluetooth, lidClosed, lidStateUnavailable, noBuiltInInput
    }

    /// A built-in route carries the Bluetooth default it replaces for the diagnostic.
    public enum Choice: Equatable, Sendable {
        case keepDefault(KeepReason)
        case useBuiltIn(Device, replacingBluetooth: Device)
    }

    /// Requires a known open lid because a closed MacBook disconnects its built-in mic.
    public static func choose(defaultInput: Device?, inputs: [Device], lidClosed: Bool?) -> Choice {
        guard let defaultInput else { return .keepDefault(.defaultUnavailable) }
        guard defaultInput.transport == .bluetooth || defaultInput.transport == .bluetoothLE else {
            return .keepDefault(.defaultIsNotBluetooth)
        }
        guard let lidClosed else { return .keepDefault(.lidStateUnavailable) }
        guard !lidClosed else { return .keepDefault(.lidClosed) }
        guard let builtIn = inputs.first(where: { $0.transport == .builtIn }) else {
            return .keepDefault(.noBuiltInInput)
        }
        return .useBuiltIn(builtIn, replacingBluetooth: defaultInput)
    }

    // The format belongs to the route the engine will actually use, including
    // when the audio unit refuses a switch. The recorder always receives it.
    static func prepare(defaultInput: Device?, inputs: [Device], lidClosed: Bool?,
                        setDevice: (AudioDeviceID) -> OSStatus?, readFormat: () -> AVAudioFormat,
                        log: (String) -> Void) -> AVAudioFormat {
        var active = defaultInput
        var detail = ""
        if case .useBuiltIn(let builtIn, let bluetooth) = choose(defaultInput: defaultInput,
                                                                inputs: inputs, lidClosed: lidClosed) {
            switch setDevice(builtIn.id) {
            case .some(noErr):
                active = builtIn
                detail = ", default \(bluetooth.logName) is Bluetooth; using built-in"
            case .some(let status):
                detail = ", could not switch to built-in (OSStatus \(status)); using default"
            case .none:
                detail = ", could not switch to built-in (no input audio unit); using default"
            }
        }

        let format = readFormat()
        let name = active?.logName ?? "Unknown input"
        let transport = (active?.transport ?? .unknown).logLabel
        let rate = String(format: "%g", format.sampleRate)
        log("nevertype: input: \(name) (\(transport)), \(rate) Hz, \(format.channelCount) ch\(detail)")
        return format
    }

    static func defaultInput() -> Device? {
        guard let id = readUInt32(kAudioHardwarePropertyDefaultInputDevice,
                                  on: AudioObjectID(kAudioObjectSystemObject)),
              id != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return device(id)
    }

    static func inputDevices() -> [Device] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyDevices)
        let idSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size >= idSize, size.isMultiple(of: idSize) else { return [] }
        var ids = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: Int(size / idSize))
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size / idSize)).filter(hasInputStreams).map(device)
    }

    static func lidClosed() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { _ = IOObjectRelease(root) }
        guard let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue(),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }

    private static func device(_ id: AudioDeviceID) -> Device {
        let transport = readUInt32(kAudioDevicePropertyTransportType, on: id)
            ?? UInt32(kAudioDeviceTransportTypeUnknown)
        return Device(id: id, name: deviceName(id), transport: Transport(coreAudioValue: transport))
    }

    private static func deviceName(_ id: AudioDeviceID) -> String {
        var address = property(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: name))
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let name else { return "Unknown input" }
        return name.takeRetainedValue() as String
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = property(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func readUInt32(_ selector: AudioObjectPropertySelector, on id: AudioObjectID) -> UInt32? {
        var address = property(selector)
        var value: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              size == expectedSize else { return nil }
        return value
    }

    private static func property(_ selector: AudioObjectPropertySelector,
                                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
