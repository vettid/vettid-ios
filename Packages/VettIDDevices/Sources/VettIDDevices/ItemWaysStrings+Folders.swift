import Foundation
import VettIDData

// swiftlint:disable line_length

/// The texts of a run binding's folders (ANDROID-PLAN 0.1.138 §4 AA9 "Member folders and files on a run"): vettid-android
/// `strings_item_ways.xml`'s folder strings, word for word under the same names, in `Localizable.xcstrings`. Each is the plan's NEW
/// text, approved by the owner with the plan (0.1.135; the heading as renamed in 0.1.137; the dots-and-spaces text in 0.1.138). A
/// changed text is the owner's to approve (``ItemWaysStringsTests``).
public extension ItemWaysStrings {
    static var waysFoldersTitle: String {
        String(localized: "ways_folders_title", defaultValue: "Folders for runs with this item", bundle: .module)
    }

    static var waysFoldersBody: String {
        String(localized: "ways_folders_body", defaultValue: "The agent can run these programs only in the folders listed here, and can read and save files only in them. To run a program in a folder, you also have to share that folder on your computer with vettid-agent share; reading and saving files needs no sharing. A program run there can reach every folder shared with this computer's connector, not only the ones listed here: this list decides where it starts and where files are copied. Nothing is listed until you add a folder.", bundle: .module)
    }

    static var waysFolderReadOnly: String {
        String(localized: "ways_folder_read_only", defaultValue: "Read only", bundle: .module)
    }

    static var waysFolderCanChange: String {
        String(localized: "ways_folder_can_change", defaultValue: "Can change files", bundle: .module)
    }

    static var waysAddFolder: String {
        String(localized: "ways_add_folder", defaultValue: "Add a folder", bundle: .module)
    }

    static var waysFolderField: String {
        String(localized: "ways_folder_field", defaultValue: "Folder path on your computer", bundle: .module)
    }

    static var waysFolderHint: String {
        String(localized: "ways_folder_hint", defaultValue: "A full path, exactly as your computer shows it, capitals included, such as /home/you/project or C:\\Users\\you\\project. Pick the one folder the agent needs, not your whole home folder or a drive.", bundle: .module)
    }

    static var waysFolderNotFull: String {
        String(localized: "ways_folder_not_full", defaultValue: "Give a full path.", bundle: .module)
    }

    static var waysFolderWholeDrive: String {
        String(localized: "ways_folder_whole_drive", defaultValue: "Pick a folder, not a whole drive.", bundle: .module)
    }

    static var waysFolderDuplicate: String {
        String(localized: "ways_folder_duplicate", defaultValue: "This folder is already in the list.", bundle: .module)
    }

    static var waysFolderTooMany: String {
        String(localized: "ways_folder_too_many", defaultValue: "You can add at most 16 folders.", bundle: .module)
    }

    static var waysFolderNested: String {
        String(localized: "ways_folder_nested", defaultValue: "This folder is inside another folder in the list, or has one inside it. List only one of them.", bundle: .module)
    }

    static var waysFolderDots: String {
        String(localized: "ways_folder_dots", defaultValue: "A part of this path is only dots and spaces. Give the folder's real name.", bundle: .module)
    }

    static var waysFolderWrite: String {
        String(localized: "ways_folder_write", defaultValue: "Let the agent change files in this folder", bundle: .module)
    }

    static var waysFolderWriteNote: String {
        String(localized: "ways_folder_write_note", defaultValue: "A program run here could change or delete files in this folder and everything below it. Turn this on only if the agent needs to save files here.", bundle: .module)
    }

    static var waysFolderBelow: String {
        String(localized: "ways_folder_below", defaultValue: "Also covers every folder inside it.", bundle: .module)
    }

    /// The text of a folder the vault would refuse (AA9 "Add a folder").
    static func waysFolderProblem(_ p: FolderProblem) -> String {
        switch p {
        case .notFullPath: waysFolderNotFull
        case .wholeDrive: waysFolderWholeDrive
        case .duplicate: waysFolderDuplicate
        case .nested: waysFolderNested
        case .tooMany: waysFolderTooMany
        case .dotsOnly: waysFolderDots
        }
    }
}
// swiftlint:enable line_length
