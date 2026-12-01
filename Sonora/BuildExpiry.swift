import Foundation
import UserNotifications

/// When this installed build stops opening. Apps installed from Xcode with a free Apple ID expire
/// after 7 days; the date is stored in the build's embedded provisioning profile. Simulator,
/// TestFlight and App Store builds have no such profile, so there is no date (and no warning).
enum BuildExpiry {
    static let expirationDate: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        return parseExpiration(from: data)
    }()

    /// True when the build expires within two days (or already has).
    static var isExpiringSoon: Bool {
        guard let expirationDate else { return false }
        return expirationDate.timeIntervalSinceNow < 2 * 24 * 60 * 60
    }

    /// The profile is a signed binary blob with an XML property list inside; pull the plist out.
    static func parseExpiration(from profile: Data) -> Date? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<profile.endIndex) else {
            return nil
        }
        let plistData = profile.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["ExpirationDate"] as? Date
    }

    /// Schedules a notification one day before the build expires (only for builds that do expire).
    static func scheduleReminder() {
        guard let expirationDate else { return }
        let fireDate = expirationDate.addingTimeInterval(-24 * 60 * 60)
        guard fireDate > Date() else { return }

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }

            let content = UNMutableNotificationContent()
            content.title = "SrikiPlay expires tomorrow"
            content.body = "Reinstall it from Xcode before then, or it won't open."
            content.sound = .default

            let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            let request = UNNotificationRequest(identifier: "sonora.build-expiry", content: content, trigger: trigger)
            center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
            center.add(request)
        }
    }
}
