import XCTest
@testable import Shelve

extension AppModel {
    convenience init(supportDir: URL, tool: @escaping Tool.Runner) {
        var services = Services()
        services.tool = tool
        self.init(supportDir: supportDir, services: services)
    }

    convenience init(supportDir: URL, trash: @escaping (URL) throws -> Void) {
        var services = Services()
        services.trash = trash
        self.init(supportDir: supportDir, services: services)
    }
}

/// A folder that acts as a connected Kobo.
@MainActor
class ReaderTestCase: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let user = "urn:uuid:11111111-2222-3333-4444-555555555555"
    var support: URL { root.appendingPathComponent("Support") }
    var reader: URL { root.appendingPathComponent("Reader") }
    var services = Services()
    var connected = true
    var ejected = 0
    var defaults: UserDefaults!

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: reader.appendingPathComponent(".kobo"), withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        services.defaults = defaults
        services.volumes = { [unowned self] in connected ? [reader] : [] }
        services.volumeID = { _ in "kobo-1" }
        services.eject = { [unowned self] _ in
            ejected += 1
            connected = false
        }
        services.tool = QueueTests.downloader
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: root.lastPathComponent)
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func write(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func files(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(path).path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    func makeModel() -> AppModel {
        let model = AppModel(supportDir: support, services: services)
        model.loadSettings()
        model.refreshReader()
        return model
    }

    func wait(_ message: String = "Timed out", until done: @escaping () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), message)
    }
}

final class AutoEjectTests: ReaderTestCase {
    func testEjectsAfterTheLastCopy() async throws {
        let model = makeModel()
        model.autoEject = true
        model.add([try write("a.epub", "a"), try write("b.epub", "b")])
        try await wait { self.ejected > 0 }
        XCTAssertEqual(files("Reader"), ["a.epub", "b.epub"])
        XCTAssertEqual(ejected, 1)
        XCTAssertNil(model.readerURL)
        XCTAssertTrue(model.canDisconnect)
        connected = true
        model.refreshReader()
        XCTAssertFalse(model.canDisconnect)
    }

    func testStaysConnectedWhenTheOptionIsOff() async throws {
        let model = makeModel()
        model.add([try write("a.epub", "a")])
        try await wait { model.books.first?.state == .onReader && !model.copying }
        XCTAssertEqual(ejected, 0)
    }

    func testStaysConnectedWhenACopyFailed() async throws {
        try write("Support/Pending/bad.epub", "bad")
        try write("Support/Pending/bad.epub.loan.xml", "<invalid/>")
        connected = false
        let model = makeModel()
        model.autoEject = true
        model.add([try write("a.epub", "a")])
        connected = true
        model.refreshReader()
        try await wait { !model.copying && !model.books.contains { $0.state == .waitingForReader } }
        XCTAssertEqual(ejected, 0)
        XCTAssertNotNil(model.readerURL)
    }

    func testWaitsForARunningDownload() async throws {
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user)</user></activationInfo>")
        var finish = false
        services.tool = { name, arguments, stdin in
            while await MainActor.run(body: { !finish }) { try? await Task.sleep(nanoseconds: 10_000_000) }
            return await QueueTests.downloader(name, arguments, stdin)
        }
        let model = makeModel()
        model.autoEject = true
        model.add([try write("one.acsm", "ticket"), try write("a.epub", "a")])
        try await wait { model.books.contains { $0.state == .onReader } && !model.copying }
        XCTAssertEqual(ejected, 0)
        finish = true
        try await wait { self.ejected == 1 }
        XCTAssertEqual(files("Reader"), ["a.epub", "one.epub"])
    }
}

final class SentBookTests: ReaderTestCase {
    let ns = "http://ns.adobe.com/adept"
    let past = "2026-01-01T10:00:00Z"
    let future = "2099-01-01T10:00:00Z"
    /// The first 16 characters of the SHA-1 of "urn:uuid:abc", as libgourou names the loan file.
    let loanID = "8f7785b93990c569"

    /// Puts a borrowed book in Pending that is ready to go to the e-reader.
    func borrow(_ name: String, until: String) throws {
        let credentials = "<activationInfo xmlns=\"\(ns)\"><credentials><user>\(user)</user></credentials>"
        try write("Support/adept/activation.xml", credentials + """
        <licenseServices><licenseServiceInfo><licenseURL>service</licenseURL><certificate>cert</certificate></licenseServiceInfo></licenseServices></activationInfo>
        """)
        try write("Reader/.adobe-digital-editions/activation.xml",
                  credentials + "<activationToken><user>\(user)</user></activationToken></activationInfo>")
        try write("Support/Pending/\(name)", "borrowed")
        try write("Support/Pending/\(name).loan.xml", """
        <loanData xmlns="\(ns)"><licenseURL>service</licenseURL><loanToken><time>2026-01-01T09:00:00Z</time><user>\(user)</user>\
        <operatorURL>library</operatorURL><signature>c2ln</signature></loanToken>\
        <fulfillment>urn:uuid:abc</fulfillment><until>\(until)</until></loanData>
        """)
    }

