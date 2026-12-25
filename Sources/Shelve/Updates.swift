import Foundation

/// A version such as "0.4.0" or "0.4.0-beta". A version with a suffix comes before the same one without it.
struct AppVersion: Comparable {
    let numbers: [Int]
    let isPreRelease: Bool

    init?(_ text: String) {
        let parts = text.drop { $0 == "v" }.split(separator: "-", maxSplits: 1)
        numbers = (parts.first ?? "").split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        isPreRelease = parts.count > 1
        guard numbers.count == 3 else { return nil }
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        a.numbers == b.numbers ? a.isPreRelease && !b.isPreRelease : a.numbers.lexicographicallyPrecedes(b.numbers)
    }
}

/// The new owner of the Adobe servers for ebooks.
enum ByteBooks {
    static let register = URL(string: "https://dtsbytebooks.com/register")!
}

enum Updates {
    static let page = URL(string: "https://github.com/jspekken/shelve/releases/latest")!
    static let issues = URL(string: "https://github.com/jspekken/shelve/issues")!
    private static let api = URL(string: "https://api.github.com/repos/jspekken/shelve/releases/latest")!

    /// The newest full release on GitHub. The request contains no data about the user.
    static func latest() async throws -> String? {
        var request = URLRequest(url: api, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Shelve", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return try version(in: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Nil if the project has no full release.
    static func version(in data: Data, status: Int) throws -> String? {
        struct Release: Decodable { let tag_name: String }
        switch status {
        case 200: return try JSONDecoder().decode(Release.self, from: data).tag_name
        case 404: return nil
        default: throw URLError(.badServerResponse)
        }
    }
}
