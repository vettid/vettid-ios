import Foundation
import Testing

/// The camera's usage text (the owner's interim sentence: scan QR codes, photos, video calls) is the same in the app targets that
/// carry the camera: read from the project's definition (every target) and from the built app's Info.plist (the one hosting the tests).
struct CameraUsageDescriptionTests {
    static let sentence = "VettID uses the camera to scan QR codes, such as your setup code or an invitation, to take photos you send, "
        + "and for video calls. Nothing is recorded, and a photo stays in memory until you send it."

    /// The repository's files are reached through `#filePath`: that works on the simulator and on the Mac, not on a phone.
    @Test func everyAppTargetCarriesTheOwnersSentence() throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("project.yml")
        let text = try String(contentsOf: project, encoding: .utf8)
        let quotes = CharacterSet(charactersIn: "\"").union(.whitespaces)
        let values = text.split(separator: "\n").filter { $0.contains("INFOPLIST_KEY_NSCameraUsageDescription:") }
            .map { $0.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: quotes) }
        #expect(values.count == 2, "both app targets")
        #expect(values.allSatisfy { $0 == Self.sentence })
    }

    @Test func theBuiltAppSaysIt() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String == Self.sentence)
    }
}
