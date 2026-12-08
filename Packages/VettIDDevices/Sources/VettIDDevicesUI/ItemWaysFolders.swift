#if os(iOS)
import SwiftUI
import VettIDData
import VettIDDevices
import VettIDUI

private typealias Txt = ItemWaysStrings

/// The run binding's folders (ANDROID-PLAN 0.1.138 AA9), under the programs: shown only when the vault's answer carried
/// `run.folders`. Each row is the path as typed (by the string rule), Read only or Can change files, and Remove; a tap opens its
/// page. Mirrors vettid-android `ItemWaysScreen`'s `FoldersCard`.
struct FoldersCard: View {
    @Environment(\.vettIDColors) private var colors
    let state: ItemWaysState
    let folders: [RunFolder]
    let actions: ItemWaysActions

    var body: some View {
        DetailCard {
            CardHeading(Txt.waysFoldersTitle)
            Note(Txt.waysFoldersBody)
            ForEach(Array(folders.enumerated()), id: \.offset) { i, f in
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        ShownStringBox(f.path)
                        Text(ItemWaysFolderRow.writeLine(f))
                            .vettIDFont(.bodySmall)
                            .foregroundStyle(ItemWaysFolderRow.isWarning(f) ? colors.error : colors.onSurfaceVariant)
                    }
                    .frame(maxWidth: .infinity, minHeight: Spacing.touchTarget, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { actions.onOpenFolder(i) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("ways_folder_\(i)")
                    DeviceTextAction(label: Txt.waysRemove, identifier: "ways_folder_remove_\(i)") { actions.onRemoveFolder(i) }
                        .disabled(state.saving)
                }
                .padding(.vertical, Spacing.xs)
            }
            if folders.count < ItemWaysRules.maxFolders {
                Text(Txt.waysAddFolder).vettIDFont(.titleSmall).padding(.top, Spacing.s)
                // The path stays exactly as typed, capitals included: no autocorrection, capitals, smart punctuation or AutoFill
                // (IOS-PLAN §4.19, §6.5).
                PlainField(
                    label: Txt.waysFolderField, text: state.folderInput, supporting: Txt.waysFolderHint,
                    error: state.folderProblem.map(Txt.waysFolderProblem), id: "ways_folder_input", onChange: actions.onFolderInput,
                    onDone: actions.onAddFolder
                )
                SecondaryButton(Txt.waysAdd, action: actions.onAddFolder)
                    .disabled(state.folderInput.isEmpty)
                    .accessibilityIdentifier("ways_folder_add")
            } else {
                Note(Txt.waysFolderTooMany)
            }
        }
        .accessibilityIdentifier("ways_folders_card")
    }
}

/// A folder's page (AA9 "Read only first"): its path, what it covers, the write switch with its line, Remove.
struct FolderPage: View {
    let state: ItemWaysState
    let folder: RunFolder
    let index: Int
    let actions: ItemWaysActions

    var body: some View {
        DetailCard {
            CardHeading(Txt.waysFolderField)
            ShownStringBox(folder.path)
            Note(Txt.waysFolderBelow).accessibilityIdentifier("ways_folder_below")
            WaySwitch(
                label: Txt.waysFolderWrite, checked: ItemWaysFolderRow.writeChecked(folder), enabled: !state.saving,
                id: "ways_folder_write",
                onChange: { actions.onFolderWrite(index, $0) }
            )
            Note(Txt.waysFolderWriteNote)
        }
        .accessibilityIdentifier("ways_folder_page")
        PrimaryButton(Txt.waysRemove, destructive: true) { actions.onRemoveFolder(index) }
            .disabled(state.saving)
            .padding(.horizontal, Spacing.gutter)
            .accessibilityIdentifier("ways_folder_page_remove")
    }
}
#endif
