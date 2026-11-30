import Foundation

/// What Apple Music is playing, as the player itself reports it.
///
/// The player posts a distributed notification (`com.apple.Music.playerInfo`)
/// whenever its state changes, carrying the track metadata and `PersistentID`.
struct MusicPlayback: Equatable, Sendable {
    /// The song title the player announced.
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    /// The track's persistent library identifier, when present in the notification.
    ///
    /// Preferred over title comparison because different songs can share a title.
    let persistentID: Int64?

    init(
        title: String,
        artist: String,
        album: String,
        isPlaying: Bool,
        persistentID: Int64? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        self.persistentID = persistentID
    }

    /// Reads the notification payload.
    ///
    /// Built before any concurrency hop, because the user-info dictionary is not
    /// `Sendable` and carrying it across an isolation boundary is a data race the
    /// compiler is right to refuse.
    init?(userInfo: [AnyHashable: Any]?) {
        guard let userInfo else { return nil }
        guard let title = userInfo["Name"] as? String, !title.isEmpty else { return nil }
        self.title = title
        self.artist = userInfo["Artist"] as? String ?? ""
        self.album = userInfo["Album"] as? String ?? ""
        self.isPlaying = (userInfo["Player State"] as? String) == "Playing"
        if let number = userInfo["PersistentID"] as? NSNumber {
            self.persistentID = number.int64Value
        } else if let raw = userInfo["PersistentID"] as? Int64 {
            self.persistentID = raw
        } else if let raw = userInfo["PersistentID"] as? Int {
            self.persistentID = Int64(raw)
        } else {
            self.persistentID = nil
        }
    }

    /// Whether two reports refer to the same track.
    ///
    /// Uses `persistentID` when both reports carry one; falls back to title matching
    /// when notifications omit the identifier.
    func isSameTrack(as other: MusicPlayback) -> Bool {
        if let lhs = persistentID, let rhs = other.persistentID {
            return lhs == rhs
        }
        return Self.namesMatch(title, other.title) && artist == other.artist
    }

    /// Whether two reports name the same song.
    static func namesMatch(_ first: String, _ second: String) -> Bool {
        let left = first.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let right = second.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left == right || left.hasPrefix(right) || right.hasPrefix(left)
    }
}
