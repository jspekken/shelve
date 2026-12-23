import XCTest
@testable import Shelve

@MainActor
final class LoanSyncTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let ns = "http://ns.adobe.com/adept"
    let user = "urn:uuid:11111111-2222-3333-4444-555555555555"
    var reader: URL { root.appendingPathComponent("Reader") }
    var activation: URL { reader.appendingPathComponent(".adobe-digital-editions/activation.xml") }
    var pending: URL { root.appendingPathComponent("Pending/book.epub") }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func token(_ provider: String, _ date: String, loans: String = "<loan>book</loan>") -> String {
        """
        <loanToken><time>\(date)</time><user>\(user)</user><operatorURL>\(provider)</operatorURL>\(loans)<signature>c2ln</signature></loanToken>
        """
    }

    func setupFiles(extra: String = "") throws {
        let start = """
        <activationInfo xmlns="\(ns)" xmlns:a="\(ns)"><a:credentials><a:user>\(user)</a:user></a:credentials>
        """
        try write(start + """
        <a:licenseServices><a:licenseServiceInfo><a:licenseURL>service</a:licenseURL><a:certificate>cert</a:certificate></a:licenseServiceInfo></a:licenseServices>
        <a:privateLicenseKey>MAC-ONLY</a:privateLicenseKey></activationInfo>
        """, to: root.appendingPathComponent("adept/activation.xml"))
        try write(start + """
        <activationToken><user>\(user)</user><device>original</device></activationToken>\(extra)</activationInfo>
        """, to: activation)
        try write("ebook", to: pending)
        try write("""
        <loanData xmlns="\(ns)"><licenseURL>service</licenseURL>\(token("provider", "2026-10-10T12:00:00.500Z"))</loanData>
        """, to: pending.appendingPathExtension("loan.xml"))
    }

    func send() async throws -> Book.State {
        let model = AppModel(supportDir: root)
        model.readerURL = reader
        model.reader = SupportedDevice.all[0]
        model.copyToReader()
        for _ in 0..<500 where model.copying { try await Task.sleep(nanoseconds: 10_000_000) }
        return try XCTUnwrap(model.books.first { $0.title == "book" }).state
    }

    func testRestoredLoanUpdatesOnlyMatchingProvider() async throws {
        try setupFiles(extra: token("other", "2026-01-01T10:00:00Z") +
                       token("provider", "2026-10-10T13:00:00+02:00", loans: "<loan>older</loan>") +
                       "<licenseServices><licenseServiceInfo><licenseURL>old</licenseURL></licenseServiceInfo></licenseServices>")
        let status = try await send()
        XCTAssertEqual(status, .onReader)
        let xml = try String(contentsOf: activation)
        XCTAssertTrue(xml.contains("<loan>book</loan>"))
        XCTAssertTrue(xml.contains("<signature>c2ln</signature>"))
        XCTAssertTrue(xml.contains("<operatorURL>other</operatorURL>"))
        XCTAssertFalse(xml.contains("<loan>older</loan>"))
        XCTAssertTrue(xml.contains("<device>original</device>"))
        XCTAssertTrue(xml.contains("<licenseURL>old</licenseURL>"))
        XCTAssertTrue(xml.contains("<licenseURL>service</licenseURL>"))
        XCTAssertTrue(xml.contains("<certificate>cert</certificate>"))
        XCTAssertFalse(xml.contains("MAC-ONLY"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.appendingPathExtension("loan.xml").path))
    }

    func testNewerReaderTokenIsKept() async throws {
        try setupFiles(extra: token("provider", "2026-10-10T11:00:00-03:00", loans: "<loan>book</loan><loan>new</loan>"))
        let status = try await send()
        XCTAssertEqual(status, .onReader)
        let xml = try String(contentsOf: activation)
        XCTAssertTrue(xml.contains("<loan>new</loan>"))
        XCTAssertEqual(xml.components(separatedBy: "<loanToken>").count, 2)
        XCTAssertTrue(xml.contains("<certificate>cert</certificate>"))
    }

    func testMismatchedReaderRefusedEvenIfOtherTextMentionsUser() async throws {
        try setupFiles()
        let xml = try String(contentsOf: activation).replacingOccurrences(of: user, with: "urn:uuid:deadbeef") + "<!-- \(user) -->"
        try write(xml, to: activation)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Accepted different reader account") }
        XCTAssertEqual(try String(contentsOf: activation), xml)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reader.appendingPathComponent("book.epub").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
    }

    func testInvalidLoanDoesNotChangeReader() async throws {
        try setupFiles()
        try write("<loanData/>", to: pending.appendingPathExtension("loan.xml"))
        let before = try Data(contentsOf: activation)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Invalid token accepted") }
        XCTAssertEqual(try Data(contentsOf: activation), before)
    }
}

