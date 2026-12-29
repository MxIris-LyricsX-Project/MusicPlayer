#if os(macOS) || os(iOS)

import Foundation
import Combine
import MediaRemotePrivate
import MediaRemoteAdapter

/// What `SystemMedia` needs from mediaremote-adapter's `MediaController`, so
/// tests can stand in for the Perl processes behind it.
protocol SystemMediaAdapter: AnyObject {
    var onTrackInfoReceived: ((TrackInfo?, [String: Any]?) -> Void)? { get set }
    var onPlaybackStateReceived: ((Int?) -> Void)? { get set }
    var onListenerTerminated: (() -> Void)? { get set }
    var debugDumpEnabled: Bool { get set }
    func startListening()
    func stopListening()
    func updatePlayerState(userInfo: [String: Any])
    func play()
    func pause()
    func togglePlayPause()
    func nextTrack()
    func previousTrack()
    func setTime(seconds: Double)
}

extension MediaController: SystemMediaAdapter {}

extension MusicPlayers {
    public final class SystemMedia: ObservableObject {
        public static var available: Bool {
            return MRIsMediaRemoteLoaded
        }

        @Published public private(set) var currentTrack: MusicTrack?
        @Published public private(set) var playbackState: PlaybackState = .stopped

        public let usesAdapter: Bool = {
            if #available(macOS 15.4, *) {
                return true
            } else {
                return false
            }
        }()

        private let makeAdapter: ([String]) -> SystemMediaAdapter

        private lazy var adapterController: SystemMediaAdapter = makeAdapter(allowsApplicationBundleIdentifiers) {
            didSet {
                oldValue.stopListening()
                setupAdapterController()
                startListener(adapterController)
            }
        }

        public var allowsApplicationBundleIdentifiers: [String] {
            didSet {
                adapterController = makeAdapter(allowsApplicationBundleIdentifiers)
            }
        }

        private var systemPlaybackState: SystemPlaybackState?

        private var positionTracker = PlaybackPositionTracker()

        private let positionRecordSubject = CurrentValueSubject<PositionRecord?, Never>(nil)

        /// What an earlier player recorded, until the first track plays or is
        /// paused.
        private var resumedPositionRecord: PositionRecord?

        // Track raw NowPlayingInfo artwork data so we can detect artwork-only
        // updates within the same track id. Some sources (notably iOS-on-Mac
        // apps and any app that lazy-loads artwork) deliver the new song's
        // title/artist first and the new artwork in a later NowPlayingInfo
        // notification with the same id. Without this, the second update is
        // dropped and consumers keep showing the previous song's cover.
        private var lastArtworkData: Data?

        /// The known player `currentTrack` plays in. Written with the track,
        /// and before it, so a subscriber reacting to a new track reads the
        /// player that track plays in.
        private var currentTrackPlayerName: MusicPlayerName?

        /// The bundle identifier of the app `currentTrack` plays in, known
        /// player or not. Written and cleared with `currentTrackPlayerName`.
        private var currentTrackPlayerBundleID: String?

        /// How long to wait before starting the adapter's listener again
        /// after its process exited.
        var listenerRestartInitialDelay: TimeInterval = 1

        /// The wait before the last restart of the listener; 0 before any.
        private var listenerRestartDelay: TimeInterval = 0

        /// When the current listener started.
        private var listenerStartDate = Date.distantPast

        /// A listener that exits sooner than this after starting is restarted
        /// after twice the previous wait.
        static let listenerSteadyRunDuration: TimeInterval = 10

        static let maximumListenerRestartDelay: TimeInterval = 60

        /// The wait before restarting a listener that ran for `runDuration`,
        /// given the wait before its own start (0 before any restart): the
        /// initial wait after a steady run, otherwise twice the previous
        /// one, never more than `maximumListenerRestartDelay`.
        static func listenerRestartDelay(
            afterRunning runDuration: TimeInterval,
            previousDelay: TimeInterval,
            initialDelay: TimeInterval
        ) -> TimeInterval {
            guard runDuration < listenerSteadyRunDuration, previousDelay > 0 else {
                return initialDelay
            }
            return min(previousDelay * 2, maximumListenerRestartDelay)
        }

        /// - Parameter positionRecord: The last `positionRecord` of the player
        ///   this one takes over from, in this launch of the host or an
        ///   earlier one. Used if the same song is still playing from the same
        ///   report.
        public convenience init?(
            allowsApplicationBundleIdentifiers: [String] = [],
            resuming positionRecord: PositionRecord? = nil
        ) {
            self.init(allowsApplicationBundleIdentifiers: allowsApplicationBundleIdentifiers, resuming: positionRecord) {
                MediaController(bundleIdentifiers: $0)
            }
        }