    func copied(_ model: AppModel) async throws {
        try await wait { !model.copying && !model.books.contains { $0.state == .waitingForReader } }
        XCTAssertFalse(model.books.contains { if case .failed = $0.state { return true } else { return false } }, "\(model.books)")
    }

    func testShowsTheBooksOnTheConnectedReaderAfterARestart() async throws {
        let first = makeModel()
        first.add([try write("a.epub", "a"), try write("b.epub", "b")])
        try await copied(first)
        XCTAssertEqual(first.readerBooks.map(\.title).sorted(), ["a", "b"])
        XCTAssertNotNil(first.freeSpace)

        try FileManager.default.removeItem(at: reader.appendingPathComponent("b.epub"))
        let second = makeModel()
        XCTAssertEqual(second.readerBooks.map(\.title), ["a"], "A book that is gone from the e-reader does not show")

        services.volumeID = { _ in "another-kobo" }
        XCTAssertEqual(makeModel().readerBooks, [])
    }

    func testOnlyAnEndedLoanCanBeRemoved() async throws {
        try borrow("old.epub", until: past)
        try write("Support/Pending/bought.epub", "bought")
        let model = makeModel()
        try await copied(model)
        let old = try XCTUnwrap(model.readerBooks.first { $0.title == "old" })
        let bought = try XCTUnwrap(model.readerBooks.first { $0.title == "bought" })
        XCTAssertTrue(old.hasEnded())
        XCTAssertFalse(bought.hasEnded())
        model.removeEndedLoan(bought)
        XCTAssertEqual(files("Reader"), ["bought.epub", "old.epub"])
        model.removeEndedLoan(old)
        XCTAssertEqual(files("Reader"), ["bought.epub"])
        XCTAssertEqual(model.readerBooks.map(\.title), ["bought"])
        XCTAssertNil(model.readerBooksError)
    }

    func testCurrentLoanCannotBeRemoved() async throws {
        try borrow("new.epub", until: future)
        let model = makeModel()
        try await copied(model)
        model.removeEndedLoan(try XCTUnwrap(model.readerBooks.first))
        XCTAssertEqual(files("Reader"), ["new.epub"])
    }

    func testAChangedFileOnTheReaderIsNotRemoved() async throws {
        try borrow("old.epub", until: past)
        let model = makeModel()
        try await copied(model)
        try write("Reader/old.epub", "another book with this name")
        model.removeEndedLoan(try XCTUnwrap(model.readerBooks.first))
        XCTAssertEqual(files("Reader"), ["old.epub"])
        XCTAssertNotNil(model.readerBooksError)
    }

    func testReturnedLoanCountsAsEnded() async throws {
        try borrow("new.epub", until: future)
        try write("Support/adept/loans/\(loanID).xml",
                  "<loanToken><id>urn:uuid:abc</id><name>new</name><validity>\(future)</validity></loanToken>")
        services.tool = { _, _, _ in (0, "Loan successfully returned") }
        let model = makeModel()
        try await copied(model)
        XCTAssertEqual(model.readerBooks.first?.hasEnded(), false)
        model.returnLoan(try XCTUnwrap(model.loans.first))
        try await wait { model.returningLoan == nil }
        XCTAssertEqual(model.readerBooks.first?.hasEnded(), true)
    }

    func testSendAgainToAnotherReader() async throws {
        let first = makeModel()
        first.add([try write("a.epub", "a")])
        try await copied(first)
        first.refreshSent()
        XCTAssertEqual(first.sentCopies.first?.onReader, true)

        try FileManager.default.removeItem(at: reader.appendingPathComponent("a.epub"))
        services.volumeID = { _ in "new-kobo" }
        let second = makeModel()
        second.refreshSent()
        let copy = try XCTUnwrap(second.sentCopies.first)
        XCTAssertFalse(copy.onReader)
        second.sendAgain(copy)
        try await copied(second)
        XCTAssertEqual(files("Reader"), ["a.epub"])
        XCTAssertEqual(files("Support/Sent"), ["a.epub"], "The copy on the Mac must not get a double")
        XCTAssertEqual(second.sentCopies.first?.onReader, true)
    }

