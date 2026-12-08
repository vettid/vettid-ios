import Foundation
import VettIDData

/// What a folder shows of its write permission (AA9): the row's line under the path, whether it is the warning one, and the write
/// switch's state on the folder's page. Pure, so the text and the value are pinned off the simulator (``ItemWaysStrings``).
public enum ItemWaysFolderRow {
    /// "Can change files" for a folder that may be written, else "Read only".
    public static func writeLine(_ folder: RunFolder) -> String {
        folder.write ? ItemWaysStrings.waysFolderCanChange : ItemWaysStrings.waysFolderReadOnly
    }

    /// The line is the warning color when files can change.
    public static func isWarning(_ folder: RunFolder) -> Bool { folder.write }

    /// The write switch on the folder's page: on exactly when the folder may be written.
    public static func writeChecked(_ folder: RunFolder) -> Bool { folder.write }
}
