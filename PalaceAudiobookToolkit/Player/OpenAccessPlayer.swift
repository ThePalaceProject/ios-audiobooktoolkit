//
//  OpenAccessPlayer.swift
//  PalaceAudiobookToolkit
//
//  Created by Maurice Carrier on 4/1/24.
//  Copyright © 2024 The Palace Project. All rights reserved.
//

import AVFoundation
import Combine
import Foundation

let AudioInterruptionNotification = AVAudioSession.interruptionNotification
let AudioRouteChangeNotification = AVAudioSession.routeChangeNotification

// MARK: - OpenAccessPlayer

class OpenAccessPlayer: NSObject, Player {
  let avQueuePlayer: AVQueuePlayer
  var playbackStatePublisher = PassthroughSubject<PlaybackState, Never>()
  var tableOfContents: AudiobookTableOfContents
  var isPlaying: Bool {
    avQueuePlayer.rate != .zero
  }

  /// The rate is set the moment `play()` is called, so `isPlaying` cannot tell
  /// a chapter that is sounding from one AVFoundation is still fetching. This
  /// reports the second state, which is what the UI must show as a wait.
  var isWaitingForData: Bool {
    avQueuePlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
  }

  // MARK: - Fast UI Position Updates (0.25s interval)
  private let positionSubject = PassthroughSubject<TrackPosition, Never>()
  private var timeObserverToken: Any?
  
  var positionPublisher: AnyPublisher<TrackPosition, Never> {
    positionSubject.eraseToAnyPublisher()
  }

  private var debounceWorkItem: DispatchWorkItem?

  var taskCompleteNotification: Notification.Name {
    OpenAccessTaskCompleteNotification
  }

  var queuesEvents: Bool = false
  var isLoaded: Bool = false
  var queuedTrackPosition: TrackPosition?

  // MARK: - Gathering a run of skip taps

  /// How long a run of skip taps is gathered before the one seek they are owed.
  ///
  /// A real burst is a tap every 0.2-0.3s while a streamed seek needs seconds
  /// to land, so one seek per tap means none of them lands and the patron gets
  /// no audio (PP-5401). Set to 0 to seek on every tap, which is what the
  /// deterministic tests do. `FindawayPlayer` holds its own 0.5s buffer window
  /// for the same reason; this is the AVFoundation players' version of it.
  var skipCoalesceWindow: TimeInterval = OpenAccessPlayer.defaultSkipCoalesceWindow
  static let defaultSkipCoalesceWindow: TimeInterval = 0.4
  /// Seconds of skip gathered since the burst's first tap was seeked.
  private(set) var pendingSkipInterval: TimeInterval = 0
  private var skipWaiters: [CheckedContinuation<TrackPosition?, Never>] = []
  private var skipBurstTask: Task<Void, Never>?
  private var isSkipBurstOpen = false

  var currentOffset: Double {
    guard let currentTrackPosition, let currentChapter else {
      return 0.0
    }

    let offset = (try? currentTrackPosition - currentChapter.position) ?? 0.0
    return max(0.0, offset) // Ensure non-negative
  }

  var isDrmOk: Bool = true {
    didSet {
      if !isDrmOk {
        pause()
        playbackStatePublisher.send(
          .failed(
            currentTrackPosition,
            NSError(
              domain: errorDomain,
              code: OpenAccessPlayerError.drmExpired.rawValue,
              userInfo: nil
            )
          )
        )
        unload()
      }
    }
  }

  var playbackRate: PlaybackRate {
    set {
      savePlaybackRate(rate: newValue)
      if isPlaying || !isPausedByPatron.value {
        restorePlaybackRate()
      }
    }

    get {
      fetchPlaybackRate() ?? .normalTime
    }
  }

  var currentChapter: Chapter? {
    guard let currentTrackPosition else {
      return nil
    }

    return tableOfContents.memoizedChapter(forPosition: currentTrackPosition)
  }

  var currentTrackPosition: TrackPosition? {
    // Return queued position if seeking is in progress
    if let queuedPosition = queuedTrackPosition {
      return queuedPosition
    }
    
    guard let currentItem = avQueuePlayer.currentItem,
          let currentTrack = tableOfContents.track(forKey: currentItem.trackIdentifier ?? "")
    else {
      // Validate position refers to a valid track before returning
      if let lastPos = lastKnownPosition {
        if tableOfContents.track(forKey: lastPos.track.key) != nil {
          return lastPos
        } else {
          ATLog(.warn, "OpenAccessPlayer: lastKnownPosition refers to invalid track, resetting")
          resetToBeginning()
          return lastKnownPosition
        }
      }
      return lastKnownPosition
    }

    // PERFORMANCE OPTIMIZATION: Cache position to reduce expensive AVPlayer.currentTime() calls
    let currentTime = currentItem.currentTime().seconds

    guard currentTime.isFinite else {
      ATLog(.debug, "OpenAccessPlayer: currentTime is not finite, validating lastKnownPosition")
      return validateAndReturnLastKnownPosition()
    }

    if let lastPosition = lastKnownPosition,
       lastPosition.track.key == currentTrack.key,
       abs(lastPosition.timestamp - currentTime) < 0.5
    { // Increased threshold to reduce updates
      return lastPosition
    }

    let position = TrackPosition(
      track: currentTrack,
      timestamp: currentTime,
      tracks: tableOfContents.tracks
    )
    lastKnownPosition = position
    return position
  }
  
  /// Validates lastKnownPosition and returns it only if valid.
  /// If invalid, resets to beginning and returns that position.
  private func validateAndReturnLastKnownPosition() -> TrackPosition? {
    guard let lastPos = lastKnownPosition else {
      return nil
    }
    
    // Check if the track still exists in our table of contents
    guard tableOfContents.track(forKey: lastPos.track.key) != nil else {
      ATLog(.warn, "OpenAccessPlayer: lastKnownPosition track '\(lastPos.track.key)' not found in TOC, resetting")
      resetToBeginning()
      return lastKnownPosition
    }
    
    // Check if timestamp is valid (not negative, not beyond track duration)
    let trackDuration = lastPos.track.duration
    if lastPos.timestamp < 0 || (trackDuration > 0 && lastPos.timestamp > trackDuration) {
      ATLog(.warn, "OpenAccessPlayer: lastKnownPosition timestamp \(lastPos.timestamp) invalid for track duration \(trackDuration), resetting")
      resetToBeginning()
      return lastKnownPosition
    }
    
    return lastPos
  }
  
  /// Resets position to the beginning of the first track.
  /// Called when position state becomes invalid/stale.
  private func resetToBeginning() {
    guard let firstTrack = tableOfContents.allTracks.first else {
      ATLog(.error, "OpenAccessPlayer: Cannot reset to beginning, no tracks available")
      lastKnownPosition = nil
      return
    }
    
    let beginningPosition = TrackPosition(
      track: firstTrack,
      timestamp: 0.0,
      tracks: tableOfContents.tracks
    )
    lastKnownPosition = beginningPosition
    ATLog(.info, "OpenAccessPlayer: Reset position to beginning of track: \(firstTrack.title ?? firstTrack.key)")
  }

