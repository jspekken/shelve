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

    static var live: Services {
        var services = Services()
        services.volumes = {
            FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        }
        services.eject = { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) }
        return services
    }
}
