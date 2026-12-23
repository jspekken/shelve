import CryptoKit
import Foundation

private let adeptNamespace = "http://ns.adobe.com/adept"

private extension XMLElement {
    func elements(_ name: String) -> [XMLElement] {
        elements(forLocalName: name, uri: adeptNamespace)
    }

    func value(_ name: String) throws -> String {
        let matches = elements(name)
        guard matches.count == 1, let text = matches.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { throw LoanSync.Failure.invalid }
        return text
    }
}

/// A signed snapshot covers all the user's active loans from one operator.
/// Never rebuild it from the abbreviated XML used by adept_loan_mgt.
enum LoanSync {
    enum Failure: LocalizedError {
        case invalid, account, service, changed, unsupported

        var errorDescription: String? {
            switch self {
            case .invalid: return "The loan or Adobe authorization data is incomplete. Download the loan again or use Adobe Digital Editions."
            case .account: return "This loan and the reader must use the same Adobe ID. Connect the matching reader."
            case .service: return "The license service for this loan is missing. Download the loan again."
            case .changed: return "The reader's authorization changed during transfer. Please retry."
            case .unsupported: return "Shelve cannot update loans on this reader. Use Adobe Digital Editions."
            }
        }
    }

    private static func document(_ data: Data, root: String) throws -> XMLDocument {
        let doc = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
        guard doc.dtd == nil, doc.rootElement()?.localName == root,
              doc.rootElement()?.uri == adeptNamespace else { throw Failure.invalid }
        return doc
    }

    private static func account(_ root: XMLElement) throws -> String {
        guard root.elements("credentials").count == 1, let credentials = root.elements("credentials").first
        else { throw Failure.account }
        let user = try credentials.value("user")
        guard user.hasPrefix("urn:uuid:"), UUID(uuidString: String(user.dropFirst(9))) != nil else { throw Failure.account }
        return user
    }

    private static func time(_ token: XMLElement) throws -> Date {
        let text = try token.value("time")
        let format = ISO8601DateFormatter()
        if let date = format.date(from: text) { return date }
        format.formatOptions.insert(.withFractionalSeconds)
        guard let date = format.date(from: text) else { throw Failure.invalid }
        return date
    }

    private struct Snapshot {
        let document: XMLDocument
        let token: XMLElement
        let provider: String
        let date: Date
        let service: String

        init(_ data: Data, user: String) throws {
            document = try LoanSync.document(data, root: "loanData")
            guard let root = document.rootElement(), root.elements("loanToken").count == 1,
                  let node = root.elements("loanToken").first else { throw Failure.invalid }
            guard try node.value("user") == user else { throw Failure.account }
            _ = try node.value("signature")
            token = node
            provider = try node.value("operatorURL")
            date = try time(node)
            service = try root.value("licenseURL")
        }
    }

    /// Keep a private copy even after sending the book. A pending transfer may
    /// be retried after another loan from the same operator has been fulfilled.
    static func remember(_ data: Data, in adept: URL) throws {
        let mac = try document(Data(contentsOf: adept.appendingPathComponent("activation.xml")), root: "activationInfo")
        guard let root = mac.rootElement() else { throw Failure.invalid }
        let user = try account(root)
        let loan = try Snapshot(data, user: user)
        let url = cache(loan.provider, in: adept)
        if let previous = try? Snapshot(Data(contentsOf: url), user: user), previous.date >= loan.date { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
    }

    private static func cache(_ provider: String, in adept: URL) -> URL {
        let name = SHA256.hash(data: Data(provider.utf8)).map { String(format: "%02x", $0) }.joined()
        return adept.appendingPathComponent("LoanTokens/\(name).xml")
    }

    /// Saves the authorization of the e-reader as it was before Shelve changed it.
    /// The activation token names the file, so each registration has one backup.
    private static func backUp(_ original: Data, token: XMLElement, in adept: URL) throws {
        let fm = FileManager.default
        let dir = adept.appendingPathComponent("ReaderBackups", isDirectory: true)
        let name = SHA256.hash(data: Data(token.xmlString.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = dir.appendingPathComponent("\(name).xml")
        guard !fm.fileExists(atPath: url.path) else { return }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard fm.createFile(atPath: url.path, contents: original, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
    }

    static func sync(_ data: Data, adept: URL, activation: URL) throws {
        let mac = try document(Data(contentsOf: adept.appendingPathComponent("activation.xml")), root: "activationInfo")
        guard let source = mac.rootElement() else { throw Failure.invalid }
        let user = try account(source)
        let loan = try Snapshot(data, user: user)
        let latest = try? Snapshot(Data(contentsOf: cache(loan.provider, in: adept)), user: user)
        let selected = latest.flatMap { $0.provider == loan.provider && $0.date > loan.date ? $0 : nil } ?? loan

        // A reader must already be authorized. Never follow links to a file off the device.
        for path in [activation.deletingLastPathComponent(), activation] {
            guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure.invalid }
        }
        let original = try Data(contentsOf: activation)
        let device = try document(original, root: "activationInfo")
        guard let root = device.rootElement(), try account(root) == user,
              root.elements("activationToken").count == 1, let registration = root.elements("activationToken").first,
              try registration.value("user") == user else { throw Failure.account }

        let old = try root.elements("loanToken").filter { try $0.value("operatorURL") == loan.provider }
        guard old.count <= 1 else { throw Failure.invalid }
        var update = true
        if let previous = old.first {
            guard try previous.value("user") == user else { throw Failure.account }
            update = try time(previous) < selected.date
        }
        if update {
            old.first?.detach()
            guard let copy = selected.token.copy() as? XMLElement else { throw Failure.invalid }
            if copy.namespace(forPrefix: "") == nil {
                copy.addNamespace(XMLNode.namespace(withName: "", stringValue: adeptNamespace) as! XMLNode)
            }
            root.addChild(copy)
        }

        // Copy only the matching public service entry. Keep credentials, the
        // device activation token and data belonging to other providers intact.
        let services = root.elements("licenseServices")
        guard services.count <= 1 else { throw Failure.invalid }
        let entries = services.first?.elements("licenseServiceInfo") ?? []
        let hasService = entries.contains { (try? $0.value("licenseURL")) == loan.service }
        if !hasService {
            let available = source.elements("licenseServices").flatMap { $0.elements("licenseServiceInfo") }
            guard let entry = available.first(where: { (try? $0.value("licenseURL")) == loan.service })
            else { throw Failure.service }
            let certificate = try entry.value("certificate")
            let container = services.first ?? XMLElement(name: "licenseServices", uri: adeptNamespace)
            if services.isEmpty { root.addChild(container) }
            let info = XMLElement(name: "licenseServiceInfo", uri: adeptNamespace)
            for (name, value) in [("licenseURL", loan.service), ("certificate", certificate)] {
                let element = XMLElement(name: name)
                element.stringValue = value
                info.addChild(element)
            }
            container.addChild(info)
        }
        guard update || !hasService else { return }
        try backUp(original, token: registration, in: adept)
        let result = device.xmlData(options: [.nodePreserveWhitespace])
        let checked = try document(result, root: "activationInfo")
        guard let check = checked.rootElement(), try account(check) == user,
              check.elements("loanToken").count == root.elements("loanToken").count,
              try Data(contentsOf: activation) == original else { throw Failure.changed }
        try result.write(to: activation, options: .atomic)
    }
}
