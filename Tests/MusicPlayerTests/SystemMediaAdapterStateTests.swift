import Foundation
import MediaRemoteAdapter
import Testing
@testable import MusicPlayer

/// How `SystemMedia` turns mediaremote-adapter's reports into its playback
/// state, and keeps the adapter's listener running. The adapter is a stand-in
/// here, so no Perl process starts and nothing depends on what this Mac plays.
///
/// Only macOS 15.4 and later read the system's now playing through the
/// adapter.
@Suite(
    "System now playing through mediaremote-adapter",
    .enabled(if: ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
    ))
)
@MainActor
struct SystemMediaAdapterStateTests {

    /// Each report carries whether the app is playing. The host polls for one
    /// every second, so a pause whose notification never came still lands.
    @Test("a report of a paused track pauses the playing one")
    func pausedReportPausesPlayingTrack() throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        try adapters.current.answerFirstRequest(with: .track("Song", isPlaying: true))
        #expect(systemMedia.playbackState.isPlaying)

        adapters.current.report(.track("Song", isPlaying: false))

        #expect(!systemMedia.playbackState.isPlaying)
        #expect(systemMedia.currentTrack?.title == "Song")
    }

    @Test("a report of a playing track resumes the paused one")
    func playingReportResumesPausedTrack() throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        try adapters.current.answerFirstRequest(with: .track("Song", isPlaying: false))
        #expect(!systemMedia.playbackState.isPlaying)

        adapters.current.report(.track("Song", isPlaying: true))

        #expect(systemMedia.playbackState.isPlaying)
    }

    /// A stopped state used to stick: only a playback state notification
    /// could move it, so a poll brought the track back but not its playing.
    @Test("a track reported after playback stopped plays again")
    func trackReportedAfterStopPlays() throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        try adapters.current.answerFirstRequest(with: .track("Song", isPlaying: true))
        adapters.current.reportPlaybackState(3)
        #expect(systemMedia.currentTrack == nil)

        adapters.current.report(.track("Next Song", isPlaying: true))

        #expect(systemMedia.currentTrack?.title == "Next Song")
        #expect(systemMedia.playbackState.isPlaying)
    }

    /// QQ Music gives its tracks no identifier, and a cover's album is often
    /// named after the song, as the original's is. Played one after the other
    /// they were taken for one track, so a host kept the cover's lyrics on
    /// screen while the original played.
    @Test("a song with the title and album of the last one, by another artist, is a new track")
    func sameTitleAndAlbumByAnotherArtistIsANewTrack() throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        try adapters.current.answerFirstRequest(
            with: .track("很需要", artist: "Joysaaaa", album: "很需要", isPlaying: true)
        )
        let coverIdentifier = try #require(systemMedia.currentTrack?.id)

        adapters.current.report(.track("很需要", artist: "颜人中", album: "很需要", isPlaying: true))

        let originalTrack = try #require(systemMedia.currentTrack)
        #expect(originalTrack.id != coverIdentifier)
        #expect(originalTrack.artist == "颜人中")
    }

    /// LyricsX keeps preferences under this identifier, so its form is not
    /// free to change.
    @Test("a track its player gives no identifier is known by its title, artist and album")
    func identifierNamesTitleArtistAndAlbum() throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())

        try adapters.current.answerFirstRequest(
            with: .track("很需要", artist: "颜人中", album: "很需要专辑", isPlaying: true)
        )

        #expect(systemMedia.currentTrack?.id == "NowPlaying-很需要-颜人中-很需要专辑")
    }

    @Test("the listener starts again after its process exits")
    func listenerRestartsAfterExit() async throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        systemMedia.listenerRestartInitialDelay = 0.05
        let adapter = adapters.current
        #expect(adapter.startListeningCount == 1)

        adapter.reportListenerTerminated()
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(adapter.startListeningCount == 2)
        withExtendedLifetime(systemMedia) {}
    }

    /// Changing the allowlist replaces the adapter and stops the old
    /// listener, whose exit must not start it again.
    @Test("a replaced listener stays stopped")
    func replacedListenerStaysStopped() async throws {
        let adapters = StandInAdapters()
        let systemMedia = try #require(adapters.makeSystemMedia())
        systemMedia.listenerRestartInitialDelay = 0.05
        let replacedAdapter = adapters.current

        systemMedia.allowsApplicationBundleIdentifiers = ["com.apple.Music"]
        replacedAdapter.reportListenerTerminated()
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(replacedAdapter.startListeningCount == 1)
        #expect(adapters.current !== replacedAdapter)
        #expect(adapters.current.startListeningCount == 1)
    }
}

