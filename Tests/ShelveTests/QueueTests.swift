import XCTest
@testable import Shelve

/// Downloads, with a stand-in for the bundled command-line tools.
@MainActor
final class QueueTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let user = "urn:uuid:11111111-2222-3333-4444-555555555555"
    var support: URL { root.appendingPathComponent("Support") }
    var reader: URL { root.appendingPathComponent("Reader") }

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: reader, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func write(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func register(_ user: String? = nil) throws {
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user ?? self.user)</user></activationInfo>")
    }

    /// Writes "<name of the .acsm file>.epub", as acsmdownloader does.
    static let downloader: Tool.Runner = { _, arguments, _ in
        let output = URL(fileURLWithPath: arguments[arguments.firstIndex(of: "-O")! + 1])
        let name = URL(fileURLWithPath: arguments.last!).deletingPathExtension().lastPathComponent
        try? Data("ebook".utf8).write(to: output.appendingPathComponent(name + ".epub"))
        return (0, "Created")
    }

    static func failing(_ output: String) -> Tool.Runner {
        { _, _, _ in (1, output) }
    }

    func files(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(path).path)) ?? []).sorted()
    }

    func wait(_ message: String = "Timed out", until done: @escaping () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), message)
    }

    func testDownloadsBeforeAReaderConnects() async throws {
        try register()
        let model = AppModel(supportDir: support, tool: Self.downloader)
        model.add([try write("Downloads/one.acsm", "ticket")])
        try await wait { model.books.first?.state == .waitingForReader }
        XCTAssertEqual(files("Support/Pending"), ["one.epub"])
        XCTAssertEqual(files("Support/Queue"), [])

        model.readerURL = reader
        model.reader = SupportedDevice.all[0]
        model.copyToReader()
        try await wait { model.books.first?.state == .onReader }
        XCTAssertEqual(files("Reader"), ["one.epub"])
    }

    func testRequestSurvivesAQuitBeforeTheDownload() async throws {
        let first = AppModel(supportDir: support, tool: Self.downloader)
        let ticket = try write("Downloads/one.acsm", "<dc:title>A title</dc:title>")
        first.add([ticket])
        XCTAssertEqual(first.books.map(\.state), [.queued])
        // The user can remove the original file before the next start.
        try FileManager.default.removeItem(at: ticket)

        try register()
        let second = AppModel(supportDir: support, tool: Self.downloader)
        XCTAssertEqual(second.books.map(\.title), ["A title"])
        second.pump()
        try await wait { second.books.first?.state == .waitingForReader }
        XCTAssertEqual(files("Support/Queue"), [])
    }

    func testPlainBookWithoutReaderSurvivesAQuit() async throws {
        AppModel(supportDir: support).add([try write("Downloads/plain.epub", "book")])
        XCTAssertEqual(AppModel(supportDir: support).books.map(\.state), [.waitingForReader])
    }

    func testSameFileFromBrowserAndDownloadsIsAddedOnce() async throws {
        let model = AppModel(supportDir: support)
        let ticket = try write("Downloads/one.acsm", "ticket")
        let book = try write("Downloads/plain.epub", "book")
        model.add([ticket, book])
        model.add([ticket, book])
        XCTAssertEqual(model.books.count, 2)
    }

    func testFailedDownloadCanBeRetried() async throws {
        try register()
        var online = false
        let model = AppModel(supportDir: support, tool: { name, arguments, stdin in
            await MainActor.run { online }
                ? await Self.downloader(name, arguments, stdin) : (1, "Could not resolve host")
        })
        model.add([try write("Downloads/one.acsm", "ticket")])
        try await wait { model.books.first?.state == .failed("No internet connection.") }
        XCTAssertEqual(files("Support/Queue"), ["one.acsm"])
        online = true
        model.retry(try XCTUnwrap(model.books.first))
        try await wait { model.books.first?.state == .waitingForReader }
    }

    func testExpiredRequestDoesNotComeBack() async throws {
        try register()
        let model = AppModel(supportDir: support, tool: Self.failing("E_ADEPT_REQUEST_EXPIRED"))
        model.add([try write("Downloads/one.acsm", "ticket")])
        try await wait { if case .failed = model.books.first?.state { return true } else { return false } }
        XCTAssertEqual(model.books.first?.canRetry, false)
        XCTAssertEqual(AppModel(supportDir: support).books.count, 0)
    }
}

