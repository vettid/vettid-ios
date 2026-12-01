import Foundation
import Observation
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
    private let explain: @MainActor () async -> Bool

    /// [explain]: our own words before the system's prompt (``CameraExplainer``); false (Not now) leaves a voice call and asks nothing.
    /// It is shown only when the camera was never asked.
    package init(_ authorizer: any CameraAuthorizer, explain: @escaping @MainActor () async -> Bool = { true }) {
        self.authorizer = authorizer
        self.explain = explain
    }

    package func allowed() async -> Bool {
        switch authorizer.status {
        case .granted: return true
        case .undetermined:
            // A question that was cancelled (the call is over) asks nothing of the system, whatever the member tapped.
            guard await explain(), !Task.isCancelled else { return false }
            return await authorizer.request()
        case .denied: return false
        }
    }
}

/// The screen before the system's camera prompt (ANDROID-PLAN §4 "Video in calls (C4)": the rationale of 0.1.42), as the microphone
/// gate has its own: ``asking`` while it is up; **Allow** goes on to the system's prompt, **Not now** (or anything that closes it)
/// leaves a voice call.
@MainActor
@Observable
package final class CameraExplainer {
    package private(set) var asking = false
    @ObservationIgnored private var waiting: CheckedContinuation<Bool, Never>?

    package init() {}

    /// Shows the screen and waits for the member's answer.
    /// Cancelling the task that asks ends it as **Not now**: the screen goes with the call or the question.
    package func explain() async -> Bool {
        finish(false)
        guard !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                waiting = c
                asking = true
            }
        } onCancel: {
            Task { @MainActor in self.notNow() }
        }
    }

    package func allow() { finish(true) }
    package func notNow() { finish(false) }

    private func finish(_ allowed: Bool) {
        asking = false
        let w = waiting
        waiting = nil
        w?.resume(returning: allowed)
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
