#if os(macOS) || os(iOS)

import Foundation

extension MusicPlayers.SystemMedia {
    /// Where a track is, worked out from every report on it, along with the
    /// last of them.
    ///
    /// The system hands a new host only the last report, which can be more
    /// than a second low while no better one follows. A host that stores this
    /// and starts again halfway through a song goes on from the position it
    /// had, as long as the last report is still the same.
    public struct PositionRecord: Codable, Equatable {
        enum Position: Codable, Equatable {
            case playing(start: Date)
            case paused(time: TimeInterval)
        }

        let trackIdentifier: String

        /// The last report: `reportedElapsedTime` had played at `reportDate`.
        let reportDate: Date
        let reportedElapsedTime: TimeInterval

        let position: Position

        init(trackIdentifier: String, sample: PlaybackPositionSample, position: Position) {
            self.trackIdentifier = trackIdentifier
            self.reportDate = sample.timestamp
            self.reportedElapsedTime = sample.elapsedTime
            self.position = position
        }

        /// Whether `sample` is the last report this rests on. The times can
        /// come back from being stored with their last digits changed.
        func isBased(on sample: PlaybackPositionSample) -> Bool {
            return abs(sample.timestamp.timeIntervalSince(reportDate)) < 0.001
                && abs(sample.elapsedTime - reportedElapsedTime) < 0.001
        }
    }
}

#endif