    func testLoanCannotBeSentAgain() async throws {
        try borrow("old.epub", until: past)
        let model = makeModel()
        try await copied(model)
        model.refreshSent()
        let copy = try XCTUnwrap(model.sentCopies.first)
        XCTAssertTrue(copy.isLoan)
        model.sendAgain(copy)
        XCTAssertEqual(files("Support/Pending"), [])
    }
}

final class NoticeTests: ReaderTestCase {
    var notices: [Notice] = []
    var reminders: [[Reminder]] = []

    override func setUp() async throws {
        try await super.setUp()
        services.notify = { [unowned self] in notices.append($0) }
        services.remind = { [unowned self] in reminders.append($0) }
        services.askToNotify = { true }
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user)</user></activationInfo>")
    }

    func testTellsAboutADownloadAndACopy() async throws {
        connected = false
        let model = makeModel()
        await model.setNotifications(true)
        model.add([try write("one.acsm", "ticket")])
        try await wait { self.notices.count == 1 }
        XCTAssertEqual(notices.last, Notice(title: "A book is ready", body: "Connect your e-reader to copy \"one\"."))

        connected = true
        model.refreshReader()
        try await wait { self.notices.count == 2 }
        XCTAssertEqual(notices.last, Notice(title: "Copied to your e-reader", body: "one"))
    }

    func testOneNoticeForManyCopiesAndTheEject() async throws {
        let model = makeModel()
        model.autoEject = true
        await model.setNotifications(true)
        model.add([try write("a.epub", "a"), try write("b.epub", "b")])
        try await wait { !model.copying && self.ejected == 1 }
        XCTAssertEqual(notices, [Notice(title: "Copied to your e-reader", body: "2 books. You can disconnect the e-reader.")])
    }

    func testTellsAboutAFailureButNotAboutACancel() async throws {
        services.tool = { _, arguments, _ in
            if arguments.last!.hasSuffix("bad.acsm") { return (1, "Could not resolve host") }
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return (15, "")
        }
        let model = makeModel()
        await model.setNotifications(true)
        model.add([try write("bad.acsm", "ticket")])
        try await wait { self.notices.count == 1 }
        XCTAssertEqual(notices.last, Notice(title: "Shelve could not add \"bad\"", body: "No internet connection."))
        model.add([try write("stalled.acsm", "ticket")])
        model.cancelDownload()
        try await wait { model.books.allSatisfy { $0.canRetry } }
        XCTAssertEqual(notices.count, 1)
    }

    func testSilentWhenOffOrRefused() async throws {
        services.askToNotify = { false }
        let model = makeModel()
        await model.setNotifications(true)
        XCTAssertFalse(model.notifications)
        XCTAssertNotNil(model.notificationError)
        model.add([try write("a.epub", "a")])
        try await wait { model.books.first?.state == .onReader && !model.copying }
        XCTAssertEqual(notices, [])
        XCTAssertFalse(makeModel().notifications)
    }

    func testRemindsTwoDaysBeforeALoanEnds() async throws {
        let format = ISO8601DateFormatter()
        let ends = try XCTUnwrap(format.date(from: "2099-01-10T10:00:00Z"))
        for (id, date) in [("later", ends), ("tomorrow", Date().addingTimeInterval(86_400))] {
            try write("Support/adept/loans/\(id).xml",
                      "<loanToken><id>1</id><name>\(id)</name><validity>\(format.string(from: date))</validity></loanToken>")
        }
        let model = makeModel()
        XCTAssertEqual(reminders, [])
        await model.setNotifications(true)
        XCTAssertEqual(reminders.last?.map(\.id), ["loan-later"], "The time for the other reminder is over")
        XCTAssertEqual(reminders.last?.first?.date, ends.addingTimeInterval(-2 * 86_400))
        XCTAssertTrue(makeModel().notifications, "The setting stays after a restart")
        await model.setNotifications(false)
        XCTAssertEqual(reminders.last, [])
    }
}

final class UpdateTests: ReaderTestCase {
    var requests = 0

    override func setUp() async throws {
        try await super.setUp()
        services.version = "0.4.0"
        services.latestVersion = { [unowned self] in
            await MainActor.run { requests += 1 }
            return "v0.5.0"
        }
    }

    func testVersionOrder() throws {
        let sorted = ["0.3.0-beta", "0.3.0", "0.3.1", "0.10.0", "1.0.0"].compactMap(AppVersion.init)
        XCTAssertEqual(sorted.count, 5)
        for (a, b) in zip(sorted, sorted.dropFirst()) { XCTAssertTrue(a < b, "\(a) < \(b)") }
        XCTAssertEqual(AppVersion("v0.3.0"), AppVersion("0.3.0"))
        XCTAssertNil(AppVersion("newest"))
        XCTAssertNil(AppVersion("1.0"))
    }

