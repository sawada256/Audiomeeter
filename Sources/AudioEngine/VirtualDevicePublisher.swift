import Foundation
import CoreAudio

/// Shows and hides the expansion devices (Audiomeeter AUX2 / B3) in macOS.
///
/// Their drivers are installed once with the others but publish no device until told to.
/// The switch is a property of the HAL plug-in object, so it needs no admin rights and no
/// restart of coreaudiod. The driver stores it: a published device stays when the app
/// quits, and comes back after a reboot, so other apps can keep it selected. The stored
/// state is per Mac while app settings are per user, so apply the setting at every launch.
///
/// Stateless; every call is one or two short HAL queries and may be made from any thread.
/// Nothing here waits for macOS to add or remove the device, see `setPublished`.
enum VirtualDevicePublisher {
    enum Device: String, CaseIterable, Sendable {
        case aux2, b3
        var name: String { self == .aux2 ? "Audiomeeter AUX2" : "Audiomeeter B3" }
        var uid: String { self == .aux2 ? "AudiomeeterAUX2_UID" : "AudiomeeterB3_UID" }
        var driverBundleID: String { "local.audiomeeter.driver." + rawValue }
    }

    /// Whether the driver is loaded by coreaudiod and has the switch. False for a bundle
    /// that was copied into place without the coreaudiod restart its installer performs.
    static func installed(_ device: Device) -> Bool { plugIn(device) != nil }

    /// What the driver has been told. False when it is not installed.
    static func isPublished(_ device: Device) -> Bool {
        guard let plugIn = plugIn(device) else { return false }
        var address = publishedAddress
        var raw: Unmanaged<CFTypeRef>?
        var size = UInt32(MemoryLayout.size(ofValue: raw))
        guard AudioObjectGetPropertyData(plugIn, &address, 0, nil, &size, &raw) == noErr, let value = raw?.takeRetainedValue() else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }

    /// Setting the current state again does nothing. On return the driver has switched, but
    /// macOS adds or removes the device a moment later: wait for the device list to change
    /// (`AudioDeviceManager.onDevicesChanged`) before using it. Stop the app's own IO on a
    /// device before hiding it.
    static func setPublished(_ device: Device, _ published: Bool) throws {
        guard let plugIn = plugIn(device) else {
            throw AudioConfigurationError.message(L10n.text("{0}のドライバが見つかりません。最新のドライバをインストールしてください。", [device.name]))
        }
        var address = publishedAddress
        var value = Unmanaged.passUnretained(published ? kCFBooleanTrue! : kCFBooleanFalse!).toOpaque()
        let status = AudioObjectSetPropertyData(plugIn, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value)
        guard status == noErr else {
            let key = published ? "{0}を表示できませんでした (OSStatus {1})。" : "{0}を非表示にできませんでした (OSStatus {1})。"
            throw AudioConfigurationError.message(L10n.text(key, [device.name, String(status)]))
        }
    }

    /// The device as macOS currently lists it; nil while hidden or not yet added.
    static func deviceID(_ device: Device) -> AudioDeviceID? {
        translate(kAudioHardwarePropertyTranslateUIDToDevice, device.uid)
    }

    /// VM_PUBLISHED in Drivers/BlackHoleCore.c ('vmpb').
    private static let publishedAddress = AudioObjectPropertyAddress(mSelector: 0x766d7062, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    private static func plugIn(_ device: Device) -> AudioObjectID? {
        guard let id = translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, device.driverBundleID) else { return nil }
        var address = publishedAddress
        return AudioObjectHasProperty(id, &address) ? id : nil
    }

    private static func translate(_ selector: AudioObjectPropertySelector, _ identifier: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let string = identifier as CFString
        var qualifier = Unmanaged.passUnretained(string).toOpaque()
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: result))
        let status = withExtendedLifetime(string) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout.size(ofValue: qualifier)), &qualifier, &size, &result)
        }
        return status == noErr && result != kAudioObjectUnknown ? result : nil
    }
}