/// How long `SystemMedia` waits before starting a listener that exited.
@Suite("The wait before restarting the adapter's listener")
struct ListenerRestartDelayTests {
    typealias SystemMedia = MusicPlayers.SystemMedia

    @Test("the first restart waits the initial delay")
    func firstRestart() {
        #expect(SystemMedia.listenerRestartDelay(afterRunning: 0.5, previousDelay: 0, initialDelay: 1) == 1)
    }

    @Test("a listener exiting again soon after starting waits twice as long")
    func repeatedExitDoubles() {
        #expect(SystemMedia.listenerRestartDelay(afterRunning: 0.5, previousDelay: 1, initialDelay: 1) == 2)
        #expect(SystemMedia.listenerRestartDelay(afterRunning: 0.5, previousDelay: 8, initialDelay: 1) == 16)
    }

    @Test("the wait never grows past the maximum")
    func waitIsCapped() {
        let delay = SystemMedia.listenerRestartDelay(
            afterRunning: 0.5,
            previousDelay: SystemMedia.maximumListenerRestartDelay,
            initialDelay: 1
        )
        #expect(delay == SystemMedia.maximumListenerRestartDelay)
    }

    @Test("a listener that ran steadily goes back to the initial delay")
    func steadyRunResets() {
        let delay = SystemMedia.listenerRestartDelay(
            afterRunning: SystemMedia.listenerSteadyRunDuration,
            previousDelay: 32,
            initialDelay: 1
        )
        #expect(delay == 1)
    }
}

/// Hands `SystemMedia` a new stand-in adapter each time it asks for one, and
/// keeps the latest.
@MainActor
final class StandInAdapters {
    private(set) var all: [StandInAdapter] = []

    var current: StandInAdapter {
        all.last!
    }

    func makeSystemMedia(resuming positionRecord: MusicPlayers.SystemMedia.PositionRecord? = nil) -> MusicPlayers.SystemMedia? {
        MusicPlayers.SystemMedia(
            allowsApplicationBundleIdentifiers: ["com.foobar2000.mac"],
            resuming: positionRecord
        ) { _ in
            let adapter = StandInAdapter()
            self.all.append(adapter)
            return adapter
        }
    }
}

final class StandInAdapter: SystemMediaAdapter {
    var onTrackInfoReceived: ((TrackInfo?, [String: Any]?) -> Void)?
    var onPlaybackStateReceived: ((Int?) -> Void)?
    var onListenerTerminated: (() -> Void)?
    var debugDumpEnabled = false

    private(set) var startListeningCount = 0
    private(set) var updateRequests: [[String: Any]] = []

    func startListening() { startListeningCount += 1 }
    func stopListening() {}
    func updatePlayerState(userInfo: [String: Any]) { updateRequests.append(userInfo) }
    func play() {}
    func pause() {}
    func togglePlayPause() {}
    func nextTrack() {}
    func previousTrack() {}
    func setTime(seconds: Double) {}

    /// Answers the request `SystemMedia` makes when it starts, the way the
    /// adapter does: with the request's user info.
    func answerFirstRequest(with trackInfo: TrackInfo) throws {
        let firstRequest = try #require(updateRequests.first)
        onTrackInfoReceived?(trackInfo, firstRequest)
    }

    /// A report the adapter printed by itself or for a later poll.
    func report(_ trackInfo: TrackInfo?) {
        onTrackInfoReceived?(trackInfo, nil)
    }

    func reportPlaybackState(_ playbackState: Int?) {
        onPlaybackStateReceived?(playbackState)
    }

    func reportListenerTerminated() {
        onListenerTerminated?()
    }
}

extension TrackInfo {
    /// A track ten seconds in, as the adapter reports it.
    static func track(
        _ title: String,
        artist: String = "Artist",
        album: String = "Album",
        isPlaying: Bool
    ) -> TrackInfo {
        let payload: [String: Any] = [
            "title": title,
            "artist": artist,
            "album": album,
            "isPlaying": isPlaying,
            "durationMicros": 240_000_000.0,
            "elapsedTimeMicros": 10_000_000.0,
            "timestampEpochMicros": Date().timeIntervalSince1970 * 1_000_000,
            "bundleIdentifier": "com.foobar2000.mac",
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return try! JSONDecoder().decode(TrackInfo.self, from: data)
    }
}