        init?(
            allowsApplicationBundleIdentifiers: [String],
            resuming positionRecord: PositionRecord? = nil,
            makeAdapter: @escaping ([String]) -> SystemMediaAdapter
        ) {
            self.makeAdapter = makeAdapter
            self.allowsApplicationBundleIdentifiers = allowsApplicationBundleIdentifiers
            self.resumedPositionRecord = positionRecord
            if usesAdapter {
                setupAdapterController()
                // Pick up the host-side debug toggle without forcing host code
                // to wire it through. Toggle it from the host with:
                //   defaults write <host-bundle-id> MediaRemoteAdapterDebugDump -bool YES
                // Then restart the host process. When on, every NowPlayingInfo
                // change is logged to the host's console with the full source
                // dictionary, including fields this adapter normally drops.
                adapterController.debugDumpEnabled = false
                startListener(adapterController)
                adapterController.updatePlayerState(userInfo: [:])
            } else {
                guard Self.available else { return nil }

                MRMediaRemoteRegisterForNowPlayingNotifications_?(DispatchQueue.playerUpdate)

                let nc = NotificationCenter.default
                nc.addObserver(forName: .mediaRemoteNowPlayingApplicationPlaybackStateDidChange, object: nil, queue: nil) { [weak self] in
                    guard let self else { return }
                    handleNowPlayingApplicationPlaybackStateDidChange(for: $0)
                }
                nc.addObserver(forName: .mediaRemoteNowPlayingInfoDidChange, object: nil, queue: nil) { [weak self] in
                    guard let self else { return }
                    handleNowPlayingInfoDidChange(for: $0)
                }

                MRMediaRemoteGetNowPlayingApplicationIsPlaying_?(DispatchQueue.playerUpdate) { [weak self] isPlaying in
                    guard let self else { return }
                    self.systemPlaybackState = isPlaying.boolValue ? .playing : .paused
                    updatePlayerState()
                }
            }
        }

        deinit {
            if usesAdapter {
                adapterController.stopListening()
            } else {
                MRMediaRemoteUnregisterForNowPlayingNotifications_?()
            }
        }

        private func setupAdapterController() {
            adapterController.onTrackInfoReceived = { [weak self] trackInfo, userInfo in
                guard let self else { return }
                handleNowPlayingInfoDidChange(for: trackInfo, userInfo: userInfo)
            }
            adapterController.onPlaybackStateReceived = { [weak self] in
                guard let self else { return }
                _handleNowPlayingApplicationPlaybackStateDidChange(for: $0)
            }
            let adapter = adapterController
            adapter.onListenerTerminated = { [weak self, weak adapter] in
                // A replaced adapter's listener was stopped on purpose.
                guard let self, let adapter, adapter === adapterController else { return }
                restartListener(adapter)
            }
        }

        private func startListener(_ adapter: SystemMediaAdapter) {
            listenerStartDate = Date()
            adapter.startListening()
        }

        /// The listener's Perl process can exit — killed, or crashed — and
        /// nothing else starts it again, which leaves the host with only its
        /// poll. Start it again, waiting twice as long each time it exits
        /// soon after starting.
        private func restartListener(_ adapter: SystemMediaAdapter) {
            listenerRestartDelay = Self.listenerRestartDelay(
                afterRunning: Date().timeIntervalSince(listenerStartDate),
                previousDelay: listenerRestartDelay,
                initialDelay: listenerRestartInitialDelay
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + listenerRestartDelay) { [weak self, weak adapter] in
                guard let self, let adapter, adapter === adapterController else { return }
                startListener(adapter)
            }
        }

        private func clearCurrentTrack() {
            playbackState = .stopped
            currentTrackPlayerName = nil
            currentTrackPlayerBundleID = nil
            currentTrack = nil
        }

        private func handleNowPlayingInfoDidChange(for trackInfo: TrackInfo?, userInfo: [String: Any]?) {
            guard let trackInfo else {
                clearCurrentTrack()
                return
            }
            // Every report says whether the app is playing; take it each time.
            // A play or pause whose notification never came then lands with
            // the next report, which the host polls for every second, and a
            // stopped state no longer outlives the track coming back. With an
            // allowlist the adapter reports playing only this way.
            if let isPlaying = trackInfo.isPlaying {
                systemPlaybackState = isPlaying ? .playing : .paused
            }
            _handleNowPlayingInfoDidChange(for: MRNowPlayingInfo(dict: trackInfo.asDictionary))
        }