  private var cancellables = Set<AnyCancellable>()
  public var lastKnownPosition: TrackPosition?
  private var isObservingPlayerStatus = false
  private var bearerToken: String?
  private var fulfillURL: URL?
  private(set) var isRefreshingToken = false
  private var wasPlayingBeforeInterruption = false
  /// True from a patron's pause until the book is asked to play again. Setting
  /// a rate starts a paused AVPlayer, so a seek or a speed change reads this
  /// first. Locked because `pause()` can be called from any thread.
  let isPausedByPatron = LockIsolated(false)
  /// Writes one device-log line per reason playback stops. Tests replace it with
  /// one that writes to a spy.
  var stopRecorder = PlaybackStopRecorder()
  /// Set while the player pauses itself through `pause()`, so the stop is
  /// recorded under its own cause and not as a patron pause.
  private var isPausingForOwnReason = false
  /// KVO on `avQueuePlayer.currentItem` so we can re-arm `currentItemStatusObservation`
  /// every time the player advances to a new item. Without this, a chapter
  /// that loads cleanly followed by one that 403s silently keeps the UI
  /// ticking because nothing emits `.failed`.
  private var currentItemObservation: NSKeyValueObservation?
  /// KVO on the currently-playing item's `.status`. Catches load failures
  /// that happen through code paths which don't go through `waitForItemReady`
  /// (e.g. `navigateToPosition`'s `seek(to:)` returns success immediately
  /// even if the item's status is still `.unknown` and then transitions to
  /// `.failed` when the underlying HTTP request returns 403/401).
  private var currentItemStatusObservation: NSKeyValueObservation?
  /// `status` and `rate` on the queue player. Block-based on purpose: an
  /// `NSKeyValueObservation` invalidates itself when it deallocates, so there is
  /// nothing for `deinit` to tear down. The string-keyPath API these replaced
  /// required a matching `removeObserver` or it crashes, which is the only
  /// reason this type had teardown in `deinit` at all.
  private var playerStatusObservation: NSKeyValueObservation?
  private var playerRateObservation: NSKeyValueObservation?

  private var playerIsReady: AVPlayerItem.Status = .readyToPlay {
    didSet {
      handlePlayerStatusChange()
    }
  }

  private var errorDomain: String {
    OpenAccessPlayerErrorDomain
  }

  required init(tableOfContents: AudiobookTableOfContents) {
    self.tableOfContents = tableOfContents
    avQueuePlayer = AVQueuePlayer()
    bearerToken = tableOfContents.tracks.token
    fulfillURL = tableOfContents.tracks.fulfillURL
    super.init()
    
    if let firstTrack = tableOfContents.allTracks.first {
      lastKnownPosition = TrackPosition(track: firstTrack, timestamp: 0.0, tracks: tableOfContents.tracks)
    }
    configurePlayer()
    addPlayerObservers()
    addItemFailedObserver()
  }

  func configurePlayer() {
    setupAudioSession()
    buildPlayerQueue()
  }

  private func handlePlaybackError(_ error: OpenAccessPlayerError) {
    ATLog(.error, "OpenAccessPlayer: Playback error occurred: \(error), clearing position state")
    
    // Preserve position for error reporting, then clear stale state
    let errorPosition = currentTrackPosition
    clearQueuedPosition()
    
    playbackStatePublisher.send(.failed(errorPosition, NSError(domain: errorDomain, code: error.rawValue)))
    unload()
  }
  
  /// Clears any queued position and optionally resets lastKnownPosition.
  private func clearQueuedPosition() {
    queuedTrackPosition = nil
    ATLog(.debug, "OpenAccessPlayer: Cleared queued position")
  }

  private func attemptToPlay(_ trackPosition: TrackPosition) {
    switch playerIsReady {
    case .readyToPlay:
      avQueuePlayer.play()
      restorePlaybackRate()
      isLoaded = true
      playbackStatePublisher.send(.started(trackPosition))
    default:
      handlePlaybackError(.playerNotReady)
    }
  }

  /// Internal callback-shaped play(at:) — retains the prior implementation
  /// verbatim so existing call sites (and the new async wrapper below) share
  /// one path. Marked `@discardableResult` only inside the class; not exposed
  /// on the `Player` protocol.
  func playCallback(at position: TrackPosition, completion: ((Error?) -> Void)?) {
    queuedTrackPosition = position

    seekTo(position: position) { [weak self] trackPosition in
      guard let self = self else { return }

      if trackPosition == nil {
        ATLog(.error, "OpenAccessPlayer: Seek failed for \(position.track.title ?? "track"), not starting playback")
        let error = NSError(
          domain: OpenAccessPlayerErrorDomain,
          code: OpenAccessPlayerError.unknown.rawValue,
          userInfo: [NSLocalizedDescriptionKey: "Failed to load audio track"]
        )
        playbackStatePublisher.send(.failed(position, error))
        completion?(error)
        return
      }

      queuedTrackPosition = nil
      isPausedByPatron.value = false
      avQueuePlayer.play()
      restorePlaybackRate()
      isLoaded = true
      if let startedPos = trackPosition {
        playbackStatePublisher.send(.started(startedPos))
      } else {
        playbackStatePublisher.send(.started(position))
      }
      completion?(nil)
    }
  }

