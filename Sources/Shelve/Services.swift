import AppKit
import Foundation

/// The contact of the app with the Mac. `Services()` does not touch connected
/// disks, so that a test cannot change a real e-reader. The app uses `live`.
struct Services {
    var tool: Tool.Runner = { await Tool.run($0, $1, stdin: $2) }
    var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    var defaults = UserDefaults.standard
    var volumes: () -> [URL] = { [] }
    /// An ID that stays the same when the user connects the e-reader again.
    var volumeID: (URL) -> String? = { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString }
    var eject: (URL) throws -> Void = { _ in }
    /// The full version, such as "0.4.0-beta". Nil in a development build.
    var version: String?
    var latestVersion: () async throws -> String? = { nil }
    /// Asks for permission to show notifications.
    var askToNotify: () async -> Bool = { false }
    var notify: (Notice) -> Void = { _ in }
    /// Replaces the reminders for the end dates of loans.
    var remind: ([Reminder]) -> Void = { _ in }

    static var live: Services {
        var services = Services()
        services.volumes = {
            FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        }
        services.eject = { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) }
        services.version = Bundle.main.object(forInfoDictionaryKey: "ShelveVersion") as? String
        services.latestVersion = Updates.latest
        services.askToNotify = NotificationCenterBridge.ask
        services.notify = NotificationCenterBridge.show
        services.remind = NotificationCenterBridge.schedule
        return services
    }
}