        private func handleNowPlayingInfoDidChange(for notification: Notification) {
            updatePlayerState()
        }
        
        private func handleNowPlayingInfoDidChange(for infoDict: CFDictionary?, client: _MRNowPlayingClientProtobuf) {
            guard let infoDict else {
                clearCurrentTrack()
                return
            }
            _handleNowPlayingInfoDidChange(for: MRNowPlayingInfo(
                dict: infoDict,
                bundleIdentifier: client.bundleIdentifier,
                parentApplicationBundleIdentifier: client.parentApplicationBundleIdentifier
            ))
        }

        private func _handleNowPlayingInfoDidChange(for info: MRNowPlayingInfo) {
            let newTrack = info.track
            let trackWillChange = newTrack?.id != currentTrack?.id
            let positionSample = info.positionSample
            if trackWillChange {
                positionTracker.reset()
            }
            defer {
                positionTracker.record(positionSample)
                updatePositionRecord()
            }

            let newState: PlaybackState
            /// Whether `newState` is already the outcome of weighing a small
            /// difference, and not to be dropped for being small.
            var isWeighed = false
            let resumedState = trackWillChange || playbackState == .stopped
                ? takeResumedState(trackIdentifier: newTrack?.id, positionSample: positionSample)
                : nil
            switch systemPlaybackState {
            case .playing:
                if let resumedState {
                    newState = resumedState
                    isWeighed = true
                } else if trackWillChange {
                    // The position so far is the previous track's.
                    newState = startDate(forFirst: positionSample, of: info).map(PlaybackState.playing) ?? .stopped
                    isWeighed = true
                } else if case .paused(let pausedTime) = playbackState {
                    // Resuming from pause. The dict's start time is `timestamp −
                    // elapsed`, and right after resume the timestamp is usually
                    // still the pre-resume sample, so `.playing.time` (= elapsed +
                    // (now − timestamp)) counts the whole paused span as if it had
                    // played — the position drifts forward until the next info
                    // refresh corrects it. The paused time is the accurate resume
                    // position, so seed the playing clock from it instead.
                    newState = .playing(time: pausedTime)
                    positionTracker.playbackDidResume()
                } else if let positionSample, case .playing(let start) = playbackState {
                    newState = .playing(start: positionTracker.startDate(for: positionSample, current: start))
                    isWeighed = true
                } else {
                    newState = startDate(forFirst: positionSample, of: info).map(PlaybackState.playing) ?? .stopped
                }
            case .paused:
                if let resumedState {
                    newState = resumedState
                    isWeighed = true
                } else if trackWillChange {
                    // Only noted, for when the track plays on: how long it
                    // has been paused is not known.
                    if let positionSample {
                        positionTracker.startDate(forFirst: positionSample)
                    }
                    newState = .paused(time: info._elapsedTime ?? 0)
                    isWeighed = true
                } else if playbackState.isPlaying {
                    // Transitioning from playing → paused. The Now-Playing dict's
                    // elapsed time is the position sampled at its `_timestamp`,
                    // which is usually still from BEFORE the pause (the dict is
                    // refreshed asynchronously), so taking it verbatim makes the
                    // position jump several seconds backwards the instant playback
                    // pauses. The just-ended playing state already interpolates the
                    // accurate stop position (`elapsed + (now − timestamp)`), so
                    // freeze there instead.
                    newState = .paused(time: playbackState.time)
                } else if let elapsed = info._elapsedTime {
                    // Already paused: accept a fresh elapsed time unless it is an
                    // apparent backward jump (a stale re-report of the pre-pause
                    // sample), so the held position never regresses.
                    newState = elapsed + 0.5 >= playbackState.time ? .paused(time: elapsed) : playbackState
                } else {
                    newState = playbackState
                }
            default:
                newState = .stopped
            }
            let stateApproxEqual = isWeighed
                ? playbackState == newState
                : playbackState.approximateEqual(to: newState)
//            let oldStateDescription = String(describing: playbackState)
            if !stateApproxEqual {
                playbackState = newState
            }

            let newArtworkData = info._artworkData
//            let oldId = currentTrack?.id ?? "<nil>"
//            let newId = newTrack?.id ?? "<nil>"
            let artworkWillChange = newArtworkData != lastArtworkData
//
//            // Only probe MachO when the decision is interesting — every track-
//            // replace event is exactly the flicker we're chasing, and the iOS-
//            // on-Mac fingerprint helps confirm the source.
//            #if os(macOS)
//            let iosFingerprint = trackWillChange ? (info.isiOSAppOnMac ? "true" : "false") : "<skip>"
//            #else
//            let iosFingerprint = "<n/a>"
//            #endif
//
//            NSLog("[SystemMedia][Flicker] InfoChange trackWillChange=%@ stateChanged=%@ oldId=%@ newId=%@ uid=%@ bundle=%@ iOSAppOnMac=%@ rawTitle=%@ rawArtist=%@ recoveredTitle=%@ recoveredArtist=%@ oldState=%@ newState=%@",
//                  String(trackWillChange),
//                  String(!stateApproxEqual),
//                  oldId,
//                  newId,
//                  info._uniqueIdentifier.map(String.init) ?? "<nil>",
//                  info._bundleIdentifier ?? "<nil>",
//                  iosFingerprint,
//                  info._title ?? "<nil>",
//                  info._artist ?? "<nil>",
//                  newTrack?.title ?? "<nil>",
//                  newTrack?.artist ?? "<nil>",
//                  oldStateDescription,
//                  String(describing: newState))

            if trackWillChange || artworkWillChange {
                currentTrackPlayerName = newTrack == nil ? nil : info.playerName
                currentTrackPlayerBundleID = newTrack == nil ? nil : info.playingApplicationBundleIdentifier
                currentTrack = newTrack
                lastArtworkData = newArtworkData
            }
        }

