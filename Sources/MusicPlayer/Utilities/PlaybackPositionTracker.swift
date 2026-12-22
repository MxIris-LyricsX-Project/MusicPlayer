import Foundation

/// A position a player reported: `elapsedTime` had played at `timestamp`.
struct PlaybackPositionSample: Equatable {
    var timestamp: Date
    var elapsedTime: TimeInterval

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
struct PlaybackPositionTracker {
    /// Differences up to this are the players' normal imprecision. It is what
    /// the scriptable players use too.
    static let tolerance: TimeInterval = 0.5

    /// A difference from which a report is a seek rather than imprecision.
    static let seekThreshold: TimeInterval = 1.5

    /// How close two reports have to be to agree with each other.
    static let agreementTolerance: TimeInterval = 0.25

    /// How far back a report has to be to maybe be a whole second low.
    static let lowReportThreshold: TimeInterval = 0.85

    private var lastSample: PlaybackPositionSample?

    /// Whether the current position is a guess no report has replaced yet.
    private var isGuess = false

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
    /// `startDate(for:current:)` or `positionDidChange()`.
    mutating func record(_ sample: PlaybackPositionSample?) {
        lastSample = sample ?? lastSample
    }

    /// Playback resumed, or the host moved it: the reports so far are out of
    /// date.
    mutating func positionDidChange() {
        outdatedTimestamp = lastSample?.timestamp
        unconfirmedSample = nil
        isGuess = true
    }

    /// The start date to go on with, given a new report and the current one.
    mutating func startDate(for sample: PlaybackPositionSample, current: Date) -> Date {
        if let outdatedTimestamp, sample.timestamp <= outdatedTimestamp {
            return current
        }
        // Positive when the report is further back than the current position.
        let lag = sample.startDate.timeIntervalSince(current)
        if abs(lag) >= Self.seekThreshold || lag < -Self.tolerance || (isGuess && lag < Self.lowReportThreshold) {
            unconfirmedSample = nil
            isGuess = false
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
        isGuess = false
        return min(unconfirmedSample.startDate, sample.startDate)
    }
}
