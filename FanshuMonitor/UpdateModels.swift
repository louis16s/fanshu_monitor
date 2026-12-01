import Foundation

nonisolated enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate
    case updateAvailable(latestVersion: String, publishedAt: String?, downloadURL: URL, releaseNotes: String?)
    case failed(String)

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }
}

nonisolated struct GitHubRelease: Decodable {
    let tagName: String
    let htmlURL: URL
    let publishedAt: String?
    let name: String?
    let body: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case name, body
    }
}

nonisolated struct GitHubErrorResponse: Decodable {
    let message: String?
}
