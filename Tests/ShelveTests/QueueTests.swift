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
