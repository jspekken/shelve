import Foundation
import UserNotifications

/// A macOS notification that shows immediately.
struct Notice: Equatable {
    let title: String
    let body: String
}

/// A macOS notification that shows before a loan ends, also when the app does not run.
struct Reminder: Equatable {
    static let idPrefix = "loan-"
    let id: String
    let date: Date
    let body: String

    /// One reminder for each loan, two days before its end.
    static func plan(_ loans: [Loan], now: Date = Date()) -> [Reminder] {
        loans.compactMap { loan in
            guard let ends = loan.returnBy else { return nil }
            let date = ends.addingTimeInterval(-2 * 86_400)
            guard date > now else { return nil }
            return Reminder(id: idPrefix + loan.id, date: date,
                            body: "\"\(loan.title)\" ends on \(ends.formatted(date: .long, time: .shortened)).")
        }
    }
}

/// The real macOS notifications. They work only in the app bundle.
enum NotificationCenterBridge {
    static func ask() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    static func show(_ notice: Notice) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Replaces all earlier reminders. Only reminders wait for a later time.
    static func schedule(_ reminders: [Reminder]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        for reminder in reminders {
            let content = UNMutableNotificationContent()
            content.title = "A loan ends soon"
            content.body = reminder.body
            let time = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.date)
            center.add(UNNotificationRequest(identifier: reminder.id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: time, repeats: false)))
        }
    }
}
