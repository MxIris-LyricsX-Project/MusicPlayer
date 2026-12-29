import Foundation

/// A position a player reported: `elapsedTime` had played at `timestamp`.
struct PlaybackPositionSample: Equatable {
    var timestamp: Date
    var elapsedTime: TimeInterval

    /// Whether the player cut the position down to a whole second, so that
    /// more may have played than it says.
    var isCutToWholeSecond = false

    /// The moment playback would have started from 0 to reach this position
    /// without a pause.
    var startDate: Date {
        timestamp.addingTimeInterval(-elapsedTime)
    }
}

/// Decides which of a player's position reports to believe while a track
/// plays.
///
/// Players report a position now and then, and the position in between is
/// worked out from the last report. Reports are not all equally good: QQ
/// Music's are whole seconds, and about one in four is a whole second low.
/// Taking every report would make the position jump back and forth; ignoring
/// every small difference, as `SystemMedia` did up to 1.5 seconds, kept a bad
/// report taken after a seek until the next song.
///
/// So a report further ahead counts at once, since reports err by being low,
/// and one further back counts when the next report agrees with it. After a
/// pause the position is only a guess, from when the player said it plays
/// again, so there the first report counts either way, unless it is so far
/// back that it may be one of the low ones.
///
/// A host that joins a song midway has one report and nothing to weigh it
/// against. If that is a whole second, the position is put in the middle of
/// where it can be until a second report says more.
struct PlaybackPositionTracker {
    /// The apps that cut the positions they report down to whole seconds.
    /// Once playing, QQ Music reports every second, 0.24 to 0.37 s after the
    /// second it names; now and then a report comes early and still names the
    /// second before, which makes it up to 1.24 s low (13 songs, December
    /// 2026).
    static let wholeSecondReportingApplications: Set<String> = ["com.tencent.QQMusicMac"]

    /// What to add to a whole second when nothing else is known: half of what
    /// it can lack.
    static let wholeSecondCorrection: TimeInterval = 0.6

    /// Differences up to this are the players' normal imprecision. It is what
    /// the scriptable players use too.
    static let tolerance: TimeInterval = 0.5

    /// A difference from which a report is a seek rather than imprecision.
    static let seekThreshold: TimeInterval = 1.5

    /// How close two reports have to be to agree with each other.
    static let agreementTolerance: TimeInterval = 0.25

    /// How far back a report has to be to maybe be a whole second low.
    static let lowReportThreshold: TimeInterval = 0.85

    /// What the current position rests on.
    private enum Basis: Equatable {
        /// Reports, or the host's own seek.
        case reports

        /// When the player said it plays again. No report has replaced it yet.
        case resumption

        /// A single whole second, reported when the host joined the song. It
        /// puts the start at `reportedStartDate` or up to 1.2 s before; `nil`
        /// once a pause has moved the start.
        case wholeSecond(reportedStartDate: Date?)
    }

    private(set) var lastSample: PlaybackPositionSample?

    private var basis = Basis.reports

    /// Whether the position is only put in the middle of where it can be.
    var isEstimate: Bool {
        if case .wholeSecond = basis {
            return true
        }
        return false
    }

    /// The timestamp of the last report made before playback resumed or was
    /// moved. The player keeps handing that report out until it makes a new
    /// one, and it says nothing about the position since.
    private var outdatedTimestamp: Date?

    /// A report further back than the current position, waiting for the next
    /// one to agree with it.
    private var unconfirmedSample: PlaybackPositionSample?

    mutating func reset() {
        self = PlaybackPositionTracker()
    }

    /// Takes note of a report without judging it. Call it for each one, after
    /// `startDate(forFirst:)`, `startDate(for:current:)` or
    /// `playbackDidResume()`.
    mutating func record(_ sample: PlaybackPositionSample?) {
        lastSample = sample ?? lastSample
    }

    /// The host seeked: the reports so far are out of date.
    mutating func positionDidChange() {
        outdateReports()
        basis = .resumption
    }

    /// Playback resumed: the reports so far are out of date.
    mutating func playbackDidResume() {
        outdateReports()
        basis = isEstimate ? .wholeSecond(reportedStartDate: nil) : .resumption
    }

    private mutating func outdateReports() {
        outdatedTimestamp = lastSample?.timestamp
        unconfirmedSample = nil
    }

    /// The start date of a track that just came on, or that the host joined
    /// midway, given its first report.
    @discardableResult
    mutating func startDate(forFirst sample: PlaybackPositionSample) -> Date {
        unconfirmedSample = nil
        guard sample.isCutToWholeSecond else {
            basis = .reports
            return sample.startDate
        }
        basis = .wholeSecond(reportedStartDate: sample.startDate)
        return sample.startDate.addingTimeInterval(-Self.wholeSecondCorrection)
    }

    /// The start date to go on with, given a new report and the current one.
    mutating func startDate(for sample: PlaybackPositionSample, current: Date) -> Date {
        if let outdatedTimestamp, sample.timestamp <= outdatedTimestamp {
            return current
        }
        if case .wholeSecond(let reportedStartDate) = basis {
            return startDate(for: sample, afterWholeSecondFrom: reportedStartDate)
        }
        // Positive when the report is further back than the current position.
        let lag = sample.startDate.timeIntervalSince(current)
        let isGuess = basis == .resumption
        if abs(lag) >= Self.seekThreshold || lag < -Self.tolerance || (isGuess && lag < Self.lowReportThreshold) {
            unconfirmedSample = nil
            basis = .reports
            return sample.startDate
        }
        guard lag > Self.tolerance else {
            unconfirmedSample = nil
            return current
        }
        guard let unconfirmedSample, unconfirmedSample.timestamp != sample.timestamp else {
            // The first report this far back, or the poll repeating it.
            self.unconfirmedSample = sample
            return current
        }
        guard abs(unconfirmedSample.startDate.timeIntervalSince(sample.startDate)) <= Self.agreementTolerance else {
            self.unconfirmedSample = sample
            return current
        }
        self.unconfirmedSample = nil
        basis = .reports
        return min(unconfirmedSample.startDate, sample.startDate)
    }

    /// The start date given a report that follows a single whole second,
    /// which put the start at `reportedStartDate`.
    private mutating func startDate(
        for sample: PlaybackPositionSample,
        afterWholeSecondFrom reportedStartDate: Date?
    ) -> Date {
        guard let reportedStartDate else {
            return startDate(forFirst: sample)
        }
        let lag = sample.startDate.timeIntervalSince(reportedStartDate)
        guard sample.isCutToWholeSecond, abs(lag) < Self.seekThreshold else {
            basis = .reports
            return sample.startDate
        }
        let earlierStartDate = min(sample.startDate, reportedStartDate)
        guard abs(lag) > Self.tolerance else {
            // Much the same report, or the poll repeating it.
            basis = .wholeSecond(reportedStartDate: earlierStartDate)
            return earlierStartDate.addingTimeInterval(-Self.wholeSecondCorrection)
        }
        // Reports are never high, so the start is no later than either says,
        // and the one that is further back is the low one.
        unconfirmedSample = lag > 0 ? sample : nil
        basis = .reports
        return earlierStartDate
    }
}
