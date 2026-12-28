import Foundation
import VettIDData

/// The History category a feed kind's icon and colour come from (ANDROID-PLAN §4 Notifications, 3): the audit kind's
/// category, `credential.*` under Security, `storage.*` under Vault, a guide under Other. Mirrors vettid-android `FeedIcons.category`.
public enum FeedCategories {
    public static func of(_ kind: String) -> AuditCategory {
        if kind == "guide" { return .other }
        if kind.hasPrefix("credential.") { return .security }
        // VAULT-MESSAGING 0.101.4 §7.5: the vault's room is the Vault's (items) colour; History's categories are unchanged.
        if kind.hasPrefix("storage.") { return .items }
        return AuditCategory.of(kind)
    }
}