        /// The state the player this one takes over from left the track in, if
        /// the track is still in it: the same song, playing or paused as it
        /// was, and no report since.
        private func takeResumedState(
            trackIdentifier: String?,
            positionSample: PlaybackPositionSample?
        ) -> PlaybackState? {
            guard let resumedPositionRecord,
                  let trackIdentifier,
                  systemPlaybackState == .playing || systemPlaybackState == .paused
            else { return nil }
            self.resumedPositionRecord = nil
            guard resumedPositionRecord.trackIdentifier == trackIdentifier,
                  let positionSample, resumedPositionRecord.isBased(on: positionSample)
            else { return nil }
            switch (resumedPositionRecord.position, systemPlaybackState) {
            case (.playing(let start), .playing):
                return .playing(start: start)
            case (.paused(let time), .paused):
                return .paused(time: time)
            default:
                return nil
            }
        }

        /// Keeps `positionRecord` up to date. A position that is only an
        /// estimate is left out: another player makes the same one from the
        /// same report.
        private func updatePositionRecord() {
            guard let trackIdentifier = currentTrack?.id,
                  let lastSample = positionTracker.lastSample,
                  !positionTracker.isEstimate
            else { return }
            let position: PositionRecord.Position
            switch playbackState {
            case .playing(let start):
                position = .playing(start: start)
            case .paused(let time):
                position = .paused(time: time)
            case .stopped, .fastForwarding, .rewinding:
                return
            }
            let positionRecord = PositionRecord(trackIdentifier: trackIdentifier, sample: lastSample, position: position)
            guard positionRecord != positionRecordSubject.value else { return }
            positionRecordSubject.send(positionRecord)
        }

        /// When the track `info` reports playing would have started, going by
        /// its first report alone.
        private func startDate(forFirst positionSample: PlaybackPositionSample?, of info: MRNowPlayingInfo) -> Date? {
            guard let positionSample else { return info.startTime }
            return positionTracker.startDate(forFirst: positionSample)
        }

        private func handleNowPlayingApplicationPlaybackStateDidChange(for notification: Notification) {
            guard let info = notification.userInfo else {
                clearCurrentTrack()
                return
            }

            _handleNowPlayingApplicationPlaybackStateDidChange(for: info["kMRMediaRemotePlaybackStateUserInfoKey"] as? Int)
        }

        private func _handleNowPlayingApplicationPlaybackStateDidChange(for rawValue: Int?) {
//            let oldSystemState = systemPlaybackState
            systemPlaybackState = rawValue.flatMap(SystemPlaybackState.init)
//            NSLog("[SystemMedia][Flicker] AppPlaybackStateChange raw=%@ old=%@ new=%@",
//                  rawValue.map(String.init) ?? "<nil>",
//                  oldSystemState.map { String(describing: $0) } ?? "<nil>",
//                  systemPlaybackState.map { String(describing: $0) } ?? "<nil>")
            if systemPlaybackState == .playing || systemPlaybackState == .paused {
                updatePlayerState()
            } else {
                clearCurrentTrack()
            }
        }
    }
}

