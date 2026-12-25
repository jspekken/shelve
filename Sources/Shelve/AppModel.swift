import AppKit
import Foundation
import Security
import UniformTypeIdentifiers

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
    /// The app's own copy of the .acsm file. It is nil after the download.
    var request: URL?
    /// The file that the user opened.
    var original: URL?

    var canRetry: Bool {
        guard case .failed = state else { return false }
        return file != nil || request != nil
    }
}

/// A borrowed book that the user can return before its end date.
struct Loan: Identifiable {
    let id: String
    let title: String
    let returnBy: Date?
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
    /// True after the app ejected the e-reader, until one connects again.
    @Published private(set) var canDisconnect = false
    /// True while the app copies books to the e-reader.
    @Published private(set) var copying = false
    /// The book that the app copies at this moment.
    @Published private(set) var copyingBook: UUID?

    @Published private(set) var loans: [Loan] = []
    @Published private(set) var returningLoan: String?
    @Published var loanError: String?
    @Published private(set) var sentCopies: [SentCopy] = []
    /// The books that this app copied to the connected e-reader and that are still there.
    @Published private(set) var readerBooks: [SentBook] = []
    @Published private(set) var readerBooksError: String?
    /// The free space on the connected e-reader, in bytes.
    @Published private(set) var freeSpace: Int?

    /// True if the connected e-reader has no Adobe authorization and the app can add one.
    @Published private(set) var canAuthorizeReader = false
    @Published private(set) var authorizingReader = false

    // Settings
    @Published var watchDownloads = false {
        didSet {
            services.defaults.set(watchDownloads, forKey: "watchDownloads")
            if watchDownloads { startWatching() } else { stopWatching() }
        }
    }
    @Published var trashACSM = false {
        didSet { services.defaults.set(trashACSM, forKey: "trashACSM") }
    }
    @Published var autoEject = false {
        didSet { services.defaults.set(autoEject, forKey: "autoEject") }
    }
    @Published private(set) var isDefaultACSMApp = false
    @Published private(set) var notifications = false
    @Published private(set) var notificationError: String?
    @Published private(set) var checkUpdates = false
    /// A newer version than this one. Nil if there is none or if the option is off.
    @Published private(set) var newVersion: String?
    private var lastError: ErrorNote?

    /// The file types that the app accepts.
    static let bookExtensions = ["acsm", "epub", "pdf"]
    static let acsmType = UTType("local.shelve.acsm") ?? UTType(filenameExtension: "acsm")

    private let fileManager = FileManager.default
    private let services: Services
    private let sentStore: SentBookStore
    private var sentBooks: [SentBook] = [] {
        didSet { sentStore.save(sentBooks) }
    }
    @Published private var downloading = false
    private var downloadTask: Task<Void, Never>?
    private var watchSource: DispatchSourceFileSystemObject?
    private var watchStart = Date()
    private var seenDownloads = Set<String>()

    // MARK: Folders

    private let supportDir: URL
    /// The Adobe activation of this Mac (device.xml, activation.xml, devicesalt).
    private var adeptDir: URL { supportDir.appendingPathComponent("adept", isDirectory: true) }
    /// Copies of the .acsm files that still need a download. They stay here
    /// when the app quits, so that the app can continue at the next start.
    private var queueDir: URL { supportDir.appendingPathComponent("Queue", isDirectory: true) }
    /// Downloaded books that are not on the e-reader yet.
    private var pendingDir: URL { supportDir.appendingPathComponent("Pending", isDirectory: true) }
    /// A copy of each book that the app put on the e-reader.
    var sentDir: URL { supportDir.appendingPathComponent("Sent", isDirectory: true) }
    /// Loan records of a removed registration, in one folder for each Adobe ID.
    private var savedLoansDir: URL { supportDir.appendingPathComponent("SavedLoans", isDirectory: true) }

