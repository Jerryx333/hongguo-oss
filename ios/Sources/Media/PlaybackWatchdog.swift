// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct PlaybackWatchdog {
    enum Action: Equatable { case backup, refresh }
    private(set) var waitingSince: TimeInterval?
    private var healthySince: TimeInterval?
    private var position: Double = 0
    private(set) var attempts = 0
    private(set) var exhausted = false

    mutating func sample(waiting: Bool, position: Double, now: TimeInterval, playing: Bool = false) -> Action? {
        if playing, !waiting {
            if healthySince == nil { healthySince = now }
            if let since = healthySince, now - since >= 60 {
                attempts = 0
                exhausted = false
            }
        } else {
            healthySince = nil
        }
        guard waiting else { waitingSince = nil; return nil }
        if waitingSince == nil || abs(self.position - position) > 0.1 {
            waitingSince = now
            self.position = position
        }
        guard let since = waitingSince, now - since >= 15 else { return nil }
        return nextRecovery()
    }

    mutating func nextRecovery() -> Action? {
        waitingSince = nil
        healthySince = nil
        guard attempts < 3 else { exhausted = true; return nil }
        attempts += 1
        return attempts == 1 ? .backup : .refresh
    }
}

enum PlayerSessionPolicy {
    static func canMarkFirstFrame(ready: Bool, preparing: Bool, surfaceDisplayed: Bool,
                                  pictureInPicture: Bool, position: Double) -> Bool {
        ready && !preparing && (surfaceDisplayed || (pictureInPicture && position > 0))
    }

    static func canAdoptQueuedNext(current: Int, requested: Int?) -> Bool {
        requested == nil || requested == current + 1
    }
}

struct PictureInPicturePreparationRetry {
    private var retryAfter: TimeInterval = 0

    func allowsAttempt(at time: TimeInterval) -> Bool { time >= retryAfter }

    mutating func failed(at time: TimeInterval) { retryAfter = time + 3 }
}

struct PlaybackStall: Codable, Identifiable {
    var id = UUID()
    let time: Date
    let drama: String
    let episode: String
    let position: Double
    let reason: String
    let duration: TimeInterval
    let action: String
    var source: String? = nil

    var summary: String {
        let seconds = String(format: "%.1f", duration)
        let offset = String(format: "%.1f", position)
        let label = source.map { "\($0) · " } ?? ""
        return "\(time.formatted()) · \(label)\(drama) / \(episode) · \(offset) 秒 · \(reason) · 等待 \(seconds) 秒 · \(action)"
    }
}

@MainActor
enum PlaybackDiagnostics {
    private static let key = "playback.stalls.v1"
    static var recent: [PlaybackStall] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PlaybackStall].self, from: data)) ?? []
    }

    static func append(_ stall: PlaybackStall) {
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(([stall] + recent).prefix(50))), forKey: key)
    }
}
