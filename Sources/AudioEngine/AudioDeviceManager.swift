import Foundation
import CoreAudio

/// Manages macOS CoreAudio device enumeration, properties, and plug & play listeners
public final class AudioDeviceManager {
    public static let shared = AudioDeviceManager()

    public private(set) var devices: [AudioDeviceInfo] = []
    public var onDevicesChanged: (([AudioDeviceInfo]) -> Void)?

    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var hardwareListenerBlock: AudioObjectPropertyListenerBlock?
    private var pendingRefresh: DispatchWorkItem?
    /// HAL listeners fire in bursts (a headphone plug changes the device list, the default
    /// device and several rates/buffers). Coalesce them into one enumeration and one
    /// engine reconcile instead of re-enumerating and restarting per notification.
    private static let refreshCoalescingDelay: TimeInterval = 0.15

    public init() {
        refreshDevices()
        setupPropertyListener()
    }

    deinit {
        removePropertyListener()
    }

    /// Called on the main queue by HAL listeners.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.pendingRefresh = nil; self?.refreshDevices() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.refreshCoalescingDelay, execute: work)
    }

    private var failedQueryRetries = 0
    private func scheduleFailedQueryRetry() {
        guard failedQueryRetries < 10 else { return }
        failedQueryRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.scheduleRefresh() }
    }

    public func refreshDevices() {
        pendingRefresh?.cancel(); pendingRefresh = nil
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        )
        // A failed query (the HAL is busy right after wake or a coreaudiod restart) is not
        // "no devices": publishing an empty list would unassign every strip and bus. Keep
        // the last list and try again shortly.
        guard status == noErr, dataSize > 0 else { scheduleFailedQueryRetry(); return }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = [AudioObjectID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard status == noErr else { scheduleFailedQueryRetry(); return }
        failedQueryRetries = 0

        let defaultInputID = getDefaultDevice(isInput: true)
        let defaultOutputID = getDefaultDevice(isInput: false)

        var newDevices: [AudioDeviceInfo] = []
        for id in deviceIDs {
            guard let info = queryDeviceInfo(id: id, defaultIn: defaultInputID, defaultOut: defaultOutputID) else {
                continue
            }
            newDevices.append(info)
        }

        self.devices = newDevices
        updateDeviceListeners()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onDevicesChanged?(self.devices)
        }
    }

    public func getInputDevices() -> [AudioDeviceInfo] {
        return devices.filter { $0.inChannels > 0 }
    }

    public func getOutputDevices() -> [AudioDeviceInfo] {
        return devices.filter { $0.outChannels > 0 }
    }

    public func findDevice(byUID uid: String) -> AudioDeviceInfo? {
        return devices.first { $0.uid == uid }
    }

    public func findDevice(byID id: AudioObjectID) -> AudioDeviceInfo? {
        return devices.first { $0.id == id }
    }

    public func getDeviceSampleRate(id: AudioObjectID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sampleRate: Float64 = 48000.0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &sampleRate)
        return status == noErr ? Double(sampleRate) : 48000.0
    }

    public func getDeviceBufferSize(id: AudioObjectID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 256
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &frames)
        return status == noErr ? frames : 256
    }

    // MARK: macOS default output and device volume

    public func defaultOutputDeviceID() -> AudioObjectID { getDefaultDevice(isInput: false) }

    /// Same as choosing the output in Control Center / System Settings > Sound.
    public func setDefaultOutputDevice(id: AudioObjectID) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = id
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value)
        guard status == noErr else { throw AudioConfigurationError.message(L10n.text("出力先を変更できませんでした (OSStatus {0})。", [String(status)])) }
    }

    /// The device's own output volume (the macOS volume slider for that device). It is applied
    /// by the device/driver to everything played through it, Audiomeeter's buses included.
    /// Elements: the main control when present, otherwise the preferred stereo channels.
    private func volumeElements(id: AudioObjectID, selector: AudioObjectPropertySelector) -> [UInt32] {
        func settable(_ element: UInt32) -> Bool {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            var flag: DarwinBoolean = false
            return AudioObjectHasProperty(id, &address) && AudioObjectIsPropertySettable(id, &address, &flag) == noErr && flag.boolValue
        }
        if settable(kAudioObjectPropertyElementMain) { return [kAudioObjectPropertyElementMain] }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelsForStereo, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var stereo: [UInt32] = [1, 2], size = UInt32(MemoryLayout<UInt32>.size * 2)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stereo)
        return Array(Set(stereo)).sorted().filter(settable)
    }
    /// 0...1, or nil when the device has no software volume control (common for audio interfaces).
    public func outputVolume(id: AudioObjectID) -> Float? {
        let elements = volumeElements(id: id, selector: kAudioDevicePropertyVolumeScalar)
        guard !elements.isEmpty else { return nil }
        let values: [Float] = elements.compactMap { element in
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            var value: Float32 = 0, size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
        }
        return values.isEmpty ? nil : values.reduce(0, +) / Float(values.count)
    }
    @discardableResult
    public func setOutputVolume(id: AudioObjectID, _ volume: Float) -> Bool {
        var value = Float32(min(1, max(0, volume.isFinite ? volume : 0)))
        var ok = false
        for element in volumeElements(id: id, selector: kAudioDevicePropertyVolumeScalar) {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            ok = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr || ok
        }
        return ok
    }
    public func outputMuted(id: AudioObjectID) -> Bool? {
        guard let element = volumeElements(id: id, selector: kAudioDevicePropertyMute).first else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        var value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }
    public func setOutputMuted(id: AudioObjectID, _ muted: Bool) {
        var value: UInt32 = muted ? 1 : 0
        for element in volumeElements(id: id, selector: kAudioDevicePropertyMute) {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        }
    }

    /// What the driver and the converters add on one side of a device, in frames:
    /// device latency, safety offset and the latency of the first stream. The IO buffer is not included.
    public func hardwareLatency(id: AudioObjectID, output: Bool) -> Int {
        let scope = output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
        func value(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Int {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? Int(value) : 0
        }
        var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var stream: AudioObjectID = 0, size = UInt32(MemoryLayout<AudioObjectID>.size) // The first stream is enough.
        let hasStream = AudioObjectGetPropertyData(id, &streams, 0, nil, &size, &stream) == noErr && size > 0
        return value(id, kAudioDevicePropertyLatency, scope) + value(id, kAudioDevicePropertySafetyOffset, scope)
            + (hasStream ? value(stream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) : 0)
    }

    /// Output-side latency in frames, one IO buffer included.
    public func deviceLatency(id: AudioObjectID) -> Int { hardwareLatency(id: id, output: true) + Int(getDeviceBufferSize(id: id)) }

    /// IO buffer sizes the device accepts, within what the engine handles.
    public func bufferSizeRange(id: AudioObjectID) -> ClosedRange<UInt32> {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSizeRange, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var range = AudioValueRange(), size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &range) == noErr, range.mMinimum.isFinite, range.mMaximum.isFinite else { return 16...4096 }
        let low = UInt32(min(4096, max(16, range.mMinimum.rounded(.up)))), high = UInt32(min(4096, max(16, range.mMaximum.rounded(.down))))
        return low...max(low, high)
    }

    /// Sets the IO buffer this app uses with the device, or the nearest size it accepts.
    public func setDeviceBufferSize(id: AudioObjectID, frames: UInt32) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard frames >= 16, frames <= 4096 else { throw AudioConfigurationError.message(L10n.text("バッファサイズは16〜4096サンプルで指定してください。")) }
        let range = bufferSizeRange(id: id)
        var newFrames = min(range.upperBound, max(range.lowerBound, frames))
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, size, &newFrames)
        guard status == noErr else { throw AudioConfigurationError.message(L10n.text("デバイスがバッファサイズを受け付けませんでした (OSStatus {0})。", [String(status)])) }
    }

    public func setDeviceSampleRate(id: AudioObjectID, rate: Double) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = rate
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &value)
        guard status == noErr else { throw AudioConfigurationError.message("Device rejected sample rate (OSStatus \(status)).") }
    }

    private func getDefaultDevice(isInput: Bool) -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return deviceID
    }

    private func queryDeviceInfo(id: AudioObjectID, defaultIn: AudioObjectID, defaultOut: AudioObjectID) -> AudioDeviceInfo? {
        // Query Name
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameCF: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        let nameStatus = AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &nameCF)
        guard nameStatus == noErr, let cf = nameCF else {
            return nil
        }
        let name = cf.takeRetainedValue() as String

        // Query UID
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidCF: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        var uid = "\(id)"
        if AudioObjectGetPropertyData(id, &uidAddress, 0, nil, &uidSize, &uidCF) == noErr, let ucf = uidCF {
            uid = ucf.takeRetainedValue() as String
        }

        // Query Input Channels
        var inChannels = 0
        var inScope = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var inSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &inScope, 0, nil, &inSize) == noErr && inSize > 0 {
            inChannels = Self.channelCount(id, &inScope, size: inSize)
        }

        // Query Output Channels
        var outChannels = 0
        var outScope = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var outSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &outScope, 0, nil, &outSize) == noErr && outSize > 0 {
            outChannels = Self.channelCount(id, &outScope, size: outSize)
        }

        let sampleRate = getDeviceSampleRate(id: id)

        return AudioDeviceInfo(
            id: id,
            name: name,
            uid: uid,
            inChannels: inChannels,
            outChannels: outChannels,
            sampleRate: sampleRate,
            isDefaultInput: id == defaultIn,
            isDefaultOutput: id == defaultOut
        )
    }

    /// Channels in a stream configuration of `size` bytes. The buffer is `size` bytes:
    /// allocating `size` AudioBufferLists (24 bytes each) over-allocated 24-fold.
    private static func channelCount(_ id: AudioObjectID, _ address: inout AudioObjectPropertyAddress, size: UInt32) -> Int {
        var size = size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(Int(size), MemoryLayout<AudioBufferList>.size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let bufferList = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, bufferList) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(bufferList).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func updateDeviceListeners() {
        for (id, address, block) in deviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
        }
        deviceListeners.removeAll()
        for device in devices {
            for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyBufferFrameSize] {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRefresh() }
                if AudioObjectAddPropertyListenerBlock(device.id, &address, .main, block) == noErr {
                    deviceListeners.append((device.id, address, block))
                }
            }
        }
    }

    private func setupPropertyListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        hardwareListenerBlock = { [weak self] _, _ in
            self?.scheduleRefresh()
        }

        if let block = hardwareListenerBlock {
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                block
            )
        }
    }

    private func removePropertyListener() {
        for (id, address, block) in deviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
        }
        deviceListeners.removeAll()
        if let block = hardwareListenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                block
            )
            hardwareListenerBlock = nil
        }
    }
}

public enum AudioConfigurationError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}
