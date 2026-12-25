import Foundation

/// Channels whose device the user took away. At launch the app fills in devices nobody has
/// chosen yet; without this note, "none" would look the same as "not chosen yet" and come back
/// as the speakers or the microphone with every start.
struct DeviceChoices: Codable, Equatable {
    /// `InsertTarget.id` of each channel.
    private(set) var cleared: Set<Int> = []
    /// Every assignment passes here: by the user, or automatic with a device.
    mutating func record(_ target: InsertTarget, device uid: String?) {
        if uid == nil { cleared.insert(target.id) } else { cleared.remove(target.id) }
    }
    func assignsAutomatically(_ target: InsertTarget, current uid: String?) -> Bool { uid == nil && !cleared.contains(target.id) }
}