extension QueueTests {
    func testRemovedBookDoesNotComeBack() async throws {
        var trashed: [String] = []
        let model = AppModel(supportDir: support, trash: {
            trashed.append($0.lastPathComponent)
            try FileManager.default.removeItem(at: $0)
        })
        model.add([try write("Downloads/plain.epub", "book"), try write("Downloads/one.acsm", "ticket")])
        try write("Support/Pending/plain.epub.loan.xml", "loan")
        for book in model.books { model.remove(book) }
        XCTAssertEqual(model.books.count, 0)
        XCTAssertEqual(trashed, ["plain.epub"], "A downloaded book goes to the Trash. An .acsm copy does not.")
        XCTAssertEqual(files("Support/Pending") + files("Support/Queue"), [])
        XCTAssertEqual(files("Downloads"), ["one.acsm", "plain.epub"], "The files of the user stay")
        XCTAssertEqual(AppModel(supportDir: support).books.count, 0)
    }

    func testRemovingASentBookKeepsItOnTheReader() async throws {
        let model = AppModel(supportDir: support, trash: { XCTFail("Trashed \($0.path)") })
        model.readerURL = reader
        model.reader = SupportedDevice.all[0]
        model.add([try write("Downloads/plain.epub", "book")])
        try await wait { model.books.first?.state == .onReader && !model.copying }
        // A new book with the same file name takes the old place in Pending.
        try write("Support/Pending/plain.epub", "another book")
        model.remove(try XCTUnwrap(model.books.first))
        XCTAssertEqual(model.books.count, 0)
        XCTAssertEqual(files("Reader"), ["plain.epub"])
        XCTAssertEqual(files("Support/Pending"), ["plain.epub"])
    }

    func testCanceledDownloadLetsTheNextOneStart() async throws {
        try register()
        let model = AppModel(supportDir: support, tool: { name, arguments, stdin in
            guard arguments.last!.hasSuffix("stalled.acsm") else { return await Self.downloader(name, arguments, stdin) }
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return (15, "")
        })
        model.add([try write("Downloads/stalled.acsm", "ticket")])
        model.add([try write("Downloads/next.acsm", "ticket")])
        try await wait { model.books.last?.state == .downloading }
        model.remove(model.books[1])
        XCTAssertEqual(model.books.count, 2, "A running download must be canceled first")
        model.cancelDownload()
        try await wait { model.books.first?.state == .waitingForReader }
        XCTAssertEqual(model.books.last?.state, .failed("You canceled the download."))
        XCTAssertEqual(model.books.last?.canRetry, true)
    }