    init(supportDir: URL, services: Services = Services()) {
        self.supportDir = supportDir
        self.services = services
        sentStore = SentBookStore(file: supportDir.appendingPathComponent("SentBooks.json"))
        sentBooks = sentStore.load()
        for dir in [supportDir, queueDir, pendingDir, sentDir] {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        signedIn = fileManager.fileExists(atPath: adeptDir.appendingPathComponent("activation.xml").path)

        // Books from an earlier session that still need a download or an e-reader.
        let requests = (try? fileManager.contentsOfDirectory(at: queueDir, includingPropertiesForKeys: nil)) ?? []
        let pending = (try? fileManager.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil)) ?? []
        books = requests
            .filter { $0.pathExtension.lowercased() == "acsm" }
            .map { Book(title: Self.title(ofACSM: $0), state: .queued, request: $0) }
        books += pending
            .filter { ["epub", "pdf"].contains($0.pathExtension.lowercased()) }
            .map { Book(title: $0.deletingPathExtension().lastPathComponent, state: .waitingForReader, file: $0) }

        reloadLoans()
    }

    private convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(supportDir: base.appendingPathComponent("Shelve", isDirectory: true), services: .live)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshReader() }
            }
        }
        loadSettings()
        refreshReader()
        refreshDefaultApp()
        watchDownloads = services.defaults.bool(forKey: "watchDownloads")
        // A property observer does not run in init.
        if watchDownloads { startWatching() }
        pump()
        Task { await checkForUpdate() }
    }

    func loadSettings() {
        trashACSM = services.defaults.bool(forKey: "trashACSM")
        autoEject = services.defaults.bool(forKey: "autoEject")
        notifications = services.defaults.bool(forKey: "notifications")
        checkUpdates = services.defaults.bool(forKey: "checkUpdates")
        updateReminders()
        showNewVersion()
    }

    // MARK: Notifications

    func setNotifications(_ on: Bool) async {
        notificationError = nil
        if on, await !services.askToNotify() {
            // macOS also refuses an app that runs from a temporary folder, for example directly after the download.
            notificationError = "macOS does not allow notifications from Shelve. Make sure that Shelve is in the Applications folder, and allow it in System Settings, \"Notifications\"."
            return
        }
        notifications = on
        services.defaults.set(on, forKey: "notifications")
        if on { updateReminders() } else { services.remind([]) }
    }

    private func notify(_ title: String, _ body: String) {
        if notifications { services.notify(Notice(title: title, body: body)) }
    }

    private func updateReminders() {
        if notifications { services.remind(Reminder.plan(loans)) }
    }

    // MARK: New versions

    func setCheckUpdates(_ on: Bool) async {
        checkUpdates = on
        services.defaults.set(on, forKey: "checkUpdates")
        services.defaults.removeObject(forKey: "lastUpdateCheck")
        showNewVersion()
        await checkForUpdate()
    }

    /// Asks GitHub for the newest version, at most one time each day.
    func checkForUpdate(now: Date = Date()) async {
        guard checkUpdates else { return }
        if let last = services.defaults.object(forKey: "lastUpdateCheck") as? Date, now.timeIntervalSince(last) < 86_400 { return }
        // Without a reply, the app asks again at the next start.
        guard let latest = try? await services.latestVersion() else { return }
        services.defaults.set(latest, forKey: "latestVersion")
        services.defaults.set(now, forKey: "lastUpdateCheck")
        showNewVersion()
    }

    private func showNewVersion() {
        newVersion = nil
        guard checkUpdates, let mine = services.version.flatMap(AppVersion.init),
              let latest = services.defaults.string(forKey: "latestVersion").flatMap(AppVersion.init), mine < latest else { return }
        newVersion = latest.numbers.map(String.init).joined(separator: ".")
    }

    // MARK: Problem report

    /// Facts for a bug report, without account data, serial number or book titles.
    func problemReport() -> String {
        var lines = ["Shelve \(services.version ?? "(development build)"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"]
        lines.append("Registration of this Mac: " + (!signedIn ? "none" : hasOldRegistration ? "Adobe keys only" : "ByteBooks and Adobe keys"))
        if let readerURL, let reader {
            lines.append("E-reader: \(reader.name)" + (ReaderFacts.kobo(readerURL).map { ", \($0)" } ?? ""))
            let format = (try? readerURL.resourceValues(forKeys: [.volumeLocalizedFormatDescriptionKey]))?.volumeLocalizedFormatDescription
            lines.append("File system: \(format ?? "unknown")")
            lines.append("Adobe authorization on the e-reader: \(ReaderFacts.authorization(readerURL, reader, macUser: macUser))")
        } else {
            lines.append("E-reader: not connected")
        }
        if let lastError {
            let codes = lastError.codes.isEmpty ? "" : " [\(lastError.codes.joined(separator: ", "))]"
            lines.append("Last error: \(lastError.step): \(lastError.message)\(codes)")
        } else {
            lines.append("Last error: none")
        }
        return lines.joined(separator: "\n")
    }

    func copyProblemReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(problemReport(), forType: .string)
    }

    private func note(_ step: String, _ message: String, output: String = "", title: String? = nil) {
        lastError = ErrorNote(step: step, message: message, output: output, title: title)
    }

    /// Shows an error for one book, and remembers it for the problem report.
    private func fail(_ id: UUID, _ step: String, _ message: String, output: String = "") {
        let title = books.first { $0.id == id }?.title
        setState(.failed(message), for: id)
        note(step, message, output: output, title: title)
        notify("Shelve could not add \"\(title ?? "a book")\"", message)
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
            let result = await services.tool("adept_activate", ["-u", email, "-O", adeptDir.path], password + "\n")
            let ok = result.status == 0
                && fileManager.fileExists(atPath: adeptDir.appendingPathComponent("activation.xml").path)
            if !ok {
                try? fileManager.removeItem(at: adeptDir)
                signInError = Tool.friendlyError(result.output)
                note("Sign in", Tool.friendlyError(result.output), output: result.output)
            }
            signedIn = ok
            signingIn = false
            if ok {
                restoreLoans()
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
            if let error { note("Adobe Digital Editions registration", error) }
            signedIn = error == nil
            signingIn = false
            if signedIn {
                restoreLoans()
                checkReaderAuthorization()
                pump()
            }
        }
    }

    /// Removes only the copy of the registration that this app keeps.
    /// It does not change the activation file or the keychain item of
    /// Adobe Digital Editions, so that registration of this Mac stays.
    func clearRegistration() {
        guard canRemoveRegistration else { return }
        do {
            try saveLoans()
        } catch {
            loanError = "Shelve kept the registration, because it cannot save your loans. \(error.localizedDescription)"
            return
        }
        try? fileManager.removeItem(at: adeptDir)
        signedIn = false
        signInError = nil
        readerWarning = nil
        canAuthorizeReader = false
        loans = []
        updateReminders()
    }

    /// False while a tool or a copy uses the registration.
    var canRemoveRegistration: Bool {
        !downloading && !copying && !authorizingReader && returningLoan == nil
    }

    /// True if this Mac has only the Adobe keys. ByteBooks took over the servers of
    /// Adobe in 2026, and it stops the support for these keys after 30 June 2027.
    var hasOldRegistration: Bool {
        guard let text = try? String(contentsOf: adeptDir.appendingPathComponent("activation.xml"), encoding: .utf8) else { return false }
        return !text.contains(#"ofByteBooks="true""#)
    }

    /// The Adobe user ID of this Mac.
    private var macUser: String? {
        guard let mine = try? String(contentsOf: adeptDir.appendingPathComponent("activation.xml"), encoding: .utf8),
              let range = mine.range(of: #"user>\s*(urn:uuid:[0-9a-fA-F-]+)"#, options: .regularExpression),
              let uuid = mine[range].range(of: #"urn:uuid:[0-9a-fA-F-]+"#, options: .regularExpression)
        else { return nil }
        return String(mine[range][uuid])
    }

    /// The folders in `adeptDir` that belong to the loans and hold no credentials.
    private static let loanFolders = ["loans", "LoanTokens"]

    /// Keeps the loan records when the registration goes. The user can return
    /// the loans again after a new registration with the same Adobe ID.
    private func saveLoans() throws {
        guard let user = macUser else { return }
        try moveLoans(from: adeptDir, to: savedLoansDir.appendingPathComponent(String(user.dropFirst(9)).lowercased()))
    }

    private func restoreLoans() {
        if let user = macUser {
            try? moveLoans(from: savedLoansDir.appendingPathComponent(String(user.dropFirst(9)).lowercased()), to: adeptDir)
        }
        reloadLoans()
    }

    private func moveLoans(from source: URL, to target: URL) throws {
        for folder in Self.loanFolders {
            let old = source.appendingPathComponent(folder, isDirectory: true)
            let new = target.appendingPathComponent(folder, isDirectory: true)
            guard fileManager.fileExists(atPath: old.path) else { continue }
            try fileManager.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for file in try fileManager.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) {
                let place = new.appendingPathComponent(file.lastPathComponent)
                if fileManager.fileExists(atPath: place.path) { try fileManager.removeItem(at: place) }
                try fileManager.moveItem(at: file, to: place)
            }
        }
    }

    // MARK: Download

    /// Takes files with or without an e-reader. The download does not wait for
    /// the e-reader, because the link in an .acsm file expires.
    func add(_ urls: [URL]) {
        for url in urls where Self.bookExtensions.contains(url.pathExtension.lowercased()) {
            // The same file can arrive two times: from the browser and from the Downloads folder.
            guard !books.contains(where: { $0.original == url && Self.isActive($0.state) }) else { continue }
            if url.pathExtension.lowercased() == "acsm" {
                addRequest(url)
            } else {
                addPlainBook(url)
            }
        }
        pump()
        copyToReader()
    }

    private static func isActive(_ state: Book.State) -> Bool {
        switch state {
        case .queued, .downloading, .waitingForReader: return true
        case .onReader, .failed: return false
        }
    }

    private func addRequest(_ url: URL) {
        let title = Self.title(ofACSM: url)
        let request = BookTransfer.available(queueDir.appendingPathComponent(url.lastPathComponent))
        do {
            try fileManager.copyItem(at: url, to: request)
            books.insert(Book(title: title, state: .queued, request: request, original: url), at: 0)
        } catch {
            books.insert(Book(title: title, state: .failed(error.localizedDescription), original: url), at: 0)
        }
    }

    /// A book file without a download step (an .epub or .pdf file).
    /// The app copies it, so the file of the user stays where it is.
    private func addPlainBook(_ url: URL) {
        let title = url.deletingPathExtension().lastPathComponent
        let target = BookTransfer.available(pendingDir.appendingPathComponent(url.lastPathComponent))
        do {
            try fileManager.copyItem(at: url, to: target)
            books.insert(Book(title: title, state: .waitingForReader, file: target, original: url), at: 0)
        } catch {
            books.insert(Book(title: title, state: .failed(error.localizedDescription), original: url), at: 0)
        }
    }

    /// Starts the oldest queued download, if no other download runs.
    func pump() {
        guard signedIn, !downloading,
              let book = books.last(where: { $0.state == .queued }), let request = book.request else { return }
        downloading = true
        setState(.downloading, for: book.id)
        downloadTask = Task {
            await download(book.id, request, original: book.original)
            downloading = false
            downloadTask = nil
            pump()
        }
    }

    /// Stops the current download. The book stays in the list, so that the user can try again.
    func cancelDownload() {
        downloadTask?.cancel()
    }

    private func download(_ id: UUID, _ acsm: URL, original: URL?) async {
        let temp = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            fail(id, "Download", error.localizedDescription)
            return
        }
        defer { try? fileManager.removeItem(at: temp) }

        let result = await services.tool("acsmdownloader", ["-D", adeptDir.path, "-O", temp.path, acsm.path], nil)
        let produced = ((try? fileManager.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? [])
            .first { ["epub", "pdf"].contains($0.pathExtension.lowercased()) }

        guard result.status == 0, let produced else {
            if Tool.isPermanent(result.output) {
                try? fileManager.removeItem(at: acsm)
                if let index = books.firstIndex(where: { $0.id == id }) { books[index].request = nil }
            }
            if Task.isCancelled {
                setState(.failed("You canceled the download."), for: id)
            } else {
                fail(id, "Download", Tool.friendlyError(result.output), output: result.output)
            }
            return
        }

        let target: URL
        do {
            target = try BookTransfer.stage(produced, pending: pendingDir, adept: adeptDir)
        } catch {
            fail(id, "Loan data", error.localizedDescription)
            return
        }

        if let index = books.firstIndex(where: { $0.id == id }) {
            books[index].file = target
            books[index].title = target.deletingPathExtension().lastPathComponent
            books[index].state = .waitingForReader
            books[index].request = nil
        }
        try? fileManager.removeItem(at: acsm)
        if trashACSM, let original {
            try? services.trash(original)
        }
        if readerURL == nil {
            notify("A book is ready", "Connect your e-reader to copy \"\(target.deletingPathExtension().lastPathComponent)\".")
        }
        reloadLoans()
        copyToReader()
    }

    // MARK: Downloads folder

    private func startWatching() {
        stopWatching()
        guard let dir = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let descriptor = open(dir.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        // Only files that arrive after this moment count. Old files stay untouched.
        watchStart = Date().addingTimeInterval(-2)
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scanDownloads(dir) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watchSource = source
    }

    private func stopWatching() {
        watchSource?.cancel()
        watchSource = nil
    }

    private func scanDownloads(_ dir: URL) {
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey]
        let files = (try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []
        let new = files.filter { url in
            guard url.pathExtension.lowercased() == "acsm", !seenDownloads.contains(url.path) else { return false }
            let values = try? url.resourceValues(forKeys: keys)
            guard let date = values?.addedToDirectoryDate ?? values?.creationDate else { return false }
            return date >= watchStart
        }
        guard !new.isEmpty else { return }
        new.forEach { seenDownloads.insert($0.path) }
        add(new)
    }

    // MARK: Default app for .acsm files

    func refreshDefaultApp() {
        guard let type = Self.acsmType else { return }
        let current = NSWorkspace.shared.urlForApplication(toOpen: type)
        isDefaultACSMApp = current?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    func makeDefaultACSMApp() {
        guard let type = Self.acsmType else { return }
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type) { _ in
            Task { @MainActor in AppModel.shared.refreshDefaultApp() }
        }
    }

    // MARK: Loans

    /// libgourou keeps one small file for each borrowed book in adept/loans.
    func reloadLoans() {
        let dir = adeptDir.appendingPathComponent("loans", isDirectory: true)
        let files = (try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let formatter = ISO8601DateFormatter()
        loans = files
            .filter { $0.pathExtension == "xml" }
            .compactMap { file -> Loan? in
                guard let data = try? Data(contentsOf: file),
                      let doc = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
                      let root = doc.rootElement(), root.name == "loanToken",
                      root.elements(forName: "id").first != nil else { return nil }
                let returnBy = root.elements(forName: "validity").first?.stringValue.flatMap { formatter.date(from: $0) }
                if let returnBy, returnBy < Date() { return nil }
                // adept_loan_mgt indexes loans by filename, not the server's fulfillment ID.
                let id = file.deletingPathExtension().lastPathComponent
                let title = root.elements(forName: "name").first?.stringValue ?? "Unknown book"
                return Loan(id: id, title: title, returnBy: returnBy)
            }
            .sorted { ($0.returnBy ?? .distantFuture) < ($1.returnBy ?? .distantFuture) }
        updateReminders()
    }

    func returnLoan(_ loan: Loan) {
        guard returningLoan == nil else { return }
        returningLoan = loan.id
        loanError = nil
        Task {
            let result = await services.tool("adept_loan_mgt", ["-D", adeptDir.path, "-r", loan.id], nil)
            if result.status != 0 || !result.output.contains("successfully returned") {
                loanError = Tool.friendlyError(result.output)
                note("Loan return", Tool.friendlyError(result.output), output: result.output, title: loan.title)
            } else {
                // The copy on the e-reader does not open after an early return.
                let now = Date()
                sentBooks = sentBooks.map { book in
                    var book = book
                    if book.loan == loan.id, !book.hasEnded(now) { book.ends = now }
                    return book
                }
                refreshReaderBooks()
            }
            returningLoan = nil
            reloadLoans()
        }
    }

    // MARK: Copies of sent books

    func refreshSent() {
        let files = (try? fileManager.contentsOfDirectory(at: sentDir, includingPropertiesForKeys: [.fileSizeKey],
                                                          options: .skipsHiddenFiles)) ?? []
        sentCopies = files.map { file in
            let name = file.lastPathComponent
            return SentCopy(url: file, bytes: (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0,
                            isLoan: sentBooks.last { $0.copy == name }?.isLoan ?? false,
                            onReader: readerBooks.contains { $0.copy == name })
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Copies a book from the Sent folder to the e-reader, now or when one connects.
    func sendAgain(_ copy: SentCopy) {
        guard !copy.isLoan, !copy.onReader else { return }
        add([copy.url])
    }

    func showSent() {
        NSWorkspace.shared.open(sentDir)
    }

    /// Moves the copies on this Mac to the Trash. The books on the e-reader stay.
    func trashSent() {
        for copy in sentCopies { try? services.trash(copy.url) }
        refreshSent()
    }

    // MARK: Books on the e-reader

    private func refreshReaderBooks() {
        // Make a new URL, because a URL keeps old values for the free space.
        let volume = readerURL.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        let reader = volume.flatMap(services.volumeID)
        freeSpace = volume.flatMap { (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity }
        readerBooks = sentBooks.filter { book in
            guard let volume, book.reader == reader else { return false }
            return fileManager.fileExists(atPath: volume.appendingPathComponent(book.path).path)
        }
        refreshSent()
    }

    private func remember(_ receipt: BookTransfer.Receipt, title: String, on volume: URL) {
        guard let reader = services.volumeID(volume),
              receipt.destination.path.hasPrefix(volume.path + "/"),
              let size = Self.plainFileSize(receipt.destination) else { return }
        let path = String(receipt.destination.path.dropFirst(volume.path.count + 1))
        // The new book can have the path of a book that the user removed.
        sentBooks.removeAll { $0.reader == reader && $0.path == path }
        sentBooks.append(SentBook(title: title, reader: reader, path: path, size: size, copy: receipt.copy.lastPathComponent,
                                  isLoan: receipt.isLoan, loan: receipt.loan?.id, ends: receipt.loan?.ends))
    }

    /// The size of a normal file. Nil for a folder, a link or a missing file.
    private static func plainFileSize(_ url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attributes?[.size] as? NSNumber)?.intValue
    }

    /// Deletes a loan from the e-reader after its end date. The app removes only
    /// a file that it copied itself and that did not change since then.
    func removeEndedLoan(_ book: SentBook) {
        readerBooksError = nil
        guard let readerURL, !copying, book.isLoan, book.hasEnded(), readerBooks.contains(book) else { return }
        let file = readerURL.appendingPathComponent(book.path)
        if Self.plainFileSize(file) == book.size {
            do {
                try fileManager.removeItem(at: file)
            } catch {
                readerBooksError = error.localizedDescription
            }
        } else {
            readerBooksError = "The file \"\(book.path)\" on the e-reader changed. Shelve did not remove it."
        }
        refreshReaderBooks()
    }

    // MARK: E-reader

    func refreshReader() {
        var found: (url: URL, device: SupportedDevice)?
        for volume in services.volumes() {
            if let device = SupportedDevice.all.first(where: {
                fileManager.fileExists(atPath: volume.appendingPathComponent($0.marker).path)
            }) {
                found = (volume, device)
                break
            }
        }
        readerURL = found?.url
        reader = found?.device
        if readerURL == nil { ejectError = nil } else { canDisconnect = false }
        readerBooksError = nil
        refreshReaderBooks()
        checkReaderAuthorization()
        copyToReader()
    }

    func eject() {
        // Do not eject during a copy. That can damage the file system of the e-reader.
        guard let readerURL, !copying, !authorizingReader else { return }
        ejectError = nil
        do {
            try services.eject(readerURL)
        } catch {
            ejectError = "macOS did not eject the e-reader. Do not disconnect it. \(error.localizedDescription)"
            note("Eject", error.localizedDescription)
        }
        refreshReader()
        canDisconnect = ejectError == nil
    }

    func retry(_ book: Book) {
        guard book.canRetry else { return }
        if book.file != nil {
            setState(.waitingForReader, for: book.id)
            copyToReader()
        } else {
            setState(.queued, for: book.id)
            pump()
        }
    }

    /// Removes a book from the list. A book that is not on the e-reader yet goes
    /// to the Trash. This does not change the e-reader or the original file.
    func remove(_ book: Book) {
        guard let book = books.first(where: { $0.id == book.id }),
              book.state != .downloading, book.id != copyingBook else { return }
        do {
            if let request = book.request, fileManager.fileExists(atPath: request.path) {
                try fileManager.removeItem(at: request)
            }
            if let file = book.file, fileManager.fileExists(atPath: file.path) {
                try services.trash(file)
                try? fileManager.removeItem(at: file.appendingPathExtension("loan.xml"))
            }
            books.removeAll { $0.id == book.id }
        } catch {
            setState(.failed(error.localizedDescription), for: book.id)
        }
    }

    func copyToReader() {
        guard readerURL != nil, reader != nil, !copying, !authorizingReader,
              books.contains(where: { $0.state == .waitingForReader }) else { return }
        copying = true
        let sent = sentDir
        let adept = adeptDir
        Task {
            var copied: [String] = []
            // Read the live queue after each await. A download may have finished
            // while we were copying, or the mounted reader may have changed.
            while let volume = readerURL, let device = reader,
                  let book = books.last(where: { $0.state == .waitingForReader }),
                  let file = book.file {
                copyingBook = book.id
                defer { copyingBook = nil }
                do {
                    let receipt = try await Task.detached {
                        try BookTransfer.send(file, to: volume, reader: device, adept: adept, sent: sent)
                    }.value
                    remember(receipt, title: book.title, on: volume)
                    copied.append(book.title)
                    setState(.onReader, for: book.id)
                    // Another book can use this place in the Pending folder now.
                    if let index = books.firstIndex(where: { $0.id == book.id }) { books[index].file = nil }
                } catch {
                    fail(book.id, "Copy", error.localizedDescription)
                }
            }
            copying = false
            refreshReaderBooks()
            ejectIfDone()
            if !copied.isEmpty {
                let what = copied.count == 1 ? copied[0] : "\(copied.count) books"
                notify("Copied to your e-reader", canDisconnect ? "\(what). You can disconnect the e-reader." : what)
            }
        }
    }

    /// Ejects the e-reader after a copy, if the user wants that and nothing else
    /// needs the e-reader: no download, no waiting book and no failed copy.
    private func ejectIfDone() {
        guard autoEject, !downloading, !books.contains(where: { book in
            switch book.state {
            case .queued, .downloading, .waitingForReader: return true
            case .failed: return book.file != nil
            case .onReader: return false
            }
        }) else { return }
        eject()
    }

    /// Compares the Adobe user ID of this Mac with the Adobe user ID on the e-reader.
    private func checkReaderAuthorization() {
        readerWarning = nil
        canAuthorizeReader = false
        guard let readerURL, let reader, signedIn else { return }
        guard let myUser = macUser else { return }

        // Some e-readers do not show the authorization file. No check is possible then.
        guard let activationPath = reader.activationPath else { return }
        let readerFile = readerURL.appendingPathComponent(activationPath)
        guard let theirs = try? String(contentsOf: readerFile, encoding: .utf8), !theirs.isEmpty else {
            // The app can authorize an e-reader that shows its device file.
            let deviceFile = readerFile.deletingLastPathComponent().appendingPathComponent("device.xml")
            canAuthorizeReader = fileManager.fileExists(atPath: deviceFile.path)
            readerWarning = canAuthorizeReader
                ? "This e-reader has no Adobe authorization. Books with DRM will not open on it."
                : "This e-reader has no Adobe authorization. Authorize it one time with Adobe Digital Editions."
            return
        }
        if !theirs.contains(myUser) {
            readerWarning = "This e-reader uses a different Adobe ID. The books will not open on it."
        }
    }

    /// Authorizes the connected e-reader for the Adobe ID of this Mac.
    /// SECURITY: this sends a signed request to Adobe and writes the Adobe
    /// credentials of the user to the e-reader. See tools/authorize_reader.cpp.
    func authorizeReader() {
        guard canAuthorizeReader, !authorizingReader, !copying,
              let readerURL, let activationPath = reader?.activationPath else { return }
        let adobeDir = readerURL.appendingPathComponent(activationPath).deletingLastPathComponent()
        authorizingReader = true
        Task {
            let result = await services.tool("authorize_reader", ["-D", adeptDir.path, "-r", adobeDir.path], nil)
            authorizingReader = false
            copyToReader()
            checkReaderAuthorization()
            if result.status != 0 {
                readerWarning = "The authorization failed. " + Tool.friendlyError(result.output)
                note("E-reader authorization", Tool.friendlyError(result.output), output: result.output)
            }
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
