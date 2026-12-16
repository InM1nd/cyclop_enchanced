import CoreAudio
import Foundation

/// Silences this Mac's speakers while its sound plays on the PC, so nothing
/// is heard twice, and puts them back exactly as they were.
///
/// Muting the output device does not touch what ScreenCaptureKit captures:
/// it taps the mix before it reaches the device. Only the channels that were
/// not muted already are muted — and only those are unmuted afterwards, on
/// the device that was muted, even if the default output changed meanwhile.
/// Both calls are idempotent. Main thread only.
final class DeskBeamAudioMute {
    private var saved: (device: AudioObjectID, elements: [AudioObjectPropertyElement])?

    func mute() {
        guard saved == nil, let device = Self.defaultOutputDevice() else { return }
        // The master element, or the two stereo channels on devices without one.
        let master = kAudioObjectPropertyElementMain
        let elements = Self.canMute(device, master) ? [master] : [1, 2].filter { Self.canMute(device, $0) }
        let unmuted = elements.filter { Self.isMuted(device, $0) == false }
        for element in unmuted { Self.setMuted(device, element, true) }
        saved = (device, unmuted)
    }

    func restore() {
        guard let saved else { return }
        self.saved = nil
        for element in saved.elements { Self.setMuted(saved.device, element, false) }
    }

    // MARK: - CoreAudio

    private static func address(_ selector: AudioObjectPropertySelector, _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func canMute(_ device: AudioObjectID, _ element: AudioObjectPropertyElement) -> Bool {
        var address = address(kAudioDevicePropertyMute, element)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private static func isMuted(_ device: AudioObjectID, _ element: AudioObjectPropertyElement) -> Bool? {
        var address = address(kAudioDevicePropertyMute, element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    private static func setMuted(_ device: AudioObjectID, _ element: AudioObjectPropertyElement, _ muted: Bool) {
        var address = address(kAudioDevicePropertyMute, element)
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        if status != noErr { NSLog("Cyclop: DeskBeam could not \(muted ? "mute" : "unmute") the Mac's output (\(status))") }
    }
}
