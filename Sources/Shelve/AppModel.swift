import AppKit
import Foundation
import Security

struct Book: Identifiable {
    enum State: Equatable {
        case queued
        case downloading
        case waitingForReader
        case onReader
        case failed(String)
    }

    let id = UUID()
    var title: String
    var state: State
    /// The downloaded ebook file. It is nil until the download completes.
    var file: URL?
}

/// An e-reader family that the app can find and fill.
struct SupportedDevice: Identifiable {
    let name: String
    let note: String
    /// False if nobody tested the app with a real device of this family.
    let tested: Bool
    /// A file or folder on the volume that identifies the device.
    let marker: String
    /// The folders where the device looks for books. The app uses the first
    /// one that exists. If none exists, it uses the top folder of the volume.
    let bookFolders: [String]
    /// The Adobe authorization file on the device. Nil if the device does not
    /// show it on the volume. The app then skips the Adobe ID check.
    let activationPath: String?
    var id: String { name }

    /// The order matters: the first entry whose marker exists is used.
    /// Sources for each entry are in the README, section "Supported devices".
    static let all: [SupportedDevice] = [
        SupportedDevice(name: "Kobo", note: "All models that show as a USB disk",
                        tested: true, marker: ".kobo", bookFolders: [],
                        activationPath: ".adobe-digital-editions/activation.xml"),
        // These models run Kobo software and have the .kobo folder, so the
        // Kobo entry finds them. This entry is only for the list in the app.
        SupportedDevice(name: "Tolino Shine 5, Shine Color, Vision Color", note: "Shows as Kobo",
                        tested: false, marker: ".kobo", bookFolders: [],
                        activationPath: ".adobe-digital-editions/activation.xml"),
        SupportedDevice(name: "Tolino Shine 1 to 3, Vision 1 to 5, Epos 1 and 2", note: "No Adobe ID check",
                        tested: false, marker: ".tolino", bookFolders: ["Books"],
                        activationPath: nil),
        SupportedDevice(name: "Sony Reader PRS-T1, T2, T3", note: "No Adobe ID check",
                        tested: false, marker: "Sony_Reader", bookFolders: ["Sony_Reader/media/books"],
                        activationPath: nil),
        // PocketBook shows its Adobe folder on the volume. Other e-readers
        // that do the same also match this entry, so it must be the last one.
        SupportedDevice(name: "PocketBook", note: "Tap \"PC-Link\" on the e-reader",
                        tested: false, marker: ".adobe-digital-editions/device.xml", bookFolders: ["Books"],
                        activationPath: ".adobe-digital-editions/activation.xml"),
    ]
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var books: [Book] = []
    @Published var readerURL: URL?
    /// The type of the connected e-reader.
    @Published var reader: SupportedDevice?
    @Published var readerWarning: String?
    @Published var signedIn = false
    @Published var signingIn = false
    @Published var signInError: String?
    @Published var ejectError: String?
    /// True while the app copies books to the e-reader.
    @Published private(set) var copying = false

    private let fileManager = FileManager.default
    private var queue: [(id: UUID, acsm: URL)] = []
    private var downloading = false

    // MARK: Folders