extension MusicPlayers.SystemMedia: MusicPlayerProtocol {
    public var currentTrackWillChange: AnyPublisher<MusicTrack?, Never> {
        return $currentTrack.eraseToAnyPublisher()
    }

    public var playbackStateWillChange: AnyPublisher<PlaybackState, Never> {
        return $playbackState.eraseToAnyPublisher()
    }

    /// The known player the current track plays in — `.appleMusic` while
    /// the system's now-playing app is Music — or `nil` when there is no
    /// track or it plays in an app this package does not know.
    public var name: MusicPlayerName? {
        return currentTrackPlayerName
    }

    /// The bundle identifier of the app the current track plays in — the
    /// parent app's when the now-playing client is hosted by one — or `nil`
    /// when there is no track or its app is not reported. Unlike `name`, it
    /// identifies any app, not only the players this package knows.
    public var playerBundleID: String? {
        return currentTrackPlayerBundleID
    }

    /// Where the current track is, for the player that takes over from this
    /// one: pass it to `init(allowsApplicationBundleIdentifiers:resuming:)`.
    /// The track before's until this one's position is known.
    public var positionRecord: PositionRecord? {
        return positionRecordSubject.value
    }

    /// `positionRecord`, now and whenever it changes: a few times a song.
    public var positionRecordDidChange: AnyPublisher<PositionRecord, Never> {
        return positionRecordSubject.compactMap { $0 }.eraseToAnyPublisher()
    }

    public var playbackTime: TimeInterval {
        get {
            return playbackState.time
        }
        set {
            if usesAdapter {
                adapterController.setTime(seconds: newValue)
            } else {
                MRMediaRemoteSetElapsedTime_?(newValue)
            }
            playbackState = playbackState.withTime(newValue)
            positionTracker.positionDidChange()
            updatePositionRecord()
        }
    }

    public func resume() {
        if usesAdapter {
            adapterController.play()
        } else {
            _ = MRMediaRemoteSendCommand_?(.play, nil)
        }
    }

    public func pause() {
        if usesAdapter {
            adapterController.pause()
        } else {
            _ = MRMediaRemoteSendCommand_?(.pause, nil)
        }
    }

    public func playPause() {
        if usesAdapter {
            adapterController.togglePlayPause()
        } else {
            _ = MRMediaRemoteSendCommand_?(.togglePlayPause, nil)
        }
    }

    public func skipToNextItem() {
        if usesAdapter {
            adapterController.nextTrack()
        } else {
            _ = MRMediaRemoteSendCommand_?(.nextTrack, nil)
        }
    }

    public func skipToPreviousItem() {
        if usesAdapter {
            adapterController.previousTrack()
        } else {
            _ = MRMediaRemoteSendCommand_?(.previousTrack, nil)
        }
    }

    public func updatePlayerState() {
        if usesAdapter {
            adapterController.updatePlayerState(userInfo: [:])
        } else {
            MRMediaRemoteGetNowPlayingClient_?(DispatchQueue.playerUpdate) { [weak self] client in
                guard let self, let client else { return }
                if var bundleIdentifier = client.bundleIdentifier, !allowsApplicationBundleIdentifiers.isEmpty {
                    if let parentApplicationBundleIdentifier = client.parentApplicationBundleIdentifier {
                        bundleIdentifier = parentApplicationBundleIdentifier
                    }
                    guard allowsApplicationBundleIdentifiers.contains(bundleIdentifier) else { return }
                }
                MRMediaRemoteGetNowPlayingInfo_?(DispatchQueue.playerUpdate) { [weak self] info in
                    guard let self else { return }
                    handleNowPlayingInfoDidChange(for: info, client: client)
                }
            }
        }
    }
}

extension MusicPlayers.SystemMedia {
    fileprivate enum SystemPlaybackState: Int {
        case terminated = 0
        case playing = 1
        case paused = 2
        case stopped = 3
    }
}

extension Notification.Name {
    fileprivate static let mediaRemoteNowPlayingInfoDidChange = Notification.Name("kMRMediaRemoteNowPlayingInfoDidChangeNotification")
    fileprivate static let mediaRemoteNowPlayingApplicationPlaybackStateDidChange = Notification.Name("kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification")
}

#endif
