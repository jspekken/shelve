import Foundation

enum BookTransfer {
    static func available(_ preferred: URL) -> URL {
        var url = preferred
        let stem = preferred.deletingPathExtension().lastPathComponent
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) ||
                FileManager.default.fileExists(atPath: url.appendingPathExtension("loan.xml").path) {
            url = preferred.deletingLastPathComponent()
                .appendingPathComponent("\(stem) (\(n)).\(preferred.pathExtension)")
            n += 1
        }
        return url
    }

    /// Publish the book to Pending only once its loan data is ready.
    static func stage(_ produced: URL, pending: URL, adept: URL) throws -> URL {
        let target = available(pending.appendingPathComponent(produced.lastPathComponent))
        let loan = produced.deletingLastPathComponent().appendingPathComponent("loan.xml")
        let record = target.appendingPathExtension("loan.xml")
        if FileManager.default.fileExists(atPath: loan.path) {
            let data = try Data(contentsOf: loan)
            try LoanSync.remember(data, in: adept)
            guard FileManager.default.createFile(atPath: record.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        }
        do {
            try FileManager.default.moveItem(at: produced, to: target)
        } catch {
            try? FileManager.default.removeItem(at: record)
            throw error
        }
        return target
    }

    struct Receipt {
        let destination: URL
        let copy: URL
        let isLoan: Bool
        let loan: LoanInfo?
    }

    @discardableResult
    static func send(_ file: URL, to volume: URL, reader: SupportedDevice, adept: URL, sent: URL) throws -> Receipt {
        let fm = FileManager.default
        let folder = reader.bookFolders
            .map { volume.appendingPathComponent($0, isDirectory: true) }
            .first { fm.fileExists(atPath: $0.path) } ?? volume
        let record = file.appendingPathExtension("loan.xml")
        let hasLoan = fm.fileExists(atPath: record.path)
        let staging = folder.appendingPathComponent(".shelve-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: file, to: staging)
        if hasLoan {
            guard let path = reader.activationPath else { throw LoanSync.Failure.unsupported }
            try LoanSync.sync(Data(contentsOf: record), adept: adept, activation: volume.appendingPathComponent(path))
        }
        let destination = available(folder.appendingPathComponent(file.lastPathComponent))
        try fm.moveItem(at: staging, to: destination)
        // A book that the user sends again already has a copy in the Sent folder.
        var copy = sent.appendingPathComponent(file.lastPathComponent)
        if fm.contentsEqual(atPath: file.path, andPath: copy.path) {
            try fm.removeItem(at: file)
        } else {
            copy = available(copy)
            try fm.moveItem(at: file, to: copy)
        }
        let loan = hasLoan ? LoanInfo(record: record) : nil
        if hasLoan { try? fm.removeItem(at: record) }
        return Receipt(destination: destination, copy: copy, isLoan: hasLoan, loan: loan)
    }
}
