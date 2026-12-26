// The AirPlay button: where the Mac plays its sound, and quick ways to the Mac's own AirPlay settings.

import SwiftUI
import Combine
import CoreAudio

/// The speakers, headphones and AirPlay devices the Mac can play through. Main thread only.
final class SoundOutputs: ObservableObject {
    static let shared = SoundOutputs()

    struct Output: Identifiable, Equatable {
        let id: AudioObjectID
        let name: String
        let kind: String
    }

    @Published private(set) var list: [Output] = []
    @Published private(set) var current = AudioObjectID(0)
    /// True while the Mac's sound is going to an AirPlay speaker or TV.
    @Published private(set) var airPlayOn = false

    var currentName: String { list.first { $0.id == current }?.name ?? "" }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private init() {
        refresh()
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(Self.system, &address, DispatchQueue.main) { [weak self] _, _ in
                self?.refresh()
            }
        }
    }

    func refresh() {
        let found = Self.devices()
        let now = Self.defaultOutput()
        let wireless = Self.isAirPlay(now)
        if found != list { list = found }
        if now != current { current = now }
        if wireless != airPlayOn { airPlayOn = wireless }
    }

    /// Changes the output for the whole Mac, the same as choosing it in Control Centre. False if macOS refused.
    @discardableResult
    func choose(_ id: AudioObjectID) -> Bool {
        guard id != current else { return true }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = id
        let status = AudioObjectSetPropertyData(Self.system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &device)
        refresh()
        return status == noErr
    }

    /// macOS only lists an AirPlay speaker for apps once it has been picked in Sound settings.
    static func openSoundSettings() { open("x-apple.systempreferences:com.apple.Sound-Settings.extension") }
    /// Where the Mac's screen is sent to an AirPlay TV.
    static func openDisplaySettings() { open("x-apple.systempreferences:com.apple.Displays-Settings.extension") }

    private static func open(_ link: String) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    // MARK: Core Audio

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = Self.address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func defaultOutput() -> AudioObjectID {
        number(system, kAudioHardwarePropertyDefaultOutputDevice) ?? 0
    }

    private static func isAirPlay(_ id: AudioObjectID) -> Bool {
        id != 0 && number(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAirPlay
    }

    private static func devices() -> [Output] {
        var address = Self.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        ids = Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
        return ids.compactMap { id -> Output? in
            // only what the Mac itself would offer as an output
            guard number(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 1,
                  let title = deviceTitle(id) else { return nil }
            return Output(id: id, name: title, kind: kind(of: id))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func deviceTitle(_ id: AudioObjectID) -> String? {
        var address = Self.address(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func kind(of id: AudioObjectID) -> String {
        switch number(id, kAudioDevicePropertyTransportType) ?? 0 {
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        default: return ""
        }
    }
}

/// The AirPlay button on the player.
struct SoundOutputMenu: View {
    @ObservedObject private var outputs = SoundOutputs.shared
    /// Told what went wrong, to show in the player.
    let say: (String) -> Void

    var body: some View {
        Menu {
            Picker("Play sound through", selection: Binding(get: { outputs.current }, set: { id in
                if !outputs.choose(id) { say("The Mac couldn\u{2019}t switch to that output.") }
            })) {
                ForEach(outputs.list) { output in
                    Text(output.kind.isEmpty ? output.name : output.name + " \u{00B7} " + output.kind).tag(output.id)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Find AirPlay Speakers\u{2026}") { SoundOutputs.openSoundSettings() }
            Button("Show the Picture on a TV\u{2026}") { SoundOutputs.openDisplaySettings() }
        } label: {
            Image(systemName: "airplayaudio").foregroundStyle(outputs.airPlayOn ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(outputs.currentName.isEmpty ? "AirPlay and sound output" : "AirPlay and sound output: " + outputs.currentName)
        .accessibilityLabel("AirPlay and sound output")
        .onAppear { outputs.refresh() }
    }
}
