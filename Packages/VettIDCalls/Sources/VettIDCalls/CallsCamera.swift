import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

// The camera permission of video in calls (IOS-PLAN §4 "Calls" (C4), difference 1; ANDROID-PLAN §4 "Video in calls (C4)"): asked by
// `AVCaptureDevice.requestAccess(for: .video)` only when video is first used in a call (**Video call**, **Video**, **Answer with
// video**, **Turn on video**), never at install, at the first voice call or when a voice call is answered. A refusal ("denied" or
// "restricted") leaves a voice call. The profile photo's and the QR scanner's camera screens have their own texts and their own
// asking (VettIDUI `CameraAccess`): the two are separate.

public enum CameraStatus: Equatable, Sendable {
    /// Never asked: the system's prompt may be shown.
    case undetermined
    case granted
    /// Refused or restricted: iOS asks no more.
    case denied
}

/// The system's camera authorization, as a protocol so that the logic can be tested.
@MainActor
package protocol CameraAuthorizer: AnyObject {
    var status: CameraStatus { get }
    /// The system's prompt (only when ``status`` is ``CameraStatus/undetermined``); true if the member allowed it.
    func request() async -> Bool
}

/// Whether the camera may be used now: granted at once, asked once if never asked, refused otherwise. This is what the call machine
/// asks through ``CallsParts/cameraAllowed``; it asks only when the member has chosen video.
@MainActor
package struct CameraPermission {
    private let authorizer: any CameraAuthorizer

    package init(_ authorizer: any CameraAuthorizer) { self.authorizer = authorizer }

    package func allowed() async -> Bool {
        switch authorizer.status {
        case .granted: true
        case .undetermined: await authorizer.request()
        case .denied: false
        }
    }
}

#if canImport(AVFoundation)
/// ``CameraAuthorizer`` on `AVCaptureDevice`.
@MainActor
package final class SystemCameraAuthorizer: CameraAuthorizer {
    package init() {}

    package var status: CameraStatus {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .notDetermined: .undetermined
        default: .denied
        }
    }

    package func request() async -> Bool { await AVCaptureDevice.requestAccess(for: .video) }
}
#endif