    func testAsksOnlyWhenOnAndOnceADay() async throws {
        let model = makeModel()
        await model.checkForUpdate()
        XCTAssertEqual(requests, 0, "The option is off, so there must be no request")
        await model.setCheckUpdates(true)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(model.newVersion, "0.5.0")

        let restarted = makeModel()
        XCTAssertEqual(restarted.newVersion, "0.5.0")
        await restarted.checkForUpdate()
        XCTAssertEqual(requests, 1)
        await restarted.checkForUpdate(now: Date().addingTimeInterval(90_000))
        XCTAssertEqual(requests, 2)

        await restarted.setCheckUpdates(false)
        XCTAssertNil(restarted.newVersion)
    }

    func testNoticeGoesAfterTheUpdate() async throws {
        await makeModel().setCheckUpdates(true)
        services.version = "0.5.0"
        XCTAssertNil(makeModel().newVersion)
    }

    func testFailedRequestIsTriedAgain() async throws {
        services.latestVersion = { [unowned self] in
            await MainActor.run { requests += 1 }
            throw URLError(.notConnectedToInternet)
        }
        let model = makeModel()
        await model.setCheckUpdates(true)
        await model.checkForUpdate()
        XCTAssertEqual(requests, 2)
        XCTAssertNil(model.newVersion)
    }

    func testReadsTheReplyOfGitHub() throws {
        XCTAssertEqual(try Updates.version(in: Data(#"{"tag_name": "v0.5.0", "name": "x"}"#.utf8), status: 200), "v0.5.0")
        XCTAssertNil(try Updates.version(in: Data(), status: 404), "There is no full release yet")
        XCTAssertThrowsError(try Updates.version(in: Data(), status: 500))
    }
}

final class ProblemReportTests: ReaderTestCase {
    func testReportHelpsWithoutAccountData() async throws {
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user)</user></activationInfo>")
        try write("Reader/.kobo/version", "N418SECRET99,4.1.15,4.38.21908,4.1.15,4.1.15,00000000-0000-0000-0000-000000000388")
        try write("Reader/.adobe-digital-editions/activation.xml",
                  "<activationInfo><user>\(user)</user><loanToken>a</loanToken><adept:loanToken>b</adept:loanToken></activationInfo>")
        services.version = "0.5.0-beta"
        services.tool = { _, _, _ in
            (1, "Exception code : 0x500b\nMessage : E_ADEPT_NO_TOKEN http://user.example.com/a?id=77 jan@example.com \(NSHomeDirectory())/x \("urn:uuid:11111111-2222-3333-4444-555555555555") Secret title")
        }
        let model = makeModel()
        model.add([try write("one.acsm", "<dc:title>Secret title</dc:title>")])
        try await wait { model.books.first?.canRetry == true }
        let report = model.problemReport()
        for part in ["Shelve 0.5.0-beta", "Kobo", "model code 388", "firmware 4.38.21908", "same Adobe ID", "2 loan tokens",
                     "Download", "E_ADEPT_NO_TOKEN", "0x500b"] {
            XCTAssertTrue(report.contains(part), "\(part) is missing in:\n\(report)")
        }
        for secret in ["N418", "SECRET", "example.com", "jan@", "id=77", NSHomeDirectory(), NSUserName(), "11111111", "Secret title"] {
            XCTAssertFalse(report.contains(secret), "\(secret) is in:\n\(report)")
        }
    }

    func testReportWithoutAReaderOrAnError() async throws {
        connected = false
        let report = makeModel().problemReport()
        XCTAssertTrue(report.contains("E-reader: not connected"))
        XCTAssertTrue(report.contains("Last error: none"))
        XCTAssertTrue(report.contains("Registration of this Mac: none"))
    }

    func testReportTellsWhichKeysThisMacHas() async throws {
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user)</user></activationInfo>")
        XCTAssertTrue(makeModel().problemReport().contains("Registration of this Mac: Adobe keys only"))
        try write("Support/adept/activation.xml", "<activationInfo><pkcs12 ofByteBooks=\"true\">a</pkcs12></activationInfo>")
        XCTAssertTrue(makeModel().problemReport().contains("Registration of this Mac: ByteBooks and Adobe keys"))
    }

    func testReportDoesNotShowAnotherAdobeID() async throws {
        try write("Support/adept/activation.xml", "<activationInfo><user>\(user)</user></activationInfo>")
        try write("Reader/.adobe-digital-editions/activation.xml", "<user>urn:uuid:deadbeef-2222-3333-4444-555555555555</user>")
        let report = makeModel().problemReport()
        XCTAssertTrue(report.contains("a different Adobe ID"))
        XCTAssertFalse(report.contains("deadbeef"))
    }
}
