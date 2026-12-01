#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDData
import VettIDUI

/// An access-session request's part of the decision (VAULT-MESSAGING §6.8, ANDROID-PLAN 0.1.116 §4 "Approvals for devices and
/// agents"): the kind of device, then, where Approve is offered, the length the member allows it to act for you, the one it asked
/// for preselected; an agent says it can use only the permissions it was given. Mirrors vettid-android `SessionFacts`.
struct SessionFacts: View {
    @Environment(\.vettIDColors) private var colors
    let request: DeviceRequest
    let state: ApprovalDetailState
    let actions: DecisionActions
    let now: Date
    /// The screen's first second in front: the choice is shown disabled, as every decision control is.
    var settling = false

    var body: some View {
        let who = ApprovalTexts.deviceSentenceStart(.device(request))
        Text(ApprovalTexts.kindWord(request)).vettIDFont(.titleMedium).accessibilityIdentifier("device_kind")
        if state.canApprove(at: now) {
            Text(ApprovalsStrings.sessionAllowFor(who)).vettIDFont(.bodyLarge).padding(.top, Spacing.l)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(DeviceAsks.choices(requested: request.seconds), id: \.self) { seconds in
                    choice(seconds)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("session_choices")
            if AccountNames.cleaned(request.role)?.lowercased() == "agent" {
                Text(ApprovalsStrings.sessionAgentNote).vettIDFont(.bodyMedium).padding(.top, Spacing.m)
                    .accessibilityIdentifier("session_agent_note")
            }
        }
    }

    private func choice(_ seconds: Int) -> some View {
        let selected = state.allowSeconds == seconds
        return Button { actions.onChooseSeconds(seconds) } label: {
            HStack(spacing: Spacing.m) {
                (selected ? VettIDSymbol.radioChecked : VettIDSymbol.radioUnchecked).image
                    .foregroundStyle(selected ? colors.primary : colors.onSurfaceVariant)
                    .accessibilityHidden(true)
                Text(ApprovalTexts.sessionLength(seconds)).vettIDFont(.bodyLarge).foregroundStyle(colors.onSurface)
                Spacer(minLength: 0)
            }
            .frame(minHeight: Spacing.touchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.busy || settling)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("session_\(seconds)")
    }
}
#endif