  /// Async protocol surface — bridges to the internal callback implementation
  /// via `withCheckedThrowingContinuation`. Throws when the underlying seek
  /// fails (callback would have surfaced `Error`).
  ///
  /// Defensive: subclass overrides of `playCallback` historically had races
  /// (timeout work item + late seek-success in LCPStreamingPlayer) that fired
  /// the completion twice and trapped on second-resume. Guard the
  /// continuation here so any future regression in any subclass logs instead
  /// of crashing users.
  func play(at position: TrackPosition) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      playCallback(at: position, completion: Self.makeOnceCompletion(
        { (error: Error?) in
          if let error = error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume()
          }
        },
        duplicateWarning: "OpenAccessPlayer.play(at:): playCallback completion fired more than once; ignoring duplicate"
      ))
    }
  }

  /// Wraps a completion so only its first call is delivered; later calls are
  /// dropped (and logged when `duplicateWarning` is set). The async bridges
  /// (`play(at:)`, `skipPlayhead`, `move(to:)`) resume a `CheckedContinuation`
  /// from a callback that more than one path can reach, and a second resume
  /// traps. `LCPStreamingPlayer.playCallback` uses it at its own entry too.
  static func makeOnceCompletion<Value>(
    _ completion: ((Value) -> Void)?,
    duplicateWarning: String? = nil
  ) -> (Value) -> Void {
    let fired = LockIsolated(false)
    return { value in
      let isFirst = fired.withValue { alreadyFired -> Bool in
        defer { alreadyFired = true }
        return !alreadyFired
      }
      guard isFirst else {
        if let duplicateWarning {
          ATLog(.warn, duplicateWarning)
        }
        return
      }
      completion?(value)
    }
  }

  func play() {
    isPausedByPatron.value = false
    debouncePlayPauseAction { [weak self] in
      guard let self else { return }
      if !self.isLoaded || self.currentTrackPosition == nil {
        if self.avQueuePlayer.items().isEmpty {
          self.buildPlayerQueue()
        }
        if let position = self.currentTrackPosition ?? self.tableOfContents.allTracks.first.map({ TrackPosition(
          track: $0,
          timestamp: 0.0,
          tracks: self.tableOfContents.tracks
        ) }) {
          self.attemptToPlay(position)
          self.avQueuePlayer.rate = PlaybackRate.convert(rate: self.playbackRate)
        }
        return
      }

      guard let currentTrackPosition = self.currentTrackPosition else {
        return
      }

      if !self.isDrmOk {
        self.handlePlaybackError(.drmExpired)
        return
      }

      self.attemptToPlay(currentTrackPosition)
      self.avQueuePlayer.rate = PlaybackRate.convert(rate: self.playbackRate)
    }
  }

  func pause() {
    if !isPausingForOwnReason {
      stopRecorder.record(.patronPause)
      isPausedByPatron.value = true
    }
    debouncePlayPauseAction { [weak self] in
      guard let self else { return }
      self.clearPositionCache()
      self.avQueuePlayer.pause()
      if let trackPosition = self.currentTrackPosition {
        self.playbackStatePublisher.send(.stopped(trackPosition))
      }
    }
  }

  /// Play and pause change the queue player and the position state that the
  /// main thread also reads, so the debounced work runs on the main queue. A
  /// background queue let two threads write the same properties at once.
  private func debouncePlayPauseAction(action: @escaping () -> Void) {
    debounceWorkItem?.cancel()
    let workItem = DispatchWorkItem(block: action)
    debounceWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
  }

  func unload() {
    stopRecorder.record(.unload)
    // A play or pause still inside its debounce window must not run on the
    // unloaded player.
    debounceWorkItem?.cancel()
    debounceWorkItem = nil
    drainPendingSkips()
    // `resetPlayerQueue`, not `removeAllItems`: end observers are registered
    // per item, and `removePlayerObservers` below covers only the session
    // notifications and the KVO observations. The handler reads the item off
    // the notification rather than off the queue, so a registration left
    // behind here can navigate an unloaded player.
    resetPlayerQueue()
    isLoaded = false
    playbackStatePublisher.send(.unloaded)
    removePlayerObservers()
    cancellables.removeAll()
  }

  func assetFileStatus(_ task: DownloadTask?) -> AssetResult? {
    guard let task else {
      return nil
    }
    return task.assetFileStatus()
  }

  // No `deinit` teardown by design.
  //
  // Every observer this type installs now self-invalidates: the queue-player
  // `status`/`rate` observations are `NSKeyValueObservation`s, which invalidate
  // when they deallocate, and `NotificationCenter` has zeroed and removed
  // observers automatically since iOS 9. The old string-keyPath KVO was the one
  // registration that crashed if it outlived its observer, and it is gone.
  //
  // What used to be here — `unload()`, publishing `.unloaded` to Combine — was
  // main-actor work reaching across objects during dealloc. Keeping it by
  // isolating the deinit (SE-0371) crashed the runner with
  // `malloc: pointer being freed was not allocated`. Player teardown is an
  // explicit call, not a side effect of dealloc.

  func clearPositionCache() {
    lastKnownPosition = nil
  }

  private func handlePlayerStatusChange() {
    switch playerIsReady {
    case .readyToPlay:
      guard !isPlaying else {
        return
      }
      play()

    case .unknown:
      handleUnknownPlayerStatus()

    case .failed:
      ATLog(.error, "Player failed to load the media")

    default:
      break
    }
  }

  private func handleUnknownPlayerStatus() {
    guard avQueuePlayer.currentItem == nil else {
      return
    }

    if let fileStatus = assetFileStatus(currentTrackPosition?.track.downloadTask) {
      switch fileStatus {
      case let .saved(savedURLs):
        guard let item = createPlayerItem(files: savedURLs) else {
          return
        }

        if avQueuePlayer.canInsert(item, after: nil) {
          avQueuePlayer.insert(item, after: nil)
        }

      case .missing:
        // If local files are missing (offloaded), temporarily stream the remote URL
        if let track = currentTrackPosition?.track, let streamingItem = createPlayerItem(from: track) {
          if avQueuePlayer.canInsert(streamingItem, after: nil) {
            avQueuePlayer.insert(streamingItem, after: nil)
          }
        }
        // And also kick off a re-download in the background
        listenForDownloadCompletion()

      default:
        break
      }
    }
  }

  public func listenForDownloadCompletion(task: DownloadTask? = nil) {
    (task ?? currentTrackPosition?.track.downloadTask)?.statePublisher
      .receive(on: DispatchQueue.main)
      .sink(receiveCompletion: { completion in
        switch completion {
        case .finished:
          self.updatePlayerQueueIfNeeded()
        case let .failure(error):
          ATLog(.error, "Download failed with error: \(error)")
        }
      }, receiveValue: { [weak self] state in
        if case .completed = state {
          self?.updatePlayerQueueIfNeeded()
        }
      })
      .store(in: &cancellables)
  }

  private func updatePlayerQueueIfNeeded() {
    let trackToCheck = currentTrackPosition?.track ?? tableOfContents.allTracks.first

    guard let track = trackToCheck,
          let fileStatus = assetFileStatus(track.downloadTask),
          case let .saved(urls) = fileStatus
    else {
      return
    }

    if !isLoaded {
      if let currentAssetURL = (avQueuePlayer.currentItem?.asset as? AVURLAsset)?.url,
         urls.contains(currentAssetURL)
      {
        rebuildPlayerQueueAndNavigate(to: currentTrackPosition)
      } else if currentTrackPosition == nil || tableOfContents.allTracks.first?.id == track.id {
        buildPlayerQueue()
        if tableOfContents.allTracks.first != nil {
          avQueuePlayer.pause()
          ATLog(.debug, "OpenAccessPlayer: Queue built, ready for playback at first track")
          isLoaded = true
        }
      } else {
        rebuildPlayerQueueAndNavigate(to: currentTrackPosition)
      }
    }
  }

  public func buildPlayerQueue() {
    resetPlayerQueue()

    let allTracks = tableOfContents.allTracks

    var currentIndex = 0
    if let position = lastKnownPosition {
      currentIndex = allTracks.firstIndex { $0.key == position.track.key } ?? position.track.index
    }
    let tracksToLoad = queueTracks(around: currentIndex)

    let playerItems = buildPlayerItems(fromTracks: tracksToLoad)
    if playerItems.isEmpty {
      ATLog(.error, "OpenAccessPlayer: buildPlayerItems returned empty for \(tracksToLoad.count) tracks")
      for track in tracksToLoad {
        ATLog(.error, "  Track \(track.index): key=\(track.key), url=\(track.urls?.first?.absoluteString ?? "nil"), duration=\(track.duration)")
      }
      if let firstTrack = allTracks.first {
        let firstItems = buildPlayerItems(fromTracks: [firstTrack])
        if firstItems.isEmpty {
          ATLog(.error, "OpenAccessPlayer: Cannot create player item even for first track - playback impossible")
          isLoaded = false
          return
        }
        for item in firstItems {
          if avQueuePlayer.canInsert(item, after: nil) {
            avQueuePlayer.insert(item, after: nil)
            addEndObserver(for: item)
          }
        }
      } else {
        ATLog(.error, "OpenAccessPlayer: No tracks available at all in table of contents")
        isLoaded = false
        return
      }
    } else {
      for item in playerItems {
        if avQueuePlayer.canInsert(item, after: nil) {
          avQueuePlayer.insert(item, after: nil)
          addEndObserver(for: item)
        } else {
          isLoaded = avQueuePlayer.items().count > 0
          return
        }
      }
    }

    avQueuePlayer.automaticallyWaitsToMinimizeStalling = true

    avQueuePlayer.pause()
    if !avQueuePlayer.items().isEmpty,
       let firstTrack = tableOfContents.allTracks.first
    {
      lastKnownPosition = TrackPosition(track: firstTrack, timestamp: 0.0, tracks: tableOfContents.tracks)
      ATLog(.debug, "OpenAccessPlayer: Set initial position to first track: \(firstTrack.title ?? firstTrack.key)")
    }

    isLoaded = true
  }

  /// How many tracks from the target onward a queue build enqueues.
  nonisolated static let queueWindowSize = 5

  /// The indices a queue build enqueues around `targetIndex`: the track before
  /// it, then the target and the tracks after it, up to `queueWindowSize`.
  /// Overdrive books enqueue every track. Nil for a book with no tracks.
  nonisolated static func queueTrackRange(
    around targetIndex: Int,
    trackCount: Int,
    wholeBook: Bool
  ) -> ClosedRange<Int>? {
    guard trackCount > 0 else { return nil }
    guard !wholeBook else { return 0...(trackCount - 1) }
    let target = min(max(targetIndex, 0), trackCount - 1)
    return max(0, target - 1)...min(trackCount - 1, target + queueWindowSize - 1)
  }

  /// The tracks the first build and every rebuild enqueue, so both hold the
  /// same few player items rather than one per track in the book.
  private func queueTracks(around targetIndex: Int) -> [any Track] {
    let allTracks = tableOfContents.allTracks
    let isOverdrive = tableOfContents.manifest.audiobookType == .overdrive
    guard let range = Self.queueTrackRange(
      around: targetIndex, trackCount: allTracks.count, wholeBook: isOverdrive
    ) else {
      return []
    }
    ATLog(
      .debug,
      "OpenAccessPlayer: Building queue - tracks \(range.lowerBound) to \(range.upperBound) of \(allTracks.count)"
    )
    return Array(allTracks[range])
  }

  /// How many tracks a top-up queues after the current item.
  nonisolated static let queueLookahead = 2

  /// Whether a chapter end or a jump within the queue tops it up with
  /// `fillQueue()`. A subclass that manages its own queue window turns this off.
  var keepsQueueFilled: Bool { true }

  /// Appends the tracks after the last queued one until `queueLookahead`
  /// follow the current item, which is the first in `items()`.
  ///
  /// A chapter end runs this while the ended item is usually still current,
  /// so once AVFoundation advances at least one track stays queued behind the
  /// one playing. A jump within the queue runs it after advancing, which
  /// leaves `queueLookahead` behind the target. Both seek rather than rebuild,
  /// so without this a book with a chapter per track would play through the
  /// window and then wait on a cold rebuild.
  func fillQueue() {
    guard keepsQueueFilled else { return }
    let items = avQueuePlayer.items()
    let missing = Self.queueLookahead - (items.count - 1)
    guard missing > 0,
          let lastKey = items.last?.trackIdentifier,
          let lastTrackIndex = tableOfContents.allTracks.firstIndex(where: { $0.key == lastKey })
    else { return }

    let nextTracks = Array(tableOfContents.allTracks.dropFirst(lastTrackIndex + 1).prefix(missing))
    for newItem in buildPlayerItems(fromTracks: nextTracks) {
      avQueuePlayer.insert(newItem, after: nil)
      addEndObserver(for: newItem)
    }
  }

  public func rebuildPlayerQueueAndNavigate(
    to trackPosition: TrackPosition?,
    shouldResumePlayback: Bool = true,
    completion: ((Bool) -> Void)? = nil
  ) {
    let wasPlaying = avQueuePlayer.rate > 0
    avQueuePlayer.pause()
    
    if let trackPosition = trackPosition {
      lastKnownPosition = trackPosition
    }

    resetPlayerQueue()
    // With no target, or one not in the book, the rebuild lands on the first track.
    let targetTrackIndex = trackPosition.flatMap { position in
      tableOfContents.allTracks.firstIndex { $0.key == position.track.key }
    } ?? 0
    let playerItems = buildPlayerItems(fromTracks: queueTracks(around: targetTrackIndex))

    guard !playerItems.isEmpty else {
      ATLog(.error, "OpenAccessPlayer: Failed to build player items for queue rebuild")
      completion?(false)
      return
    }

    var desiredIndex: Int?
    for (index, item) in playerItems.enumerated() {
      avQueuePlayer.insert(item, after: nil)
      addEndObserver(for: item)
      // Use item's trackIdentifier to match target position (not array index, which can be misaligned if tracks were skipped)
      if let trackPos = trackPosition, item.trackIdentifier == trackPos.track.key {
        desiredIndex = index
      }
    }

    // Default to first chapter if no explicit target position was provided
    let targetIndex = desiredIndex ?? 0
    
    guard targetIndex < playerItems.count else {
      ATLog(.error, "OpenAccessPlayer: Target index \(targetIndex) out of bounds (\(playerItems.count) items)")
      completion?(false)
      return
    }

    let targetTimestamp = trackPosition?.timestamp ?? 0.0
    navigateToItem(at: targetIndex, with: targetTimestamp) { [weak self] success in
      if success && wasPlaying && shouldResumePlayback {
        // Restore playback state after successful navigation
        self?.avQueuePlayer.play()
        self?.restorePlaybackRate()
      }
      completion?(success)
    }
  }

  public func resetPlayerQueue() {
    for item in avQueuePlayer.items() {
      removeEndObserver(for: item)
    }
    avQueuePlayer.removeAllItems()
  }

  public func addEndObserver(for item: AVPlayerItem) {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(playerItemDidReachEnd(_:)),
      name: .AVPlayerItemDidPlayToEndTime,
      object: item
    )
  }

  public func removeEndObserver(for item: AVPlayerItem) {
    NotificationCenter.default.removeObserver(
      self,
      name: .AVPlayerItemDidPlayToEndTime,
      object: item
    )
  }

  /// Async protocol surface — bridges to the internal callback `seekTo` via
  /// `withCheckedContinuation`. Returns nil when there is no current/last-
  /// known position to compute a target from.
  ///
  /// The continuation is resumed by the first seek completion only; a later
  /// duplicate is logged and dropped rather than trapping.
  public func skipPlayhead(_ timeInterval: TimeInterval) async -> TrackPosition? {
    guard let currentTrackPosition = currentTrackPosition ?? lastKnownPosition else {
      return nil
    }

    // A burst of taps becomes one trailing seek. The first tap is still seeked
    // at once, so a single skip is as immediate as it ever was; only the taps
    // that arrive while the burst is open are gathered.
    if skipCoalesceWindow > 0, isSkipBurstOpen {
      pendingSkipInterval += timeInterval
      return await withCheckedContinuation { (continuation: CheckedContinuation<TrackPosition?, Never>) in
        skipWaiters.append(continuation)
        openSkipBurstWindow()
      }
    }

    if skipCoalesceWindow > 0 {
      isSkipBurstOpen = true
      openSkipBurstWindow()
    }

    let newPosition = currentTrackPosition + timeInterval
    return await withCheckedContinuation { (continuation: CheckedContinuation<TrackPosition?, Never>) in
      seekTo(position: newPosition, completion: Self.makeOnceCompletion(
        { (result: TrackPosition?) in continuation.resume(returning: result) },
        duplicateWarning: "OpenAccessPlayer.skipPlayhead: seek completion fired more than once; ignoring duplicate"
      ))
    }
  }

  /// Starts, or extends, the window in which further taps are gathered.
  ///
  /// Extending on every tap is what makes a continuous burst collapse: the
  /// trailing seek happens once the patron stops tapping, not once per tap.
  private func openSkipBurstWindow() {
    skipBurstTask?.cancel()
    skipBurstTask = Task { [weak self] in
      guard let window = self?.skipCoalesceWindow else { return }
      try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
      guard !Task.isCancelled else { return }
      self?.closeSkipBurst()
    }
  }

  /// Performs the one seek a burst's gathered taps are owed, and answers them
  /// all with its result.
  ///
  /// The target is computed here rather than per tap because
  /// `currentTrackPosition` already reports `queuedTrackPosition` while a seek
  /// is in flight (see `rebuildAndSeek`), so the gathered total applied now
  /// lands where the last tap would have asked to go.
  private func closeSkipBurst() {
    skipBurstTask = nil
    isSkipBurstOpen = false

    let gathered = pendingSkipInterval
    let waiting = skipWaiters
    pendingSkipInterval = 0
    skipWaiters = []

    guard !waiting.isEmpty else { return }
    guard gathered != 0, let base = currentTrackPosition ?? lastKnownPosition else {
      waiting.forEach { $0.resume(returning: currentTrackPosition ?? lastKnownPosition) }
      return
    }

    seekTo(position: base + gathered, completion: Self.makeOnceCompletion(
      { (result: TrackPosition?) in waiting.forEach { $0.resume(returning: result) } },
      duplicateWarning: "OpenAccessPlayer.closeSkipBurst: seek completion fired more than once; ignoring duplicate"
    ))
  }

  /// Answers any gathered taps and stops the window.
  ///
  /// A parked `CheckedContinuation` that is never resumed traps, so teardown
  /// has to drain them rather than drop them.
  ///
  /// Answers nil, and deliberately does not read `currentTrackPosition`: that
  /// getter writes `lastKnownPosition` as a side effect, so asking it here
  /// would let teardown overwrite the position the patron is meant to come back
  /// to (`EndObserverRetentionTests` pins that). nil is also the honest answer
  /// — a gathered tap that is dropped never seeked anywhere.
  func drainPendingSkips() {
    skipBurstTask?.cancel()
    skipBurstTask = nil
    isSkipBurstOpen = false
    let waiting = skipWaiters
    skipWaiters = []
    pendingSkipInterval = 0
    waiting.forEach { $0.resume(returning: nil) }
  }

  public func seekTo(position: TrackPosition, completion: ((TrackPosition?) -> Void)?) {
    if avQueuePlayer.currentItem?.trackIdentifier == position.track.key {
      performSeek(to: position, completion: completion)
    } else if let _ = avQueuePlayer.items().first(where: { $0.trackIdentifier == position.track.key }) {
      navigateToPosition(position, in: avQueuePlayer.items(), completion: completion)
    } else {
      if canInsertTrackIntoQueue(position.track) {
        insertTrackAndNavigate(to: position, completion: completion)
      } else {
        // Fall back to full rebuild only when necessary
        rebuildAndSeek(to: position, completion: completion)
      }
    }
  }

  private func canInsertTrackIntoQueue(_ track: any Track) -> Bool {
    let allTracks = tableOfContents.allTracks
    let currentItems = avQueuePlayer.items()

    guard currentItems.count > 5,
          let targetIndex = allTracks.firstIndex(where: { $0.key == track.key })
    else {
      return false
    }

    let existingIndices = currentItems.compactMap { item in
      allTracks.firstIndex { $0.key == item.trackIdentifier }
    }.sorted()

    if let firstExisting = existingIndices.first,
       let lastExisting = existingIndices.last
    {
      return targetIndex >= max(0, firstExisting - 3) &&
        targetIndex <= min(allTracks.count - 1, lastExisting + 3)
    }

    return false
  }

  private func insertTrackAndNavigate(to position: TrackPosition, completion: ((TrackPosition?) -> Void)?) {
    let allTracks = tableOfContents.allTracks
    guard let targetIndex = allTracks.firstIndex(where: { $0.key == position.track.key }) else {
      completion?(nil)
      return
    }

    let track = allTracks[targetIndex]
    guard let newItem = createPlayerItem(from: track) else {
      completion?(nil)
      return
    }

    let currentItems = avQueuePlayer.items()
    var insertAfter: AVPlayerItem?

    for item in currentItems {
      if let trackIndex = allTracks.firstIndex(where: { $0.key == item.trackIdentifier }),
         trackIndex < targetIndex
      {
        insertAfter = item
      } else {
        break
      }
    }

    if avQueuePlayer.canInsert(newItem, after: insertAfter) {
      avQueuePlayer.insert(newItem, after: insertAfter)
      addEndObserver(for: newItem)

      navigateToPosition(position, in: avQueuePlayer.items(), completion: completion)
    } else {
      rebuildAndSeek(to: position, completion: completion)
    }
  }

  /// Rebuilds the queue around `position` and seeks there.
  ///
  /// Until the seek lands the target is the reported position, so a second
  /// skip counts from it rather than from an item that has not loaded yet,
  /// which is how repeated skips walked back a whole track each (PP-5401).
  private func rebuildAndSeek(to position: TrackPosition, completion: ((TrackPosition?) -> Void)?) {
    queuedTrackPosition = position
    let finish: (TrackPosition?) -> Void = { [weak self] result in
      // A later skip has replaced the target; its own seek clears it.
      if self?.queuedTrackPosition == position {
        self?.queuedTrackPosition = nil
      }
      completion?(result)
    }
    rebuildPlayerQueueAndNavigate(to: position, shouldResumePlayback: false) { [weak self] success in
      guard let self, success else {
        finish(nil)
        return
      }
      performSeek(to: position, completion: finish)
    }
  }

  public func navigateToItem(at index: Int, with timestamp: TimeInterval, completion: ((Bool) -> Void)? = nil) {
    let shouldPlay = avQueuePlayer.rate > 0

    avQueuePlayer.pause()

    for _ in 0..<index {
      avQueuePlayer.advanceToNextItem()
    }

    guard let currentItem = avQueuePlayer.currentItem else {
      completion?(false)
      return
    }

    // Wait for item to be ready before seeking
    if currentItem.status == .readyToPlay {
      performSeekOnItem(currentItem, to: timestamp, shouldPlay: shouldPlay, completion: completion)
    } else {
      waitForItemReady(currentItem, timeout: 10.0) { [weak self] ready in
        if ready {
          self?.performSeekOnItem(currentItem, to: timestamp, shouldPlay: shouldPlay, completion: completion)
        } else {
          ATLog(.error, "OpenAccessPlayer: Item failed to become ready")
          completion?(false)
        }
      }
    }
  }
  
  private func performSeekOnItem(_ item: AVPlayerItem, to timestamp: TimeInterval, shouldPlay: Bool, completion: ((Bool) -> Void)?) {
    let seekTime = CMTime(seconds: timestamp, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    item.seek(to: seekTime) { success in
      if success {
        if shouldPlay {
          self.avQueuePlayer.play()
        }
        self.restorePlaybackRateAfterSeek(wasPlaying: shouldPlay)
        completion?(true)
      } else {
        completion?(false)
      }
    }
  }
  
  func waitForItemReady(_ item: AVPlayerItem, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
    if item.status == .failed {
      ATLog(.error, "OpenAccessPlayer: Item already failed - \(item.error?.localizedDescription ?? "unknown")")
      handleItemLoadFailure(item)
      completion(false)
      return
    }

    // The wait ends on the first of {timeout, .readyToPlay, .failed}. The status
    // paths cancel the timeout, and the timeout stops the status observation,
    // so an item that fails or becomes ready after the timeout does not
    // complete the wait a second time. This relies on both arriving on one
    // queue: the timeout runs on main, and AVPlayerItem.h (NS_SWIFT_UI_ACTOR)
    // says status KVO is serialized on the player's queue, "by default ... the
    // main queue". That is a default, not a guarantee; the once-guards on the
    // async bridges (`makeOnceCompletion`) are the safety net if it changes.
    var observation: NSKeyValueObservation?

    let timeoutWorkItem = DispatchWorkItem { [weak self] in
      observation?.invalidate()
      ATLog(.warn, "OpenAccessPlayer: Item ready timeout after \(timeout)s")
      self?.handleItemLoadFailure(item)
      completion(false)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

    observation = item.observe(\.status, options: [.new]) { [weak self] observedItem, change in
      guard let self else { return }

      if observedItem.status == .readyToPlay {
        timeoutWorkItem.cancel()
        observation?.invalidate()
        completion(true)
      } else if observedItem.status == .failed {
        ATLog(.error, "OpenAccessPlayer: Item load failed - \(observedItem.error?.localizedDescription ?? "unknown")")
        timeoutWorkItem.cancel()
        observation?.invalidate()
        self.handleItemLoadFailure(observedItem)
        completion(false)
      }
    }
  }

  /// Unified failure path for items that either arrived in `.failed` status or
  /// transitioned to it while we were waiting. Auth failures trigger a bearer-
  /// token refresh + queue rebuild; everything else surfaces as `.failed` on
  /// `playbackStatePublisher` so the manager can stop the now-playing timer
  /// and the app can present a retry UI instead of silently ticking.
  private func handleItemLoadFailure(_ item: AVPlayerItem) {
    recordItemFailure(item.error as NSError?)
    if isItemAuthFailure(item), fulfillURL != nil {
      refreshBearerTokenAndRebuildQueue()
      return
    }
    avQueuePlayer.pause()
    let errorPosition = currentTrackPosition ?? lastKnownPosition ?? queuedTrackPosition
    let error = item.error ?? NSError(
      domain: OpenAccessPlayerErrorDomain,
      code: OpenAccessPlayerError.unknown.rawValue,
      userInfo: [NSLocalizedDescriptionKey: "Audiobook chapter failed to load"]
    )
    playbackStatePublisher.send(.failed(errorPosition, error))
  }

  private func isItemAuthFailure(_ item: AVPlayerItem) -> Bool {
    guard let error = item.error as? NSError else { return false }
    if error.code == NSURLErrorUserAuthenticationRequired ||
       error.code == NSURLErrorUserCancelledAuthentication {
      return true
    }
    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? NSError {
      return underlyingError.code == NSURLErrorUserAuthenticationRequired ||
             underlyingError.code == NSURLErrorUserCancelledAuthentication
    }
    return false
  }

  /// Async protocol surface — translates the requested fractional progress
  /// into an absolute clamped `TrackPosition` and delegates to the existing
  /// callback `seekTo`. Returns nil when no current position / chapter
  /// can be resolved (matches the prior callback's nil semantics).
  func move(to value: Double) async -> TrackPosition? {
    guard let currentTrackPosition = currentTrackPosition,
          let currentChapter = try? tableOfContents.chapter(forPosition: currentTrackPosition)
    else {
      // Preserve prior callback behaviour: when no chapter context is
      // available, surface whatever currentTrackPosition we have (may be nil)
      // so callers don't get a misleading "no position" signal.
      return currentTrackPosition
    }

    let chapterDuration = currentChapter.duration ?? currentChapter.position.track.duration
    let chapterStartTimestamp = currentChapter.position.timestamp

    let offsetWithinChapter = value * chapterDuration
    let absoluteTimestamp = chapterStartTimestamp + offsetWithinChapter

    // BOUNDARY VALIDATION: Ensure we don't seek beyond chapter boundaries
    let maxTimestamp = chapterStartTimestamp + chapterDuration
    let trackDuration = currentChapter.position.track.duration
    let clampedTimestamp = min(absoluteTimestamp, min(maxTimestamp, trackDuration))

    let newPosition = TrackPosition(
      track: currentChapter.position.track,
      timestamp: clampedTimestamp,
      tracks: currentTrackPosition.tracks
    )

    // Use enhanced logging system
    logSeek(
      action: "SLIDER_DRAG",
      from: currentTrackPosition,
      to: newPosition,
      sliderValue: value,
      success: true
    )

    return await withCheckedContinuation { (continuation: CheckedContinuation<TrackPosition?, Never>) in
      seekTo(position: newPosition, completion: Self.makeOnceCompletion(
        { (result: TrackPosition?) in continuation.resume(returning: result) },
        duplicateWarning: "OpenAccessPlayer.move(to:): seek completion fired more than once; ignoring duplicate"
      ))
    }
  }

  public func navigateToPosition(
    _ position: TrackPosition,
    in items: [AVPlayerItem],
    completion: ((TrackPosition?) -> Void)?
  ) {
    guard let index = items.firstIndex(where: { $0.trackIdentifier == position.track.key }) else {
      completion?(nil)
      return
    }

    let shouldPlay = avQueuePlayer.rate > 0
    avQueuePlayer.pause()

    if avQueuePlayer.currentItem != items[index] {
      let currentIndex = items.firstIndex(where: { $0 == avQueuePlayer.currentItem }) ?? 0

      if index < currentIndex {
        rebuildPlayerQueueAndNavigate(to: position, shouldResumePlayback: false) { _ in
          completion?(position)
        }
      } else {
        for _ in currentIndex..<index {
          avQueuePlayer.advanceToNextItem()
        }
        fillQueue()
      }
    }

    let seekTime = CMTime(seconds: position.timestamp, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    avQueuePlayer.seek(to: seekTime) { success in
      if success && shouldPlay {
        self.avQueuePlayer.play()
      }
      self.restorePlaybackRateAfterSeek(wasPlaying: shouldPlay, landedAt: success ? position : nil)

      DispatchQueue.main.async {
        completion?(success ? position : nil)
      }
    }
  }

  public func restorePlaybackRate() {
    avQueuePlayer.rate = PlaybackRate.convert(rate: playbackRate)
  }

  /// Leaves a book that the patron paused alone, and reports where it landed:
  /// the periodic position runs only while audio plays. `wasPlaying` is false
  /// for a playing book too when another seek has paused the player.
  private func restorePlaybackRateAfterSeek(wasPlaying: Bool, landedAt position: TrackPosition? = nil) {
    guard wasPlaying || !isPausedByPatron.value else {
      if let position {
        DispatchQueue.main.async { self.positionSubject.send(position) }
      }
      return
    }
    restorePlaybackRate()
  }

  public func handlePlaybackEnd(currentTrack _: any Track, completion: ((TrackPosition?) -> Void)?) {
    guard let currentTrackPosition, let firstTrack = currentTrackPosition.tracks.first else {
      completion?(nil)
      return
    }
    
    let beginningPosition = TrackPosition(
      track: firstTrack,
      timestamp: 0.0,
      tracks: currentTrackPosition.tracks
    )
    
    playbackStatePublisher.send(.bookCompleted)
    
    lastKnownPosition = beginningPosition
    
    DispatchQueue.main.async { [weak self] in
      self?.playbackStatePublisher.send(.stopped(beginningPosition))
    }
    
    avQueuePlayer.pause()
    
    completion?(beginningPosition)
  }

  /// Create a single player item from a track
  private func createPlayerItem(from track: any Track) -> AVPlayerItem? {
    if let fileStatus = assetFileStatus(track.downloadTask) {
      switch fileStatus {
      case let .saved(urls):
        guard let url = urls.first else {
          return nil
        }
        let playerItem = AVPlayerItem(url: url)
        playerItem.audioTimePitchAlgorithm = .timeDomain
        playerItem.trackIdentifier = track.key
        return playerItem
      case .missing, .unknown:
        break
      }
    }
    if let remote = track.urls?.first {
      let asset: AVURLAsset
      let scopeHost = tableOfContents.manifest.originHost
      let hostMatches = scopeHost == nil || remote.host == scopeHost
      if let token = bearerToken, hostMatches {
        let headers = ["Authorization": "Bearer \(token)"]
        let options = ["AVURLAssetHTTPHeaderFieldsKey": headers]
        asset = AVURLAsset(url: remote, options: options)
      } else {
        asset = AVURLAsset(url: remote)
      }
      
      let playerItem = AVPlayerItem(asset: asset)
      playerItem.audioTimePitchAlgorithm = .timeDomain
      playerItem.trackIdentifier = track.key
      return playerItem
    }
    return nil
  }

  public func buildPlayerItems(fromTracks tracks: [any Track]) -> [AVPlayerItem] {
    var items = [AVPlayerItem]()
    for track in tracks {
      if let item = createPlayerItem(from: track) {
        items.append(item)
      } else {
        listenForDownloadCompletion(task: track.downloadTask)
      }
    }
    return items
  }

  /// Registers the session handlers and the status observers once. A second
  /// call adds nothing, so one system event runs each handler once.
  public func addPlayerObservers() {
    guard !isObservingPlayerStatus else {
      return
    }
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAudioSessionInterruption(_:)),
      name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance()
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAudioSessionRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance()
    )

    playerStatusObservation = avQueuePlayer.observe(\.status, options: [.new, .old]) { [weak self] player, _ in
      let status = player.status
      Task { @MainActor in
        guard let self else { return }
        switch status {
        case .readyToPlay: self.playerIsReady = .readyToPlay
        case .failed: self.playerIsReady = .failed
        default: break
        }
      }
    }
    playerRateObservation = avQueuePlayer.observe(\.rate, options: [.new, .old]) { [weak self] player, _ in
      let raw = Int(player.rate)
      Task { @MainActor in
        guard let self, let rate = PlaybackRate(rawValue: raw) else { return }
        self.savePlaybackRate(rate: rate)
      }
    }
    isObservingPlayerStatus = true

    observeCurrentItemStatus()

    // Add fast periodic time observer for UI updates (0.25s = 4 updates/second for smooth slider)
    addPeriodicTimeObserver()
  }

  /// Re-arm `currentItemStatusObservation` whenever the queue player advances
  /// to a new item. Emits `.failed` on `playbackStatePublisher` if the item
  /// transitions to `.failed` — the necessary counterpart to `waitForItemReady`
  /// for the streaming paths (`performSeek`, `navigateToPosition`) where
  /// `seek(to:)` returns success before we know the HTTP load will succeed.
  private func observeCurrentItemStatus() {
    currentItemObservation = avQueuePlayer.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
      self?.attachStatusObserverToCurrentItem()
    }
    attachStatusObserverToCurrentItem()
  }

  private func attachStatusObserverToCurrentItem() {
    currentItemStatusObservation?.invalidate()
    currentItemStatusObservation = nil
    guard let item = avQueuePlayer.currentItem else { return }
    currentItemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
      guard let self, observedItem.status == .failed else { return }
      ATLog(.error, "OpenAccessPlayer: Current item transitioned to failed - \(observedItem.error?.localizedDescription ?? "unknown")")
      self.handleItemLoadFailure(observedItem)
    }
  }
  
  private func addPeriodicTimeObserver() {
    // Remove existing observer if any
    if let token = timeObserverToken {
      avQueuePlayer.removeTimeObserver(token)
      timeObserverToken = nil
    }
    
    // 0.25 seconds = smooth UI updates without excessive overhead
    let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    
    timeObserverToken = avQueuePlayer.addPeriodicTimeObserver(
      forInterval: interval,
      queue: .main
    ) { [weak self] time in
      guard let self = self,
            avQueuePlayer.rate > 0,  // Only emit while playing
            let position = currentTrackPosition
      else {
        return
      }
      positionSubject.send(position)
    }
  }

  func removePlayerObservers() {
    guard isObservingPlayerStatus else {
      return
    }
    NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
    playerStatusObservation?.invalidate()
    playerStatusObservation = nil
    playerRateObservation?.invalidate()
    playerRateObservation = nil
    isObservingPlayerStatus = false

    currentItemObservation?.invalidate()
    currentItemObservation = nil
    currentItemStatusObservation?.invalidate()
    currentItemStatusObservation = nil

    // Remove periodic time observer
    if let token = timeObserverToken {
      avQueuePlayer.removeTimeObserver(token)
      timeObserverToken = nil
    }
  }

  /// Observes AVPlayerItem failures to detect bearer token expiration during streaming.
  private func addItemFailedObserver() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleItemFailedToPlay(_:)),
      name: .AVPlayerItemFailedToPlayToEndTime,
      object: nil
    )
  }

  @objc private func handleItemFailedToPlay(_ notification: Notification) {
    guard let item = notification.object as? AVPlayerItem,
          avQueuePlayer.items().contains(item),
          let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
    else {
      return
    }
    recordItemFailure(error)

    let isAuthError = error.domain == NSURLErrorDomain && error.code == NSURLErrorUserAuthenticationRequired
    let isAccessDenied = error.domain == NSURLErrorDomain && error.code == NSURLErrorUserCancelledAuthentication

    if (isAuthError || isAccessDenied), fulfillURL != nil {
      ATLog(.warn, "OpenAccessPlayer: Streaming auth failure detected, attempting token refresh")
      refreshBearerTokenAndRebuildQueue()
    }
  }

  /// Refreshes the bearer token from the stored CM fulfill URL and rebuilds the player queue.
  func refreshBearerTokenAndRebuildQueue() {
    guard let fulfillURL, !isRefreshingToken else { return }

    isRefreshingToken = true
    let savedPosition = currentTrackPosition ?? lastKnownPosition
    pauseForOwnReason()

    var request = URLRequest(url: fulfillURL)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    if let authToken = PalaceAuthTokenProvider.currentToken {
      request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
    }

    let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }

      // isRefreshingToken is main-actor state; this callback runs on the
      // URLSession delegate queue.
      defer { DispatchQueue.main.async { self.isRefreshingToken = false } }

      let statusCode = (response as? HTTPURLResponse)?.statusCode
      guard let data, error == nil,
            statusCode == 200,
            let dictionary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let newToken = dictionary["access_token"] as? String
      else {
        ATLog(.error, "OpenAccessPlayer: Bearer token refresh failed (status: \(statusCode ?? -1), error: \(error?.localizedDescription ?? "none"))")
        DispatchQueue.main.async {
          self.handlePlaybackError(.authenticationRequired)
        }
        return
      }

      ATLog(.info, "OpenAccessPlayer: Bearer token refreshed successfully")
      self.bearerToken = newToken
      self.tableOfContents.tracks.token = newToken

      DispatchQueue.main.async {
        self.rebuildPlayerQueueAndNavigate(
          to: savedPosition,
          shouldResumePlayback: true
        )
      }
    }
    task.resume()
  }

  public func performSeek(to position: TrackPosition, completion: ((TrackPosition?) -> Void)?) {
    let epsilon: TimeInterval = 0.1
    let maxSafeTimestamp = position.track.duration - epsilon
    let safeTimestamp = min(position.timestamp, maxSafeTimestamp)

    if position.timestamp >= (position.track.duration - epsilon) &&
      tableOfContents.tracks.nextTrack(position.track) == nil
    {
      recordPlaybackEnd(at: position.track)
      handlePlaybackEnd(currentTrack: position.track, completion: completion)
      return
    }

    let shouldPlay = avQueuePlayer.rate > 0
    avQueuePlayer.pause()

    let cmTime = CMTime(seconds: safeTimestamp, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    avQueuePlayer.seek(to: cmTime) { [weak self] success in
      guard let self = self else {
        completion?(nil)
        return
      }
      
      if success {
        if shouldPlay {
          self.avQueuePlayer.play()
        }
        let actualPosition = TrackPosition(track: position.track, timestamp: safeTimestamp, tracks: position.tracks)
        self.restorePlaybackRateAfterSeek(wasPlaying: shouldPlay, landedAt: actualPosition)
        completion?(actualPosition)
      } else {
        completion?(nil)
      }
    }
  }
}

