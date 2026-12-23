import CryptoKit
import Foundation

/// A book that the app copied to an e-reader.
struct SentBook: Codable, Identifiable, Equatable {
    var id = UUID()
    let title: String
    /// The volume ID of the e-reader.
    let reader: String
    /// The place of the book, relative to the top folder of the e-reader.
    let path: String
    let size: Int
    /// The file name of the copy in the Sent folder.
    var copy: String?
    let isLoan: Bool
    /// The ID of the loan, equal to `Loan.id`.
    var loan: String?
    var ends: Date?

    func hasEnded(_ now: Date = Date()) -> Bool { ends.map { $0 < now } ?? false }
}

/// A file in the Sent folder.
struct SentCopy: Identifiable, Equatable {
    let url: URL
    let bytes: Int
    /// A loan needs a new .acsm file. Its copy alone does not open.
    let isLoan: Bool
    /// True if this book is on the connected e-reader.
    let onReader: Bool
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

/// What the signed loan data of a book says about the loan.
struct LoanInfo {
    let id: String?
    let ends: Date?

    init?(record: URL) {
        guard let data = try? Data(contentsOf: record),
              let root = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever).rootElement() else { return nil }
        func text(_ name: String) -> String? {
            root.elements(forLocalName: name, uri: root.uri).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // libgourou names a loan file with the first 16 characters of this hash.
        id = text("fulfillment").map {
            String(Insecure.SHA1.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
        }
        ends = text("until").flatMap { ISO8601DateFormatter().date(from: $0) }
    }
}

/// The list of all sent books, in one JSON file.
struct SentBookStore {
    let file: URL

    func load() -> [SentBook] {
        (try? JSONDecoder().decode([SentBook].self, from: Data(contentsOf: file))) ?? []
    }

    func save(_ books: [SentBook]) {
        try? JSONEncoder().encode(books).write(to: file, options: .atomic)
    }
}
