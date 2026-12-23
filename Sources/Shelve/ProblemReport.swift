import Foundation

/// The last error, for the problem report.
struct ErrorNote {
    let step: String
    let message: String
    /// Error codes of Adobe and libgourou, such as E_ADEPT_REQUEST_EXPIRED.
    let codes: [String]

    /// Removes account data, links and the title of the book from the message.
    init(step: String, message: String, output: String, title: String?) {
        self.step = step
        var text = message
        if let title, !title.isEmpty { text = text.replacingOccurrences(of: title, with: "(book)") }
        text = text.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        for (pattern, name) in [(#"[a-z]+://\S+"#, "(link)"),
                                (#"\S+@\S+"#, "(email)"),
                                (#"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"#, "(id)"),
                                (#"/(Users|Volumes)/[^/\s"”]+"#, "(folder)")] {
            text = text.replacingOccurrences(of: pattern, with: name, options: .regularExpression)
        }
        self.message = text
        var found: [String] = []
        for code in Self.matches(#"\bE_[A-Z0-9_]+|\b0x[0-9a-fA-F]{4}\b"#, in: output) where !found.contains(code) {
            found.append(code)
        }
        codes = found
    }

    static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
}

/// Facts about the connected e-reader that identify the model, but not the user.
enum ReaderFacts {
    /// `.kobo/version` is a line with commas. The first field is the serial
    /// number, so the app uses only the firmware and the model code.
    static func kobo(_ volume: URL) -> String? {
        guard let line = try? String(contentsOf: volume.appendingPathComponent(".kobo/version"), encoding: .utf8) else { return nil }
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ",")
        guard fields.count >= 4 else { return nil }
        let model = fields.last.flatMap { $0.range(of: #"^[0-]+[0-9]{3}$"#, options: .regularExpression) == nil ? nil : $0.suffix(3) }
        let firmware = fields[2].range(of: #"^[0-9.]+$"#, options: .regularExpression) == nil ? nil : fields[2]
        return "model code \(model ?? "unknown"), firmware \(firmware ?? "unknown")"
    }

    static func authorization(_ volume: URL, _ device: SupportedDevice, macUser: String?) -> String {
        guard let path = device.activationPath else { return "not visible on this e-reader" }
        guard let text = try? String(contentsOf: volume.appendingPathComponent(path), encoding: .utf8), !text.isEmpty else { return "none" }
        let tokens = ErrorNote.matches(#"<(\w+:)?loanToken[\s>]"#, in: text).count
        let match = macUser.map { text.contains($0) ? "same Adobe ID as this Mac" : "a different Adobe ID" } ?? "this Mac has no registration"
        return "\(match), \(tokens) loan tokens"
    }
}