extension OpenAccessPlayer {
  private func playbackBegan(trackPosition: TrackPosition) {
    playbackStatePublisher.send(.started(trackPosition))
  }

  private func playbackStopped(trackPosition: TrackPosition) {
    playbackStatePublisher.send(.stopped(trackPosition))
  }

  /// Configures the shared audio session only; the session notifications are
  /// registered in `addPlayerObservers`.
  public func setupAudioSession() {
    let session = AVAudioSession.sharedInstance()
    let configure: () -> Void = {
      do {
        if session.category != .playback || session.mode != .spokenAudio {
          try session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP, .allowAirPlay])
        }
        if !session.isOtherAudioPlaying {
          try session.setActive(true, options: [])
        }
      } catch let error as NSError {
        // Error -50 (kAudio_ParamError) is a known issue that can occur during
        // audio session configuration in certain app states (backgrounding, route changes).
        // These are recoverable - the audio system will retry automatically.
        // -50 = kAudio_ParamError, 560557684 = kAudioServicesNoHardwareError
        let knownRecoverableErrors: Set<Int> = [-50, 560557684]
        if knownRecoverableErrors.contains(error.code) {
          ATLog(.debug, "🔊 AudioSession configuration deferred (recoverable): \(error.localizedDescription)")
        } else {
          ATLog(.error, "🔊 AudioSession setup failed: \(error)")
        }
      }
    }

    // Use async dispatch to avoid potential deadlock if main thread is blocked.
    // Audio session configuration is safe to do asynchronously since AVAudioSession
    // handles its own internal synchronization.
    if Thread.isMainThread {
      configure()
    } else {
      DispatchQueue.main.async { configure() }
    }
  }

  /// The audio session can post on a secondary thread. The handlers change
  /// player state, so they run on the main thread.
  @objc private func handleAudioSessionInterruption(_ notification: Notification) {
    // Read whether audio was playing when the interruption was posted: by the
    // time the main thread runs, AVFoundation may already have set the rate to
    // 0, and the resume decision would see a pause the patron never made.
    let playingWhenPosted = isPlaying
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.handleAudioSessionInterruption(notification, playingWhenPosted: playingWhenPosted)
      }
      return
    }
    handleAudioSessionInterruption(notification, playingWhenPosted: playingWhenPosted)
  }

  private func handleAudioSessionInterruption(_ notification: Notification, playingWhenPosted: Bool) {
    guard let userInfo = notification.userInfo,
          let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: typeValue)
    else {
      return
    }

    switch type {
    case .began:
      wasPlayingBeforeInterruption = playingWhenPosted
      ATLog(.warn, "System audio interruption began (wasPlaying: \(wasPlayingBeforeInterruption)).")
      stopRecorder.record(.interruptionBegan(wasPlaying: wasPlayingBeforeInterruption))
    case .ended:
      ATLog(.warn, "System audio interruption ended.")

      // Re-activate the audio session after any interruption
      do {
        try AVAudioSession.sharedInstance().setActive(true, options: [])
      } catch {
        ATLog(.error, "Failed to re-activate audio session after interruption: \(error)")
      }

      let options: AVAudioSession.InterruptionOptions = {
        guard let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt else {
          return []
        }
        return AVAudioSession.InterruptionOptions(rawValue: optionsValue)
      }()

      // Resume if the system says we should, OR if we were actively playing
      // before the interruption. Many interruptions (Siri, declined calls)
      // don't set .shouldResume even though resumption is safe.
      if options.contains(.shouldResume) || wasPlayingBeforeInterruption {
        ATLog(.info, "Resuming playback after interruption (shouldResume: \(options.contains(.shouldResume)), wasPlaying: \(wasPlayingBeforeInterruption))")
        stopRecorder.recordInterruptionResumed()
        play()
      } else {
        stopRecorder.record(.interruptionEndedWithoutResume(options: options.rawValue))
      }
      wasPlayingBeforeInterruption = false
    default: ()
    }
  }

  @objc private func handleAudioSessionRouteChange(_ notification: Notification) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.handleAudioSessionRouteChange(notification) }
      return
    }
    guard let userInfo = notification.userInfo,
          let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
          let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
    else {
      return
    }

    switch reason {
    case .newDeviceAvailable:
      let session = AVAudioSession.sharedInstance()
      for output in session.currentRoute.outputs {
        switch output.portType {
        case AVAudioSession.Port.headphones, AVAudioSession.Port.bluetoothA2DP:
          play()
        default: ()
        }
      }
    case .oldDeviceUnavailable:
      let previousRoute = userInfo[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
      // Recorded for every lost output, not only the two this handler pauses
      // for: AVFoundation pauses the player itself when a route goes away.
      stopRecorder.record(.routeChange(
        reason: reason,
        previousOutputs: previousRoute?.outputs ?? [],
        newOutputs: AVAudioSession.sharedInstance().currentRoute.outputs
      ))
      if let previousRoute {
        for output in previousRoute.outputs {
          switch output.portType {
          case AVAudioSession.Port.headphones, AVAudioSession.Port.bluetoothA2DP:
            pauseForOwnReason()
          default: ()
          }
        }
      }
    default: ()
    }
  }

  private func createPlayerItem(files: [URL]) -> AVPlayerItem? {
    guard files.count > 1 else {
      let item = AVPlayerItem(url: files[0])
      // PP-4518: preserve narrator pitch across the full 0.5×–3.0× range.
      item.audioTimePitchAlgorithm = .timeDomain
      return item
    }

    let composition = AVMutableComposition()
    let compositionAudioTrack = composition.addMutableTrack(
      withMediaType: .audio,
      preferredTrackID: kCMPersistentTrackID_Invalid
    )

    do {
      for (index, file) in files.enumerated() {
        let asset = AVAsset(url: file)
        if index == files.count - 1 {
          try compositionAudioTrack?.insertTimeRange(
            CMTimeRangeMake(start: .zero, duration: asset.duration),
            of: asset.tracks(withMediaType: .audio)[0],
            at: compositionAudioTrack?.asset?.duration ?? .zero
          )
        } else {
          try compositionAudioTrack?.insertTimeRange(
            CMTimeRangeMake(start: .zero, duration: asset.duration),
            of: asset.tracks(withMediaType: .audio)[0],
            at: compositionAudioTrack?.asset?.duration ?? .zero
          )
        }
      }
    } catch {
      ATLog(.error, "Player not yet ready. QueuedToPlay = true.")
      return nil
    }

    let item = AVPlayerItem(asset: composition)
    // PP-4518: preserve narrator pitch across the full 0.5×–3.0× range.
    item.audioTimePitchAlgorithm = .timeDomain
    return item
  }

  @objc func playerItemDidReachEnd(_ notification: Notification) {
    guard let endedItem = notification.object as? AVPlayerItem,
          let endedTrackKey = endedItem.trackIdentifier,
          let endedTrack = tableOfContents.track(forKey: endedTrackKey)
    else {
      return
    }

    let endedPosition = TrackPosition(track: endedTrack, timestamp: endedTrack.duration, tracks: tableOfContents.tracks)
    // `preferChapterEndingHere` keeps this handler's decision exactly as it was
    // before PP-4948 flipped the boundary tie-break. See the note on
    // `chapter(forPosition:preferChapterEndingHere:)`: without it, `.completed`
    // below becomes reachable at every chapter boundary, which pauses playback
    // and rewinds the saved position by a chapter.
    let currentChapter = try? tableOfContents.chapter(
      forPosition: endedPosition, preferChapterEndingHere: true
    )

    // Check if next track is in the same chapter - if so, navigate explicitly
    if let nextTrack = tableOfContents.tracks.nextTrack(endedTrack) {
      let nextStart = TrackPosition(track: nextTrack, timestamp: 0.0, tracks: tableOfContents.tracks)
      // UNPINNED, unlike the `endedPosition` resolution above, and the
      // asymmetry is the whole mechanism. Both sides pinned resolve to the same
      // chapter at a boundary, so the comparison below always said "the chapter
      // continues" and `.completed` was unreachable anywhere but the end of a
      // book. Resolving the ended side to the chapter that ENDS at the boundary
      // and the upcoming side to the chapter that BEGINS there makes them
      // differ exactly when a chapter really has finished — and keeps
      // `.completed` naming the chapter that actually ended rather than the one
      // about to start. Unpinning BOTH would fire the signal with the wrong
      // chapter attached. Measured in `ChapterBoundaryResolutionTests`.
      let nextChapter = try? tableOfContents.chapter(forPosition: nextStart)

      if let cur = currentChapter, let nxt = nextChapter, cur == nxt {
        // Same chapter continues on next track - navigate explicitly
        // CRITICAL: Don't use advanceToNextItem() - AVQueuePlayer's internal order
        // may not match our logical track order
        let wasPlaying = avQueuePlayer.rate > 0
        rebuildPlayerQueueAndNavigate(to: nextStart, shouldResumePlayback: wasPlaying)
        return
      }
    }

    // Chapter completed - notify and move to next chapter
    fillQueue()
    if let completedChapter = currentChapter {
      playbackStatePublisher.send(.completed(completedChapter))
    }

    if let curChapter = currentChapter {
      let nextChapter = tableOfContents.nextChapter(after: curChapter)
      
      if let nextChapter = nextChapter {
        playCallback(at: nextChapter.position, completion: nil)
      } else {
        recordPlaybackEnd(at: endedTrack)
        handlePlaybackEnd(currentTrack: endedTrack, completion: nil)
      }
    } else {
      recordPlaybackEnd(at: endedTrack)
      handlePlaybackEnd(currentTrack: endedTrack, completion: nil)
    }
  }

  // MARK: - Stop reasons

  func recordPlaybackEnd(at endedTrack: any Track) {
    stopRecorder.record(.itemEnded(
      trackIndex: endedTrack.index,
      isLastTrack: tableOfContents.tracks.nextTrack(endedTrack) == nil
    ))
  }

  /// The error's domain and code only: its description can carry a URL.
  private func recordItemFailure(_ error: NSError?) {
    stopRecorder.record(.itemFailed(errorDomain: error?.domain ?? "none", code: error?.code ?? 0))
  }

  private func pauseForOwnReason() {
    isPausingForOwnReason = true
    defer { isPausingForOwnReason = false }
    pause()
  }
}
