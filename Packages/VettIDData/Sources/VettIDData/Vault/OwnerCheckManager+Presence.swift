import Foundation
import VettIDCrypto
import VettIDVault

extension OwnerCheckManager {
    /// (Release R, §11.14.5) `present_recorded` false starts the notice; true ends it; absent changes nothing.
    func presenceFromCheck(_ r: OwnerCheckPassed) {
        switch r.recovery?.presentRecorded {
        case false?:
            let deadline = Self.instant(r.deadline)
            // The interval is in real units; the vault divided it by its time scale for this deadline (§5.1): the scale
            // recorded with the deadline (as ``set(_:)`` records it).
            let scale = deadline != nil && deadline == ownerCheck?.deadline ? ownerCheck?.timeScale ?? scaleNow() : scaleNow()
            presenceCheckAt = if let deadline, let i = r.intervalSeconds {
                deadline.addingTimeInterval(-TimeScale.scaled(Double(i), by: scale))
            } else {
                nil
            }
            presenceUnrecorded = true
        case true?:
            presenceCheckAt = nil
            presenceUnrecorded = false
        case nil:
            break
        }
    }

    /// A `vault.status` whose presence was recorded at or after the check that could not record it ends the notice.
    func presenceFromStatus(_ r: RecoveryStatus?) {
        let at = Self.instant(r?.presentRecordedAt)
        // Without the check's time (an answer without deadline or interval) no status can show it was recorded since.
        guard presenceUnrecorded, let at, let since = presenceCheckAt, at >= since else { return }
        presenceCheckAt = nil
        presenceUnrecorded = false
        if let v = ownerCheck { set(v) }
    }
}
