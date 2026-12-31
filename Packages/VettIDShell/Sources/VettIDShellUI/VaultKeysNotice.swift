#if os(iOS)
import SwiftUI
import VettIDData
import VettIDShell
import VettIDUI
import VettIDVault

/// The lasting notices about the vault's keys (VAULT-MESSAGING §3.4.1 rule C, "A device or agent and its vault's links"), as
/// the desktop shows them (vettid-desktop#186): a conflict (a second successor of one of the vault's keys: two copies of the
/// vault are rotating; an urgent banner, never clears by itself) and new keys this phone cannot confirm after a day (an
/// ordinary banner, gone when a rekey is established). If both apply, only the conflict shows. Neither can be dismissed. The
/// conflict's action is the existing `credential.rotate` screen ("Replace your vault's keys"), as the relay-refused notice's;
/// the other has no button (its remedy is a recovery on the account site). NEW TEXTS,
/// owner approval needed (``ShellStrings``).
enum VaultKeysNoticeBanner {
    /// Shown while the vault's keys say so, except on the screens where the member replaces the keys or changes the
    /// credential (the notice would sit over them).
    static func shown(_ notice: VaultKeysNotice?, path last: ShellRoute?) -> Bool {
        guard notice != nil else { return false }
        switch last {
        case .rotate, .alarm, .newCredential, .changePassword: return false
        default: return true
        }
    }

    /// Title and body, two lines.
    static func text(_ notice: VaultKeysNotice) -> String {
        switch notice {
        case .conflict: ShellStrings.vaultKeysConflictTitle + "\n" + ShellStrings.vaultKeysConflictBody
        case .unconfirmed: ShellStrings.vaultKeysUnconfirmedTitle + "\n" + ShellStrings.vaultKeysUnconfirmedBody
        }
    }

    @MainActor static func banner(_ notice: VaultKeysNotice, onReplaceKeys: @escaping @MainActor () -> Void) -> some View {
        Group {
            switch notice {
            case .conflict:
                UrgentBanner(text(notice), actionLabel: ShellStrings.relayRefusedAction, action: onReplaceKeys)
                    .accessibilityIdentifier("vault_keys_conflict_notice")
            case .unconfirmed:
                // No button: the remedy is a recovery on the account site, which the app cannot start.
                InfoBanner(text(notice))
                    .accessibilityIdentifier("vault_keys_unconfirmed_notice")
            }
        }
    }
}

/// The shell's place of the notice: shown while the vault's keys say so, its action opens the rotation.
struct VaultKeysNoticeView: View {
    let vault: any VaultRepository
    let model: ShellModel

    var body: some View {
        if let notice = vault.vaultKeysNotice, VaultKeysNoticeBanner.shown(notice, path: model.path.last) {
            VaultKeysNoticeBanner.banner(notice) { RelayRefusedNotice.replaceKeys(model) }
        }
    }
}
#endif