    func testCancelStopsTheProcess() async throws {
        let start = Date()
        let task = Task { await Tool.run(URL(fileURLWithPath: "/bin/sleep"), ["30"]) }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        let result = await task.value
        XCTAssertNotEqual(result.status, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testCancelBeforeTheStartDoesNotRunTheProcess() async throws {
        let marker = root.appendingPathComponent("marker")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await Tool.run(URL(fileURLWithPath: "/usr/bin/touch"), [marker.path])
        }
        task.cancel()
        let result = await task.value
        XCTAssertNotEqual(result.status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}

extension QueueTests {
    /// Registers `user`, as adept_activate does. It refuses a directory that exists.
    static func activator(_ user: String) -> Tool.Runner {
        { _, arguments, _ in
            let dir = URL(fileURLWithPath: arguments[arguments.firstIndex(of: "-O")! + 1])
            guard !FileManager.default.fileExists(atPath: dir.path) else { return (1, "exists") }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? Data("<activationInfo><user>\(user)</user></activationInfo>".utf8)
                .write(to: dir.appendingPathComponent("activation.xml"))
            return (0, "")
        }
    }

    func signIn(_ user: String) async throws -> AppModel {
        let model = AppModel(supportDir: support, tool: Self.activator(user))
        model.signIn(email: "reader@example.invalid", password: "secret")
        try await wait { !model.signingIn }
        XCTAssertTrue(model.signedIn)
        return model
    }

    func testLoansComeBackForTheSameAdobeIDOnly() async throws {
        try register()
        try write("Support/adept/devicesalt", "key")
        try write("Support/adept/loans/abc.xml", "<loanToken><id>1</id><name>Borrowed</name></loanToken>")
        try write("Support/adept/LoanTokens/provider.xml", "signed")
        let model = AppModel(supportDir: support)
        XCTAssertEqual(model.loans.map(\.title), ["Borrowed"])

        model.clearRegistration()
        XCTAssertFalse(model.signedIn)
        XCTAssertEqual(model.loans.count, 0)
        XCTAssertEqual(files("Support/adept"), [], "The credentials must go")

        let other = try await signIn("urn:uuid:99999999-2222-3333-4444-555555555555")
        XCTAssertEqual(other.loans.count, 0)
        other.clearRegistration()

        let same = try await signIn(user)
        XCTAssertEqual(same.loans.map(\.title), ["Borrowed"])
        XCTAssertEqual(files("Support/adept/LoanTokens"), ["provider.xml"])
    }

    /// A registration from before ByteBooks, or from Adobe Digital Editions 4.5, has only the Adobe keys.
    func testKnowsARegistrationWithoutByteBooksKeys() async throws {
        XCTAssertFalse(AppModel(supportDir: support).hasOldRegistration, "There is no registration")
        try register()
        XCTAssertTrue(AppModel(supportDir: support).hasOldRegistration)
        try write("Support/adept/activation.xml",
                  "<activationInfo><user>\(user)</user><adept:pkcs12 ofByteBooks=\"true\">a</adept:pkcs12><adept:pkcs12>b</adept:pkcs12></activationInfo>")
        XCTAssertFalse(AppModel(supportDir: support).hasOldRegistration)
    }

    func testExplainsTheErrorsOfTheNewServers() {
        // The real replies of the ByteBooks servers, December 2026.
        let refused = "Message : E_ADEPT_INVALID_CERTIFICATE http://localhost:8080/fulfillment/Auth authentication Signature%20does%20not%20match."
        XCTAssertTrue(Tool.friendlyError(refused).contains("sign in with a ByteBooks ID"))
        XCTAssertFalse(Tool.isPermanent(refused), "The same .acsm file works after a new sign-in")
        XCTAssertTrue(Tool.friendlyError("E_ADEPT_RESET_PW_REQUIRED https://activate.dtsbytebooks.com/adept/SignInDirect")
            .contains("Create a ByteBooks ID"))
        XCTAssertTrue(Tool.friendlyError("Error : E_SHELVE_READER_NO_ADOBE_KEYS").contains("e-reader"))
    }

    func testRegistrationStaysDuringADownload() async throws {
        try register()
        let model = AppModel(supportDir: support, tool: { _, _, _ in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return (15, "")
        })
        model.add([try write("Downloads/one.acsm", "ticket")])
        XCTAssertFalse(model.canRemoveRegistration)
        model.clearRegistration()
        XCTAssertTrue(model.signedIn)
        model.cancelDownload()
        try await wait { model.canRemoveRegistration }
    }

    func testSentCopiesCanBeCounted() async throws {
        try write("Support/Sent/a.epub", "12345")
        try write("Support/Sent/b.pdf", "123")
        try write("Support/Sent/.DS_Store", "hidden")
        let model = AppModel(supportDir: support, trash: { try FileManager.default.removeItem(at: $0) })
        model.refreshSent()
        XCTAssertEqual(model.sentCopies.map(\.title), ["a", "b"])
        XCTAssertEqual(model.sentCopies.map(\.bytes), [5, 3])
        model.trashSent()
        XCTAssertEqual(model.sentCopies.count, 0)
        XCTAssertEqual(files("Support/Sent"), [".DS_Store"])
    }
}