extension LoanSyncTests {
    func testStageRetainsLatestSnapshotAndSyncIsIdempotent() async throws {
        try setupFiles()
        let folder = root.appendingPathComponent("download")
        let adept = root.appendingPathComponent("adept")
        let record = pending.appendingPathExtension("loan.xml")
        let older = try Data(contentsOf: record)
        let newer = try String(contentsOf: record)
            .replacingOccurrences(of: "12:00:00.500Z", with: "12:00:00.750Z")
            .replacingOccurrences(of: "<loan>book</loan>", with: "<loan>book</loan><loan>second</loan>")
        try write(newer, to: folder.appendingPathComponent("loan.xml"))
        let file = folder.appendingPathComponent("book.epub")
        try write("second", to: file)
        let staged = try BookTransfer.stage(file, pending: pending.deletingLastPathComponent(), adept: adept)
        XCTAssertNotEqual(staged, pending)
        XCTAssertEqual(try String(contentsOf: staged.appendingPathExtension("loan.xml")), newer)
        try LoanSync.remember(older, in: adept)
        try LoanSync.sync(older, adept: adept, activation: activation)
        let first = try String(contentsOf: activation)
        XCTAssertTrue(first.contains("<loan>second</loan>"))
        let modified = try activation.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        try LoanSync.sync(older, adept: adept, activation: activation)
        XCTAssertEqual(try String(contentsOf: activation), first)
        let after = try activation.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        XCTAssertTrue(modified?.isEqual(after) == true)
    }

    func testMissingServiceLeavesAuthorizationUnchanged() async throws {
        try setupFiles()
        let mac = root.appendingPathComponent("adept/activation.xml")
        try write(try String(contentsOf: mac).replacingOccurrences(of: ">service<", with: ">unknown<"), to: mac)
        let before = try Data(contentsOf: activation)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Missing license service accepted") }
        XCTAssertEqual(try Data(contentsOf: activation), before)
    }

    func testSymlinkToAnotherAuthorizationIsRefused() async throws {
        try setupFiles()
        let other = root.appendingPathComponent("unrelated.xml")
        try FileManager.default.moveItem(at: activation, to: other)
        try FileManager.default.createSymbolicLink(at: activation, withDestinationURL: other)
        let before = try Data(contentsOf: other)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Followed a symlink") }
        XCTAssertEqual(try Data(contentsOf: other), before)
    }

    func testWrongTokenUserRefused() async throws {
        try setupFiles()
        let file = pending.appendingPathExtension("loan.xml")
        try write(try String(contentsOf: file).replacingOccurrences(of: user, with: "urn:uuid:deadbeef"), to: file)
        let before = try Data(contentsOf: activation)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Wrong user accepted") }
        XCTAssertEqual(try Data(contentsOf: activation), before)
    }
}

extension LoanSyncTests {
    func testPlainDownloadSkipsLoanDataAndWorksWithoutAuthorization() async throws {
        let model = AppModel(supportDir: root)
        let epub = root.appendingPathComponent("download/book.epub")
        try write("purchase", to: epub)
        try FileManager.default.createDirectory(at: reader, withIntermediateDirectories: true)
        let staged = try BookTransfer.stage(epub, pending: pending.deletingLastPathComponent(), adept: root.appendingPathComponent("adept"))
        try BookTransfer.send(staged, to: reader, reader: SupportedDevice.all[0], adept: root.appendingPathComponent("adept"), sent: model.sentDir)
        XCTAssertEqual(try String(contentsOf: reader.appendingPathComponent("book.epub")), "purchase")
        XCTAssertFalse(FileManager.default.fileExists(atPath: activation.path))
    }

    func testLoanRecordIsPrivate() async throws {
        try setupFiles()
        let folder = root.appendingPathComponent("download")
        let record = pending.appendingPathExtension("loan.xml")
        try write(try String(contentsOf: record), to: folder.appendingPathComponent("loan.xml"))
        let file = folder.appendingPathComponent("second.epub")
        try write("ebook", to: file)
        let staged = try BookTransfer.stage(file, pending: pending.deletingLastPathComponent(), adept: root.appendingPathComponent("adept"))
        let attributes = try FileManager.default.attributesOfItem(atPath: staged.appendingPathExtension("loan.xml").path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }
}

extension LoanSyncTests {
    var backups: URL { root.appendingPathComponent("adept/ReaderBackups") }

    func testFirstChangeSavesTheReaderAuthorization() async throws {
        try setupFiles()
        let original = try Data(contentsOf: activation)
        let first = try await send()
        XCTAssertEqual(first, .onReader)

        // A later loan changes the e-reader again. The backup stays the original.
        try write("ebook", to: pending)
        try write("""
        <loanData xmlns="\(ns)"><licenseURL>service</licenseURL>\(token("provider", "2026-11-10T12:00:00Z", loans: "<loan>later</loan>"))</loanData>
        """, to: pending.appendingPathExtension("loan.xml"))
        let second = try await send()
        XCTAssertEqual(second, .onReader)
        XCTAssertTrue(try String(contentsOf: activation).contains("<loan>later</loan>"))

        let files = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(files.first)), original)
        let attributes = try FileManager.default.attributesOfItem(atPath: try XCTUnwrap(files.first).path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testReaderDoesNotChangeWithoutABackup() async throws {
        try setupFiles()
        try write("a file in the place of the folder", to: backups)
        let before = try Data(contentsOf: activation)
        let status = try await send()
        guard case .failed = status else { return XCTFail("Changed the e-reader without a backup") }
        XCTAssertEqual(try Data(contentsOf: activation), before)
    }
}
