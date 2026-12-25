// "None", chosen by the user, survives a restart; a channel nobody has set yet still gets a device.
import Foundation

@main struct DeviceChoicesTests {
    static func main() throws {
        var choices = DeviceChoices()
        for target in InsertTarget.all {
            precondition(choices.assignsAutomatically(target, current: nil), "\(target): the first start fills it in")
            precondition(!choices.assignsAutomatically(target, current: "device"), "\(target): a chosen device stays")
        }
        choices.record(.bus(.A1), device: "BuiltInSpeakerDevice")
        choices.record(.bus(.A1), device: nil); choices.record(.strip(.hardware1), device: nil)
        // As after a restart.
        choices = try JSONDecoder().decode(DeviceChoices.self, from: JSONEncoder().encode(choices))
        precondition(!choices.assignsAutomatically(.bus(.A1), current: nil) && !choices.assignsAutomatically(.strip(.hardware1), current: nil))
        for target in InsertTarget.all where target != .bus(.A1) && target != .strip(.hardware1) {
            precondition(choices.assignsAutomatically(target, current: nil), "\(target): not affected by the others")
        }
        // Choosing a device again ends it.
        choices.record(.bus(.A1), device: "other")
        precondition(choices.assignsAutomatically(.bus(.A1), current: nil) && choices.cleared == [InsertTarget.strip(.hardware1).id])
        print("Device choices passed: a removed device stays removed, unset channels are filled in")
    }
}