    private var supportDir: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shelve", isDirectory: true)
    }
    /// The Adobe activation of this Mac (device.xml, activation.xml, devicesalt).
    private var adeptDir: URL { supportDir.appendingPathComponent("adept", isDirectory: true) }
    /// Downloaded books that are not on the e-reader yet.
    private var pendingDir: URL { supportDir.appendingPathComponent("Pending", isDirectory: true) }
    /// A copy of each book that the app put on the e-reader.
    var sentDir: URL { supportDir.appendingPathComponent("Sent", isDirectory: true) }

    private init() {
        for dir in [supportDir, pendingDir, sentDir] {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        signedIn = fileManager.fileExists(atPath: adeptDir.appendingPathComponent("activation.xml").path)

        // Books from an earlier session that still wait for the e-reader.
        let pending = (try? fileManager.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil)) ?? []
        books = pending
            .filter { ["epub", "pdf"].contains($0.pathExtension.lowercased()) }
            .map { Book(title: $0.deletingPathExtension().lastPathComponent, state: .waitingForReader, file: $0) }

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshReader() }
            }
        }
        refreshReader()
    }

    // MARK: Adobe ID

    func signIn(email: String, password: String) {
        guard !signingIn else { return }
        signingIn = true
        signInError = nil
        Task {
            // adept_activate refuses an output directory that exists.
            try? fileManager.removeItem(at: adeptDir)
            // The password goes through stdin, so that it does not show in the process list.
            let result = await Tool.run("adept_activate", ["-u", email, "-O", adeptDir.path], stdin: password + "\n")
            let ok = result.status == 0
                && fileManager.fileExists(atPath: adeptDir.appendingPathComponent("activation.xml").path)
            if !ok {
                try? fileManager.removeItem(at: adeptDir)
                signInError = Tool.friendlyError(result.output)
            }
            signedIn = ok
            signingIn = false
            if ok {
                checkReaderAuthorization()
                pump()
            }
        }
    }

    // MARK: Registration of Adobe Digital Editions

    private var adeActivationFile: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Adobe/Digital Editions/activation.dat")
    }

    /// True if Adobe Digital Editions registered this Mac.
    var canUseADERegistration: Bool {
        fileManager.fileExists(atPath: adeActivationFile.path)
    }

    /// Uses the registration that Adobe Digital Editions made on this Mac.
    /// This does not use a new computer registration and needs no password.
    /// SECURITY: this reads the Adobe device key from the keychain and writes
    /// it to the app support folder (file mode 0600). macOS asks the user first.
    func useADERegistration() {
        guard !signingIn else { return }
        signingIn = true
        signInError = nil
        let source = adeActivationFile
        let target = adeptDir

        Task {
            let error: String? = await Task.detached { () -> String? in
                let fm = FileManager.default

                // 1. The device key. Adobe Digital Editions keeps it in the keychain.
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "Digital Editions",
                    kSecAttrAccount as String: "DeviceKey",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecUserCanceled || status == errSecAuthFailed {
                    return "The keychain refused access. Try again and click \"Allow\"."
                }
                guard status == errSecSuccess, let key = item as? Data, key.count == 16 else {
                    return "The keychain has no usable Adobe Digital Editions key."
                }

                // 2. The activation file. Its format is the same as the libgourou format.
                guard let activation = try? String(contentsOf: source, encoding: .utf8),
                      let match = activation.range(of: #"<fingerprint>[^<]+</fingerprint>"#, options: .regularExpression)
                else {
                    return "The activation file of Adobe Digital Editions is not readable."
                }
                let fingerprint = activation[match]
                    .replacingOccurrences(of: "<fingerprint>", with: "")
                    .replacingOccurrences(of: "</fingerprint>", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                // 3. The device file. The fingerprint must be equal to the one in the activation file.
                var release = [CChar](repeating: 0, count: 64)
                var size = release.count
                sysctlbyname("kern.osrelease", &release, &size, nil, 0)
                let device = """
                <?xml version="1.0"?>
                <adept:deviceInfo xmlns:adept="http://ns.adobe.com/adept">
                  <adept:deviceClass>Desktop</adept:deviceClass>
                  <adept:deviceSerial>adobe-digital-editions</adept:deviceSerial>
                  <adept:deviceName>Mac</adept:deviceName>
                  <adept:deviceType>standalone</adept:deviceType>
                  <adept:version name="hobbes" value="10.0.4"/>
                  <adept:version name="clientOS" value="Darwin \(String(cString: release))"/>
                  <adept:version name="clientLocale" value="C"/>
                  <adept:fingerprint>\(fingerprint)</adept:fingerprint>
                </adept:deviceInfo>

                """

                do {
                    try? fm.removeItem(at: target)
                    try fm.createDirectory(at: target, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
                    let private600: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
                    let files: [(String, Data)] = [
                        ("devicesalt", key),
                        ("device.xml", Data(device.utf8)),
                        ("activation.xml", Data(activation.utf8)),
                    ]
                    for (name, data) in files {
                        let url = target.appendingPathComponent(name)
                        guard fm.createFile(atPath: url.path, contents: data, attributes: private600) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                    }
                    return nil
                } catch {
                    try? fm.removeItem(at: target)
                    return error.localizedDescription
                }
            }.value

            signInError = error
            signedIn = error == nil
            signingIn = false
            if signedIn {
                checkReaderAuthorization()
                pump()
            }
        }
    }

    /// Removes only the copy of the registration that this app keeps.
    /// It does not change the activation file or the keychain item of
    /// Adobe Digital Editions, so that registration of this Mac stays.
    func clearRegistration() {
        let waiting = Set(queue.map(\.id))
        queue.removeAll()
        books.removeAll { waiting.contains($0.id) }
        try? fileManager.removeItem(at: adeptDir)
        signedIn = false
        signInError = nil
        readerWarning = nil
    }

    // MARK: Download

    func add(_ urls: [URL]) {
        // The app accepts new books only while the e-reader is connected.
        guard readerURL != nil else { return }
        for url in urls where url.pathExtension.lowercased() == "acsm" {
            let book = Book(title: Self.title(ofACSM: url), state: .queued)
            books.insert(book, at: 0)
            queue.append((book.id, url))
        }
        pump()
    }

    private func pump() {
        guard signedIn, !downloading, !queue.isEmpty else { return }
        downloading = true
        let job = queue.removeFirst()
        setState(.downloading, for: job.id)
        Task {
            await download(job.id, job.acsm)
            downloading = false
            pump()
        }
    }

    private func download(_ id: UUID, _ acsm: URL) async {
        let temp = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? fileManager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temp) }

        let result = await Tool.run("acsmdownloader", ["-D", adeptDir.path, "-O", temp.path, acsm.path])
        let produced = ((try? fileManager.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? [])
            .first { ["epub", "pdf"].contains($0.pathExtension.lowercased()) }

        guard result.status == 0, let produced else {
            setState(.failed(Tool.friendlyError(result.output)), for: id)
            return
        }

        let target = pendingDir.appendingPathComponent(produced.lastPathComponent)
        try? fileManager.removeItem(at: target)
        do {
            try fileManager.moveItem(at: produced, to: target)
        } catch {
            setState(.failed(error.localizedDescription), for: id)
            return
        }

        if let index = books.firstIndex(where: { $0.id == id }) {
            books[index].file = target
            books[index].title = target.deletingPathExtension().lastPathComponent
            books[index].state = .waitingForReader
        }
        copyToReader()
    }

    // MARK: E-reader

    func refreshReader() {
        let volumes = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        var found: (url: URL, device: SupportedDevice)?
        for volume in volumes {
            if let device = SupportedDevice.all.first(where: {
                fileManager.fileExists(atPath: volume.appendingPathComponent($0.marker).path)
            }) {
                found = (volume, device)
                break
            }
        }
        readerURL = found?.url
        reader = found?.device
        if readerURL == nil { ejectError = nil }
        checkReaderAuthorization()
        copyToReader()
    }

    func eject() {
        // Do not eject during a copy. That can damage the file system of the e-reader.
        guard let readerURL, !copying else { return }
        ejectError = nil
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: readerURL)
        } catch {
            ejectError = "macOS did not eject the e-reader. Do not disconnect it. \(error.localizedDescription)"
        }
        refreshReader()
    }

    private func copyToReader() {
        guard let readerURL, let reader, !copying else { return }
        // The folder on the e-reader that gets the books.
        let folder = reader.bookFolders
            .map { readerURL.appendingPathComponent($0, isDirectory: true) }
            .first { fileManager.fileExists(atPath: $0.path) } ?? readerURL
        let waiting = books.filter { $0.state == .waitingForReader && $0.file != nil }
        guard !waiting.isEmpty else { return }
        copying = true
        let sentDir = sentDir

        Task {
            for book in waiting {
                guard let file = book.file else { continue }
                let error: String? = await Task.detached {
                    let fm = FileManager.default
                    let onReader = folder.appendingPathComponent(file.lastPathComponent)
                    do {
                        if fm.fileExists(atPath: onReader.path) { try fm.removeItem(at: onReader) }
                        try fm.copyItem(at: file, to: onReader)
                        let kept = sentDir.appendingPathComponent(file.lastPathComponent)
                        try? fm.removeItem(at: kept)
                        try fm.moveItem(at: file, to: kept)
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }.value
                // A copy error keeps the book in the waiting state. The next mount tries again.
                if error == nil { setState(.onReader, for: book.id) }
            }
            copying = false
        }
    }

    /// Compares the Adobe user ID of this Mac with the Adobe user ID on the e-reader.
    private func checkReaderAuthorization() {
        readerWarning = nil
        guard let readerURL, let reader, signedIn else { return }
        guard let mine = try? String(contentsOf: adeptDir.appendingPathComponent("activation.xml"), encoding: .utf8),
              let range = mine.range(of: #"user>\s*(urn:uuid:[0-9a-fA-F-]+)"#, options: .regularExpression),
              let uuid = mine[range].range(of: #"urn:uuid:[0-9a-fA-F-]+"#, options: .regularExpression)
        else { return }
        let myUser = String(mine[range][uuid])

        // Some e-readers do not show the authorization file. No check is possible then.
        guard let activationPath = reader.activationPath else { return }
        let readerFile = readerURL.appendingPathComponent(activationPath)
        guard let theirs = try? String(contentsOf: readerFile, encoding: .utf8) else {
            readerWarning = "This e-reader has no Adobe authorization. Authorize it one time with Adobe Digital Editions."
            return
        }
        if !theirs.contains(myUser) {
            readerWarning = "This e-reader uses a different Adobe ID. The books will not open on it."
        }
    }

    // MARK: Helpers

    private func setState(_ state: Book.State, for id: UUID) {
        if let index = books.firstIndex(where: { $0.id == id }) {
            books[index].state = state
        }
    }

    /// Reads the book title from the .acsm file. Falls back to the file name.
    private static func title(ofACSM url: URL) -> String {
        if let text = try? String(contentsOf: url, encoding: .utf8),
           let range = text.range(of: #"<dc:title[^>]*>([^<]+)<"#, options: .regularExpression) {
            let match = text[range]
            if let start = match.firstIndex(of: ">") {
                let title = match[match.index(after: start)...].dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { return title }
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }
}
