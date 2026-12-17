import XCTest
@testable import Shelve

@MainActor
final class TransferTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var reader: URL { root.appendingPathComponent("Reader") }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func connected() throws -> AppModel {
        try FileManager.default.createDirectory(at: reader, withIntermediateDirectories: true)
        let model = AppModel(supportDir: root)
        model.readerURL = reader
        model.reader = SupportedDevice.all[0]
        return model
    }

    func sample(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func finish(_ model: AppModel) async throws {
        for _ in 0..<500 where model.copying { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.copying)
    }

    func testArrivalsDuringCopy() async throws {
        let model = try connected()
        model.add([try sample("a.epub", "first")])
        model.add([try sample("b.pdf", "second")])
        try await finish(model)
        XCTAssertEqual(model.books.map(\.state), [.onReader, .onReader])
        XCTAssertEqual(try String(contentsOf: reader.appendingPathComponent("b.pdf")), "second")
    }

    func testFilenameCollisionsKeepBothBooksAndExistingCopy() async throws {
        let model = try connected()
        let existing = try sample("Reader/book.epub", "existing")
        model.add([try sample("a/book.epub", "one"), try sample("b/book.epub", "two")])
        try await finish(model)
        XCTAssertEqual(model.books.map(\.state), [.onReader, .onReader])
        XCTAssertEqual(try String(contentsOf: existing), "existing")
        for dir in [reader, model.sentDir] {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let texts = try files.map { try String(contentsOf: $0) }
            XCTAssertTrue(texts.contains("one") && texts.contains("two"))
        }
    }

    func testCopyFailureIsVisibleAndRecoverable() async throws {
        let model = try connected()
        model.readerURL = root.appendingPathComponent("missing")
        model.add([try sample("input.pdf", "book")])
        try await finish(model)
        guard case .failed(let reason) = model.books.first?.state else { return XCTFail("No copy error") }
        XCTAssertFalse(reason.isEmpty)
        let reopened = AppModel(supportDir: root)
        XCTAssertEqual(reopened.books.map(\.state), [.waitingForReader])
        model.readerURL = reader
        model.retry(try XCTUnwrap(model.books.first))
        try await finish(model)
        XCTAssertEqual(model.books.map(\.state), [.onReader])
        XCTAssertEqual(try String(contentsOf: reader.appendingPathComponent("input.pdf")), "book")
    }

    func testLoanReturnUsesFilenameAndDecodesTitle() async throws {
        _ = try sample("adept/loans/1234567890abcdef.xml", "<loanToken><id>urn:uuid:abc</id><name>A &amp; B</name></loanToken>")
        let loan = try XCTUnwrap(AppModel(supportDir: root).loans.first)
        XCTAssertEqual(loan.id, "1234567890abcdef")
        XCTAssertEqual(loan.title, "A & B")
    }
}
