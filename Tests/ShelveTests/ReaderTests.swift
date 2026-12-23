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
