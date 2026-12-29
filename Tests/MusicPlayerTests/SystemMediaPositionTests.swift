import Foundation
import MediaRemoteAdapter
import Testing
@testable import MusicPlayer

/// Where `SystemMedia` puts the playback position, given what the player
/// reports.
///
/// QQ Music reports whole seconds, once a second, but the system only passes on
/// the ones that are more than about a second from the last it passed on: when
/// a song starts, around a pause, after a seek, and now and then one that is a
/// whole second low. The numbers below are reports recorded from QQ Music
/// 2026-12-22 and 2026-12-29, moved to the time the test runs.
@Suite(
    "Playback position from the system's now playing",
    .enabled(if: ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
    ))
)
@MainActor
struct SystemMediaPositionTests {
    private let adapters = StandInAdapters()
    private let systemMedia: MusicPlayers.SystemMedia

    /// The moment playback would have started from 0 to be where it is now.
    private let songStart = Date(timeIntervalSinceNow: -160)

    init() throws {
        systemMedia = try #require(adapters.makeSystemMedia())
    }

    /// A seek takes whatever QQ Music reports next. When that report is the
    /// one that is a second low, the lyrics ran a second late until the next
    /// song, because later reports were too close to count.
    @Test("a report further ahead corrects one that was a second low")
    func reportFurtherAheadIsTaken() {
        report(elapsed: 0, at: -60)
        report(elapsed: 117, at: 118.001)
        report(elapsed: 120, at: 120.000)

        expectPosition(lateBy: 0)
    }

    @Test("a report a second low does not move a good position")
    func singleLowReportIsIgnored() {
        report(elapsed: 109, at: 109)
        report(elapsed: 117, at: 118.001)

        expectPosition(lateBy: 0)
    }

    @Test("the poll repeating a low report does not confirm it")
    func repeatedLowReportIsIgnored() {
        report(elapsed: 109, at: 109)
        for _ in 0 ..< 5 {
            report(elapsed: 117, at: 118.001)
        }

        expectPosition(lateBy: 0)
    }

    @Test("two reports in a row that agree move the position back")
    func agreeingReportsMoveBack() {
        report(elapsed: 100, at: 100)
        report(elapsed: 109, at: 110)
        report(elapsed: 114, at: 115.05)

        expectPosition(lateBy: 1)
    }

    @Test("reports within half a second leave the position alone")
    func jitterIsIgnored() {
        report(elapsed: 0, at: 0)
        report(elapsed: 95, at: 95)
        report(elapsed: 103, at: 102.78)
        report(elapsed: 104.7, at: 105)
        report(elapsed: 109.7, at: 110)

        expectPosition(lateBy: 0)
    }

