import Foundation

struct QuotaWarningSettings: Codable {
    var threshold: Int = 15
    var statusOnly: Bool = false
    var messagesEnabled: Bool = true

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tally/quota-warning.json")
    }

    static func load() -> Self {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              (0...15).contains(value.threshold) else { return Self() }
        return value
    }

    func save() throws {
        guard (0...15).contains(threshold) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }

    init(threshold: Int = 15, statusOnly: Bool = false, messagesEnabled: Bool = true) {
        self.threshold = threshold
        self.statusOnly = statusOnly
        self.messagesEnabled = messagesEnabled
    }

    private enum CodingKeys: String, CodingKey { case threshold, statusOnly, messagesEnabled }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? 15
        statusOnly = try c.decodeIfPresent(Bool.self, forKey: .statusOnly) ?? false
        messagesEnabled = try c.decodeIfPresent(Bool.self, forKey: .messagesEnabled) ?? true
    }
}
