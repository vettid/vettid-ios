import Foundation

/// The texts only the extension says: the daily check's notice with its counts, and the summary of several new items. The
/// check's texts are Android's `core/notify` strings word for word; the summary's wording is chosen (PUSH-GATEWAY §11.2 step 3
/// gives only its example).
enum WakeStrings {
    static var checkDueTitle: String { text("wake_check_due_title", "Daily check due") }
    static var checkUnknown: String { text("wake_check_unknown", "Something may be waiting") }
    static var checkNothingCounted: String { text("wake_check_nothing_counted", "Do the daily check to keep using your vault") }
    static func checkWaiting(_ what: String) -> String { String(format: text("wake_check_waiting", "%@ waiting"), what) }
    static func and(_ a: String, _ b: String) -> String { String(format: text("wake_and", "%1$@ and %2$@"), a, b) }

    static func messages(_ n: Int) -> String { count(n, "wake_count_messages", "%d message", "%d messages") }
    static func requests(_ n: Int) -> String { count(n, "wake_count_requests", "%d request", "%d requests") }
    static func calls(_ n: Int) -> String { count(n, "wake_count_calls", "%d call", "%d calls") }
    static func other(_ n: Int) -> String { count(n, "wake_count_other", "%d other thing", "%d other things") }

    static func summaryMessagesFrom(_ n: Int, _ name: String) -> String {
        String(format: text("wake_summary_messages_from", "%1$d new messages from %2$@"), n, name)
    }

    static func summaryMessages(_ n: Int) -> String { String(format: text("wake_summary_messages", "%d new messages"), n) }
    static func summaryMixed(_ n: Int) -> String { String(format: text("wake_summary_mixed", "%d new notifications"), n) }

    private static func count(_ n: Int, _ key: String, _ one: String, _ many: String) -> String {
        String(format: text(n == 1 ? key + "_one" : key + "_other", n == 1 ? one : many), n)
    }

    private static func text(_ key: String, _ english: String) -> String {
        Bundle.module.localizedString(forKey: key, value: english, table: nil)
    }
}
