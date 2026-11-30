import Foundation
import Testing

/// Parsing `com.apple.Music.playerInfo` payloads and matching tracks.
struct MusicPlaybackTests {

    @Test func readsTheSongFromTheNotification() {
        let playback = MusicPlayback(userInfo: [
            "Name": "Hotel California",
            "Artist": "Eagles",
            "Album": "Hell Freezes Over",
            "Player State": "Playing",
            "PersistentID": NSNumber(value: Int64(-7_905_611_015_475_071_654)),
        ])

        #expect(playback?.title == "Hotel California")
        #expect(playback?.artist == "Eagles")
        #expect(playback?.isPlaying == true)
        #expect(playback?.persistentID == -7_905_611_015_475_071_654)
    }

    @Test func aPausedReportIsStillReadable() {
        let playback = MusicPlayback(userInfo: [
            "Name": "Hotel California",
            "Player State": "Paused",
        ])

        #expect(playback?.isPlaying == false)
    }

    @Test func aNotificationWithoutASongIsIgnored() {
        #expect(MusicPlayback(userInfo: ["Player State": "Playing"]) == nil)
        #expect(MusicPlayback(userInfo: ["Name": ""]) == nil)
        #expect(MusicPlayback(userInfo: nil) == nil)
    }

    @Test func persistentIDDistinguishesSameTitleTracks() {
        let first = MusicPlayback(
            title: "Intro", artist: "A", album: "X", isPlaying: true, persistentID: 1001)
        let second = MusicPlayback(
            title: "Intro", artist: "A", album: "Y", isPlaying: true, persistentID: 1002)

        #expect(!first.isSameTrack(as: second))
    }

    // MARK: - Matching an answer to an announcement

    @Test func theSameNameMatches() {
        #expect(MusicPlayback.namesMatch("Dance Monkey", "Dance Monkey"))
    }

    @Test func caseAndSurroundingSpaceDoNotMatter() {
        #expect(MusicPlayback.namesMatch("Dance Monkey", " dance monkey "))
    }

    @Test func aDifferentSongDoesNotMatch() {
        #expect(!MusicPlayback.namesMatch("Hotel California", "Dance Monkey"))
    }

    @Test func anEmptyNameNeverMatches() {
        #expect(!MusicPlayback.namesMatch("", "Dance Monkey"))
        #expect(!MusicPlayback.namesMatch("Dance Monkey", ""))
    }

    @Test func aLongerAnswerMatchesOnItsPrefix() {
        #expect(MusicPlayback.namesMatch("Dance Monkey (feat. Someone)", "Dance Monkey"))
    }
}
