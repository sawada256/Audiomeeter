import AppKit

/// The third virtual pair (strip AUX2, bus B3). Its two macOS devices exist only while the
/// expanded layout is on; the channels themselves work with any device, so the layout is
/// usable without the expansion drivers too.
extension AppState {
    enum ExpansionState: Equatable { case missingDriver, off, starting, ready }

    /// Asks the HAL; call it from event handlers and polls, not from a view body.
    func refreshExpansionState() {
        let next = VirtualDevicePublisher.Device.allCases.reduce(into: [VirtualDevicePublisher.Device: ExpansionState]()) { result, device in
            result[device] = !VirtualDevicePublisher.installed(device) ? .missingDriver : !VirtualDevicePublisher.isPublished(device) ? .off
                : VirtualDevicePublisher.deviceID(device) == nil ? .starting : .ready
        }
        if expansionStates != next { expansionStates = next }
    }

    /// Shows or hides AUX2 / B3 in macOS to match the layout. Returns whether a device that
    /// has yet to appear was requested.
    @discardableResult func publishExpansionDevices() -> Bool {
        guard !isUIPreview else { return false }
        let wanted = virtualChannelCount > 2
        var requested = false
        for device in VirtualDevicePublisher.Device.allCases where VirtualDevicePublisher.installed(device) && VirtualDevicePublisher.isPublished(device) != wanted {
            do { try VirtualDevicePublisher.setPublished(device, wanted); requested = requested || wanted }
            catch { audioError = error.localizedDescription }
        }
        if requested { expansionDevicesPending = true } else if !wanted { expansionDevicesPending = false }
        refreshExpansionState()
        return requested
    }

    func setVirtualChannels(_ count: Int) { applyLayout(ChannelLayout(hardwareInputs: hardwareInputCount, physicalBuses: physicalBusCount, virtualChannels: count)) }
    func applyLayout(_ next: ChannelLayout) {
        guard !isStartingAudio, next != layout else { return }
        let grows = next.strips.count + next.buses.count > layout.strips.count + layout.buses.count
        // Releases the audio of channels that go away before their devices are withdrawn.
        setLayout(hardwareInputs: next.hardwareInputs, physicalBuses: next.physicalBuses, virtualChannels: next.virtualChannels)
        if publishExpansionDevices() {
            // macOS lists the devices a moment later; refreshDevices then connects them.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, self.expansionDevicesPending else { return }
                self.expansionDevicesPending = false; self.refreshExpansionState()
                self.audioError = L10n.text("AUX2 / B3のデバイスがmacOSに現れませんでした。Macを再起動してからもう一度お試しください。")
            }
        }
        if grows { widenWindow() }
    }

    /// Called whenever the device list changed.
    func connectExpansionDevices() {
        guard expansionDevicesPending, !isStartingAudio, virtualChannelCount > 2 else { return }
        let input = inputDevices.first { DedicatedDevice.aux2.contains($0.uid) }, output = outputDevices.first { DedicatedDevice.b3.contains($0.uid) }
        let expected = VirtualDevicePublisher.Device.allCases.filter { VirtualDevicePublisher.isPublished($0) }
        guard !expected.contains(.aux2) || input != nil, !expected.contains(.b3) || output != nil else { return }
        expansionDevicesPending = false
        if let input, assignsAutomatically(.strip(.virtualAUX2)) || strips[.virtualAUX2]?.deviceUID == input.uid { setStripDevice(strip: .virtualAUX2, device: input) }
        if let output, assignsAutomatically(.bus(.B3)) || buses[.B3]?.deviceUID == output.uid { setBusDevice(bus: .B3, device: output) }
        refreshExpansionState()
    }

    /// Makes room for new channels, as far as the screen allows.
    private func widenWindow() {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.resizable) && $0.frame.width >= 1000 }), !window.styleMask.contains(.fullScreen), let screen = window.screen?.visibleFrame else { return }
        let needed = MixerLayout.minimumWidth(strips: layout.strips.count, buses: layout.buses.count, compact: false)
        guard window.frame.width < needed else { return }
        var frame = window.frame
        frame.size.width = min(screen.width, needed)
        frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        window.setFrame(frame, display: true, animate: true)
    }
}