    /// Pausing in QQ Music itself does not make it report its position again,
    /// so the report after the pause still carries the one from before.
    @Test("a pause is not counted as playing", arguments: [0.8, 1.7])
    func pauseIsNotCounted(pauseDuration: TimeInterval) async throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 0, at: 0, isPlaying: false)
        try await Task.sleep(nanoseconds: UInt64(pauseDuration * 1_000_000_000))
        report(elapsed: 0, at: 0)
        report(elapsed: 0, at: 0)

        expectPosition(lateBy: pauseDuration)
    }

    @Test("a small step back asked for by the host stays")
    func hostSeekStays() {
        report(elapsed: 0, at: 0)
        report(elapsed: 100, at: 100)
        systemMedia.playbackTime -= 1
        report(elapsed: 100, at: 100)

        expectPosition(lateBy: 1)
    }

    @Test("a song that comes on while paused starts from its own position", arguments: [true, false])
    func nextSongKeepsItsOwnPosition(isPlaying: Bool) {
        report(elapsed: 100, at: 100)
        report(elapsed: 100, at: 100, isPlaying: false)

        report(elapsed: 0, at: 160, isPlaying: isPlaying, title: "Next Song")

        #expect(systemMedia.currentTrack?.title == "Next Song")
        #expect(systemMedia.playbackState.isPlaying == isPlaying)
        #expect(abs(systemMedia.playbackState.time) < 0.3)
    }

    /// QQ Music reports the next song as paused at 0 first, and as playing up
    /// to a second later without a new position. Counting from the first
    /// report ran the lyrics that much early for the whole song.
    @Test("a song counts from when it plays, not from when it is announced")
    func songCountsFromWhenItPlays() async throws {
        report(elapsed: 100, at: 100)
        report(elapsed: 100, at: 100, isPlaying: false)
        report(elapsed: 0, at: 160, isPlaying: false, title: "Next Song")
        try await Task.sleep(nanoseconds: 800_000_000)
        let playbackBegan = Date()
        for _ in 0 ..< 3 {
            report(elapsed: 0, at: 160, title: "Next Song")
        }

        let error = systemMedia.playbackState.time - Date().timeIntervalSince(playbackBegan)
        #expect(abs(error) < 0.3, "off by \(error) s")
    }

    /// When playing begins is only a guess from when the player said so: QQ
    /// Music said it 0.64 s before a song began, and then reported nothing
    /// but the one position for four minutes.
    @Test("the first report after a guessed start is taken")
    func firstReportReplacesGuessedStart() async throws {
        report(elapsed: 100, at: 100)
        report(elapsed: 0, at: 160, isPlaying: false, title: "Next Song")
        report(elapsed: 0, at: 160, title: "Next Song")
        let playbackBegan = Date(timeIntervalSinceNow: 0.64)
        try await Task.sleep(nanoseconds: 1_700_000_000)
        adapters.current.report(.track(
            "Next Song",
            isPlaying: true,
            elapsed: 1,
            sampledAt: playbackBegan.addingTimeInterval(1)
        ))

        let error = systemMedia.playbackState.time - Date().timeIntervalSince(playbackBegan)
        #expect(abs(error) < 0.3, "off by \(error) s")
    }

    @Test("a report a second low does not replace a guessed start")
    func lowReportDoesNotReplaceGuessedStart() {
        report(elapsed: 0, at: 0)
        report(elapsed: 100, at: 100)
        report(elapsed: 100, at: 100, isPlaying: false)
        report(elapsed: 100, at: 100)
        report(elapsed: 159, at: 160)

        expectPosition(lateBy: 0)
    }

    // MARK: Joining a song midway

    /// LyricsX updated itself and started again halfway through a song,
    /// 2026-12-29. All the system still had was QQ Music's 53, reported when
    /// 54.19 seconds had played, and the lyrics ran 1.19 s late to the end of
    /// the song. A report is up to 1.2 s low and never high, so the middle of
    /// that is off by 0.6 s at most.
    @Test("a song joined midway is at most 0.6 s off", arguments: [0, 0.32, 1.19])
    func songJoinedMidwayAllowsForLowReport(reportLag: TimeInterval) {
        for _ in 0 ..< 3 {
            report(elapsed: 53, at: 53 + reportLag)
        }

        expectPosition(lateBy: reportLag - 0.6)
    }

    @Test("a song joined midway while paused allows for a low report once it plays on")
    func songJoinedPausedAllowsForLowReport() {
        report(elapsed: 53, at: 60, isPlaying: false)
        report(elapsed: 53, at: 60)
        report(elapsed: 150, at: 151.19)

        expectPosition(lateBy: 0.59)
    }

    /// The system only passes a report on when it is more than a second from
    /// the last one, so the earlier of the two is nearly right.
    @Test("a second report settles where a song joined midway is", arguments: [(53, 54.19, 60, 60.1), (53, 53.1, 60, 61.2)])
    func secondReportSettlesJoinedSong(
        firstElapsed: TimeInterval,
        firstOffset: TimeInterval,
        secondElapsed: TimeInterval,
        secondOffset: TimeInterval
    ) {
        report(elapsed: firstElapsed, at: firstOffset)
        report(elapsed: secondElapsed, at: secondOffset)
        report(elapsed: secondElapsed, at: secondOffset)

        expectPosition(lateBy: 0.1)
    }

    @Test("a seek in a song joined midway is followed")
    func seekInJoinedSongIsFollowed() {
        report(elapsed: 53, at: 54.19)
        report(elapsed: 30, at: 60)

        expectPosition(lateBy: 30)
    }

    /// Nothing says their reports are low.
    @Test("a song joined midway in another app is where the app says", arguments: [53, 53.4])
    func songJoinedInAnotherApplicationIsTakenAtItsWord(elapsed: TimeInterval) {
        report(elapsed: elapsed, at: 54.5, bundleIdentifier: "com.apple.Music")

        expectPosition(lateBy: 54.5 - elapsed)
    }

    // MARK: Starting again in the same song

    /// The host had followed the song from its start and did not fall for the
    /// low report. Started again, it finds only that one.
    @Test("a host started again goes on from where it was")
    func restartedHostKeepsPosition() throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 53, at: 54.19)

        let restarted = try restart()
        report(elapsed: 53, at: 54.19)

        expectPosition(of: restarted, lateBy: 0)
    }

    @Test("a host started again while paused is where playback stopped")
    func restartedHostKeepsPausedPosition() throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 53, at: 54.19)
        report(elapsed: 53, at: 54.19, isPlaying: false)
        let pausedTime = systemMedia.playbackState.time

        let restarted = try restart()
        report(elapsed: 53, at: 54.19, isPlaying: false)

        #expect(restarted.playbackState == .paused(time: pausedTime))
        #expect(abs(pausedTime - 160) < 0.3)
    }

    @Test("low reports after starting again still do not move the position")
    func restartedHostStillWeighsReports() throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 53, at: 54.19)

        let restarted = try restart()
        report(elapsed: 53, at: 54.19)
        report(elapsed: 117, at: 118.19)

        expectPosition(of: restarted, lateBy: 0)
    }

    /// The player was moved, or another song came on, while the host was gone.
    @Test("what was recorded for another report is not used")
    func recordOfAnotherReportIsIgnored() throws {
        report(elapsed: 0, at: 0)

        let restarted = try restart()
        report(elapsed: 30, at: 60.6)

        expectPosition(of: restarted, lateBy: 30)
    }

    @Test("what was recorded for another song is not used")
    func recordOfAnotherSongIsIgnored() throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 53, at: 54.19)

        let restarted = try restart()
        report(elapsed: 53, at: 54.19, title: "Next Song")

        expectPosition(of: restarted, lateBy: 0.59)
    }

    /// Playback paused while the host was gone, nobody knows when.
    @Test("a position recorded while playing is not used once paused")
    func recordOfPlayingIsIgnoredOncePaused() throws {
        report(elapsed: 0, at: 0)
        report(elapsed: 53, at: 54.19)

        let restarted = try restart()
        report(elapsed: 53, at: 54.19, isPlaying: false)

        #expect(restarted.playbackState == .paused(time: 53))
    }

    @Test("a position that is only put in the middle is not recorded")
    func estimateIsNotRecorded() {
        report(elapsed: 53, at: 54.19)
        #expect(systemMedia.positionRecord == nil)

        report(elapsed: 60, at: 60.1)
        #expect(systemMedia.positionRecord != nil)
    }

    /// The poll repeats the last report every second.
    @Test("the record is published when it changes and not with each poll")
    func recordIsPublishedOnChange() {
        var publishedCount = 0
        let observation = systemMedia.positionRecordDidChange.sink { _ in publishedCount += 1 }
        for _ in 0 ..< 3 {
            report(elapsed: 0, at: 0)
        }
        #expect(publishedCount == 1)

        report(elapsed: 53, at: 54.19)
        #expect(publishedCount == 2)
        #expect(systemMedia.positionRecord != nil)
        observation.cancel()
    }

    @Test("a seek by the host is recorded")
    func hostSeekIsRecorded() throws {
        report(elapsed: 0, at: 0)
        systemMedia.playbackTime -= 30

        let restarted = try restart()
        report(elapsed: 0, at: 0)

        expectPosition(of: restarted, lateBy: 30)
    }

    /// A new host given what the last one recorded, the way it comes back
    /// from the host's preferences.
    private func restart() throws -> MusicPlayers.SystemMedia {
        let record = try #require(systemMedia.positionRecord)
        let storedRecord = try JSONEncoder().encode(record)
        let restoredRecord = try JSONDecoder().decode(MusicPlayers.SystemMedia.PositionRecord.self, from: storedRecord)
        return try #require(adapters.makeSystemMedia(resuming: restoredRecord))
    }

    /// A report that `elapsed` had played `offset` seconds after `songStart`.
    private func report(
        elapsed: TimeInterval,
        at offset: TimeInterval,
        isPlaying: Bool = true,
        title: String = "Song",
        bundleIdentifier: String = "com.tencent.QQMusicMac"
    ) {
        adapters.current.report(.track(
            title,
            isPlaying: isPlaying,
            elapsed: elapsed,
            sampledAt: songStart.addingTimeInterval(offset),
            bundleIdentifier: bundleIdentifier
        ))
    }

    private func expectPosition(
        of restartedSystemMedia: MusicPlayers.SystemMedia? = nil,
        lateBy delay: TimeInterval,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let expectedPosition = Date().timeIntervalSince(songStart) - delay
        let error = (restartedSystemMedia ?? systemMedia).playbackState.time - expectedPosition
        #expect(abs(error) < 0.3, "off by \(error) s", sourceLocation: sourceLocation)
    }
}

extension TrackInfo {
    static func track(
        _ title: String,
        isPlaying: Bool,
        elapsed: TimeInterval,
        sampledAt timestamp: Date,
        bundleIdentifier: String = "com.tencent.QQMusicMac"
    ) -> TrackInfo {
        let payload: [String: Any] = [
            "title": title,
            "artist": "Artist",
            "album": "Album",
            "isPlaying": isPlaying,
            "durationMicros": 296_000_000.0,
            "elapsedTimeMicros": elapsed * 1_000_000,
            "timestampEpochMicros": timestamp.timeIntervalSince1970 * 1_000_000,
            "bundleIdentifier": bundleIdentifier,
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return try! JSONDecoder().decode(TrackInfo.self, from: data)
    }
}
