// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct Drama: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let title: String
    let coverURL: String
    let summary: String
    let episodeCount: Int
    var firstEpisodeID: String? = nil
}

struct Episode: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let index: Int
    let title: String
}

/// One entry of the cast list from the upstream detail payload (`video_data.celebrities`).
struct CastMember: Identifiable, Hashable, Sendable {
    var id: String { celebrityID.isEmpty ? nickname : celebrityID }
    let celebrityID: String
    let nickname: String
    let roleName: String
    let avatarURL: String
    let intro: String
}

struct DramaDetail: Sendable {
    let drama: Drama
    let episodes: [Episode]
    /// Empty when the platform returns no cast data (also true for the web fallback).
    var cast: [CastMember] = []
    var topicTags: [String] = []
}

struct RecommendationCursor: Equatable, Sendable {
    let deviceID: String
    let cellID: String
    var sessionID: String
    let showType: Int
    let template: Int
    var offset: Int = 0
}

struct DramaPage: Sendable {
    let dramas: [Drama]
    let hasMore: Bool
    let nextOffset: Int
    var nextCursor: RecommendationCursor? = nil
}

enum WebEpisodeDuration: Equatable, Sendable {
    case declared(Double)
    case unlisted
}

struct VideoTrack: Sendable {
    static let prefersHDKey = "playback.prefersHD"
    let url: URL
    let spadeA: String
    let encrypted: Bool
    let definition: String
    var backupURLs: [URL] = []
    var expiresAt: Date? = nil
    /// Only website tracks need to distinguish a full episode from a preview.
    var expectedDuration: WebEpisodeDuration? = nil
    /// Compatible sizes advertised by the selected response, before address/key validation.
    var candidateShortSides: [Int] = []
}

extension VideoTrack {
    var playbackExpiry: Date? {
        let urlExpirations = ([url] + backupURLs).flatMap { url in
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap { item -> Date? in
                guard ["expires", "expire", "x-expires"].contains(item.name.lowercased()),
                      let value = item.value.flatMap(Double.init), value.isFinite, value >= 1_000_000_000 else { return nil }
                return Date(timeIntervalSince1970: value)
            }
        }
        return (urlExpirations + [expiresAt].compactMap { $0 }).min()?.addingTimeInterval(-60)
    }

    func prefetchDeadline(now: Date = Date()) -> Date {
        min(now.addingTimeInterval(90), playbackExpiry ?? .distantFuture)
    }

    func preferringRoute(_ route: String?) -> VideoTrack {
        guard let route, url.host?.lowercased() != route,
              let index = backupURLs.firstIndex(where: { $0.host?.lowercased() == route }) else { return self }
        return movingBackupToFront(index)
    }

    func switchingRoute(from current: URL) -> VideoTrack? {
        let routes = [url] + backupURLs
        guard let next = routes.first(where: { $0 != current }) else { return nil }
        if next == url { return self }
        guard let index = backupURLs.firstIndex(of: next) else { return nil }
        return movingBackupToFront(index)
    }

    private func movingBackupToFront(_ index: Int) -> VideoTrack {
        var remaining = backupURLs
        let primary = remaining.remove(at: index)
        remaining.insert(url, at: 0)
        return VideoTrack(url: primary, spadeA: spadeA, encrypted: encrypted, definition: definition,
                          backupURLs: remaining, expiresAt: expiresAt, expectedDuration: expectedDuration,
                          candidateShortSides: candidateShortSides)
    }

    static func allowsMediaURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), url.port == nil || url.port == 443 else { return false }
        return ["qznovelvod.com", "fqnovelvod.com", "douyinvod.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

struct FilterOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

struct FilterGroup: Identifiable, Sendable {
    let id: String
    let name: String
    let options: [FilterOption]
}

enum HGError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

struct LibraryEntry: Identifiable, Codable, Hashable, Sendable {
    var id: String { drama.id }
    let drama: Drama
    var episodeID: String
    var episodeIndex: Int
    var position: Double
    var updatedAt: Date
}
