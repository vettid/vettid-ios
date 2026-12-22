import Foundation

/// Which APNs environment this build's device token is for (PUSH-GATEWAY §5, the registration's `environment`): `sandbox` for a
/// build signed with a development profile (Xcode), `production` for TestFlight and the App Store. The app reads it from the
/// `aps-environment` entitlement of its embedded provisioning profile; a build without one (TestFlight, the App Store) is
/// `production`, and so is one whose profile cannot be read. (Chosen; not in the spec. A simulator build has no profile and gets
/// sandbox tokens, so it says `sandbox`.) The profile is never logged or kept.
public enum PushEnvironment {
    /// The environment of this running app.
    public static func current(bundle: Bundle = .main) -> String {
        #if targetEnvironment(simulator)
        return "sandbox"
        #else
        let data = bundle.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }
        return of(profile: data)
        #endif
    }

    /// The environment for the bytes of an `embedded.mobileprovision` (nil: the app has none). The file is a CMS envelope
    /// around an XML property list, so the list is cut out from its `<?xml` to its `</plist>`.
    public static func of(profile: Data?) -> String {
        guard let profile, let value = apsEnvironment(profile) else { return "production" }
        return value == "development" ? "sandbox" : "production"
    }

    static func apsEnvironment(_ profile: Data) -> String? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex) else { return nil }
        let plist = profile.subdata(in: start.lowerBound..<end.upperBound)
        guard let root = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any] else { return nil }
        return entitlements["aps-environment"] as? String
    }
}
