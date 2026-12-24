import Foundation
import CoreAudio

// By default this only reads the HAL. With --installed it switches the real AUX2/B3
// devices (never the four permanent ones), checks what only a running coreaudiod can
// answer, and puts the previous state back.
@main struct VirtualDevicePublisherTests {
    typealias Publisher = VirtualDevicePublisher

    static func main() throws {
        for device in Publisher.Device.allCases {
            precondition(device.uid == "Audiomeeter\(device.rawValue.uppercased())_UID" && device.name == "Audiomeeter \(device.rawValue.uppercased())")
            if !Publisher.installed(device) {
                precondition(!Publisher.isPublished(device) && Publisher.deviceID(device) == nil)
                do { try Publisher.setPublished(device, true); preconditionFailure("Publishing without a driver must throw") }
                catch let error as AudioConfigurationError { precondition(error.errorDescription?.contains(device.name) == true) }
            }
        }
        print("Virtual device publisher passed: \(Publisher.Device.allCases.map { "\($0.name) \(Publisher.installed($0) ? "installed" : "not installed")" }.joined(separator: ", "))")
        guard CommandLine.arguments.contains("--installed") else { return }
        for device in Publisher.Device.allCases { try exercise(device) }
    }

    static func exercise(_ device: Publisher.Device) throws {
        precondition(Publisher.installed(device), "Install the drivers first: \(device.name)")
        let before = Publisher.isPublished(device), defaults = defaultDevices()
        defer { try? Publisher.setPublished(device, before) }

        try Publisher.setPublished(device, false)
        wait("\(device.name) is hidden") { Publisher.deviceID(device) == nil && !listed(device) }
        precondition(!Publisher.isPublished(device))
        var started = Date()
        try Publisher.setPublished(device, true)
        print(String(format: "%@: switch returned in %.1f ms", device.name, Date().timeIntervalSince(started) * 1000))
        wait("\(device.name) appears") { Publisher.deviceID(device) != nil && listed(device) }
        print(String(format: "%@: listed after %.0f ms", device.name, Date().timeIntervalSince(started) * 1000))
        precondition(Publisher.isPublished(device))
        Thread.sleep(forTimeInterval: 1) // macOS picks a default device after the arrival
        let after = defaultDevices()
        print(after == defaults ? "Default devices unchanged" : "NOTE: macOS changed the default devices from \(defaults) to \(after)")

        // Hide it while this process has IO running, then bring it back and run IO again.
        var io = try IO(Publisher.deviceID(device)!)
        wait("IO runs") { io.cycles > 10 }
        started = Date()
        try Publisher.setPublished(device, false)
        wait("the device leaves while IO is running") { Publisher.deviceID(device) == nil }
        print(String(format: "%@: removed under running IO after %.0f ms", device.name, Date().timeIntervalSince(started) * 1000))
        wait("IO has stopped") { let count = io.cycles; Thread.sleep(forTimeInterval: 0.2); return io.cycles == count }
        io.stop()
        try Publisher.setPublished(device, true)
        wait("\(device.name) returns") { Publisher.deviceID(device) != nil }
        io = try IO(Publisher.deviceID(device)!)
        wait("IO runs after publishing again") { io.cycles > 100 }
        io.stop()
        print("\(device.name): passed on the running coreaudiod")
    }

    static func wait(_ what: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            precondition(Date() < deadline, "Timed out waiting until \(what)")
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func listed(_ device: Publisher.Device) -> Bool {
        var devices = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else { return false }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &devices, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { uid($0) == device.uid }
    }

    static func uid(_ id: AudioDeviceID) -> String {
        var property = address(kAudioDevicePropertyDeviceUID), raw: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: raw))
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &raw) == noErr else { return "" }
        return raw?.takeRetainedValue() as String? ?? ""
    }

    static func defaultDevices() -> [String] {
        [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice].map {
            var property = address($0), id: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
            _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &id)
            return uid(id)
        }
    }

    /// Silent output, counting cycles. Reading input would need microphone permission.
    final class IO {
        private let device: AudioDeviceID
        private var proc: AudioDeviceIOProcID?
        private let count = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        var cycles: Int { count.pointee }

        init(_ device: AudioDeviceID) throws {
            self.device = device
            count.initialize(to: 0)
            let status = AudioDeviceCreateIOProcID(device, { _, _, _, _, output, _, context in
                for buffer in UnsafeMutableAudioBufferListPointer(output) { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
                context!.assumingMemoryBound(to: Int.self).pointee += 1
                return noErr
            }, count, &proc)
            let started = status == noErr ? AudioDeviceStart(device, proc) : status
            guard started == noErr else { throw AudioConfigurationError.message("IO start failed: \(started)") }
        }
        func stop() { if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }; proc = nil }
    }
}
