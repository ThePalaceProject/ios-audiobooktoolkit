//
//  LCPStreamingPlayer.swift
//  PalaceAudiobookToolkit
//
//  LCP streaming player using custom URLs and resource loader.
//

import AVFoundation
import Combine
import Foundation
import ObjectiveC
import ReadiumShared

/// LCP streaming player that uses custom lcp:// URLs with resource loader
class LCPStreamingPlayer: OpenAccessPlayer, StreamingCapablePlayer {
  // MARK: - StreamingCapablePlayer conformance

  public func setStreamingProvider(_ provider: StreamingResourceProvider) {
    streamingProvider = provider
    sharedResourceLoader = LCPResourceLoaderDelegate(provider: provider)
  }

  /// Predicts a slow start from positive evidence that this chapter's bytes
  /// are not nearby: the track cannot be played from disk, the archive is
  /// remote, and its opening bytes are not in the byte-range cache.
  ///
  /// An earlier version keyed the last clause on whether a plaintext LENGTH
  /// was known, reasoning that the length cache and the byte cache fill
  /// together. They do not: the app learns every track's length from the
  /// archive directory in one pass costing about 2.5 kB per track and no
  /// audio, so after one resolution every track has a length and the predicate
  /// answered "fast" for exactly the cold chapter it was built for. Measured
  /// on device 2026-10-19: all 32 lengths resolved before playback, and no
  /// panel appeared on a first-ever stream.
  ///
  /// A cold opening read costs one archive fill — 6 MB, the floor
  /// `max(per-track window, Readium's archive buffer)` imposes on a packaged
  /// archive — and at a few Mbps that is the whole wait.
  ///
  /// Conservative on purpose: answering true wrongly puts a panel in front of
  /// a quick chapter, which is the flicker the delay rule removed, so every
  /// clause has to hold.
  public var expectsSlowChapterStart: Bool {
    guard let position = queuedTrackPosition ?? currentTrackPosition else { return false }
    return expectsSlowChapterStart(at: position)
  }

  /// The prediction for a named chapter, which is what a selection needs: the
  /// patron has chosen a track the player has not started loading yet.
  public func expectsSlowChapterStart(at position: TrackPosition) -> Bool {
    guard let provider = streamingProvider,
          let href = position.track.urls?.first.map(LCPResourceLoaderDelegate.requestedHref(for:))
    else { return false }
    return Self.expectsSlowChapterStart(
      trackIsLocallyPlayable: trackIsLocallyPlayable(position.track),
      isServingRemoteArchive: isServingRemoteArchive,
      headIsCached: provider.trackHeadIsCached(forHref: href)
    )
  }

  /// The prediction itself, over the three facts that decide it.
  ///
  /// Pure so each clause can be stated and tested on its own: the property
  /// above cannot be driven without a position, a provider and a track URL,
  /// and a predicate whose clauses are only reachable together is a predicate
  /// whose clauses are not really tested.
  nonisolated static func expectsSlowChapterStart(
    trackIsLocallyPlayable: Bool,
    isServingRemoteArchive: Bool,
    headIsCached: Bool
  ) -> Bool {
    guard !trackIsLocallyPlayable else { return false }
    guard isServingRemoteArchive else { return false }
    return !headIsCached
  }

  /// No provider means no streaming session, so there is no remote archive to
  /// defer work for.
  public var isServingRemoteArchive: Bool {
    guard let streamingProvider else { return false }
    return !streamingProvider.archiveIsLocalFile()
  }

  private weak var streamingProvider: StreamingResourceProvider?
  private let resourceLoaderQueue = DispatchQueue(label: "com.palace.lcp-streaming-loader", qos: .userInitiated)
  /// Replaces a `private static var … : UInt8 = 0` passed as `&Self…`, which
  /// strict concurrency checking diagnoses as global mutable state.
  private static let resourceLoaderAssocKey = AssociatedObjectKey()
  private let decryptionDelegate: DRMDecryptor?

  public var decryptor: DRMDecryptor? {
    decryptionDelegate
  }

  private var forceStreamingTrackKeys = Set<String>()
  private let compositionQueue = DispatchQueue(label: "com.palace.lcp.local-composition", qos: .userInitiated)

  private var sharedResourceLoader: LCPResourceLoaderDelegate?
  private var isObservingTimeControlStatus = false
  private var suppressAudibleUntilPlaying = false
  private var lastStartedItemKey: String?
  // Internal (not private) so the test target's @testable import can read
  // it from the contract tests — verifies that seekTo's same-track
  // fast-path flag is still set/cleared post-async-migration.
  internal var isSeekingWithinSameTrack = false
  private var loadTimeoutWorkItem: DispatchWorkItem?

  /// Whether a streaming load the provider has been told about is still open.
  /// Internal so the lifecycle tests can read it alongside the provider's
  /// begin/end counts.
  internal var streamingLoadIsOpen = false

  /// How long a streaming load may deliver no bytes before it is failed.
  static let defaultLoadProgressWindow: TimeInterval = 30.0

  /// Ceiling on one streaming load, however many bytes keep arriving.
  ///
  /// Three progress windows, and the same budget `LCPResourceLoaderDelegate`
  /// gives one request's inactivity (`stallTimeout`, 90 s), so a transfer that
  /// has genuinely stopped is reported by the loader with the transport's own
  /// cause rather than replaced by this backstop's "Timed out waiting for LCP
  /// publication to load".
  ///
  /// So the ceiling is not a free parameter: it is `stallTimeout`. Below it,
  /// this backstop would pre-empt the loader and the patron would be told the
  /// publication timed out when the real cause was a transport failure the
  /// loader was about to name. Above it, the loader has already failed every
  /// request and there is nothing left for the extra wait to recover.
  static let defaultLoadCeiling: TimeInterval = 90.0

  /// Overridable so the lifecycle tests can drive the timeout without waiting
  /// the shipped 30 seconds for each exit path.
  var loadProgressWindow: TimeInterval { Self.defaultLoadProgressWindow }
  var loadCeiling: TimeInterval { Self.defaultLoadCeiling }

  /// Decrypted bytes the resource loader has served so far, or 0 when there is
  /// no loader. Two samples are compared, so the absolute value is irrelevant.
  var streamedBytesServed: Int { sharedResourceLoader?.bytesServed ?? 0 }

  // MARK: - Streaming load lifecycle

  /// Ending a load is keyed on the flag every exit already sets, rather than on
  /// each exit remembering to call `finishStreamingLoad()`: there are eight of
  /// them and a ninth added later would otherwise leave the patron's
  /// background download suspended with nobody to resume it. Teardown and the
  /// nothing-was-enqueued error path do not touch the flag, so those two call
  /// it directly.
  override var isLoaded: Bool {
    get { super.isLoaded }
    set {
      super.isLoaded = newValue
      if newValue { finishStreamingLoad() }
    }
  }

  /// Tells the provider a load the patron is waiting on has started, so it can
  /// yield the link to it (PP-5367). Idempotent: a load already announced is
  /// not announced twice, which is what keeps begin/end balanced without every
  /// exit path having to agree on who calls which.
  func beginStreamingLoad() {
    guard !streamingLoadIsOpen else { return }
    streamingLoadIsOpen = true
    streamingProvider?.streamingLoadDidBegin()
  }

  /// The counterpart. Also idempotent, so an exit path may be reached twice —
  /// a late seek completion after the timeout already fired, say — without
  /// releasing the provider twice.
  func endStreamingLoad() {
    guard streamingLoadIsOpen else { return }
    streamingLoadIsOpen = false
    streamingProvider?.streamingLoadDidEnd()
  }

  // MARK: - What a chapter start spent its time on

  /// One chapter start, as the exported log reports it.
  ///
  /// The serve reports say what a request cost in total. They cannot say how
  /// long the patron sat looking at a player before audio came out, which is
  /// the thing being complained about, so these two intervals are measured
  /// directly: to the first byte reaching AVFoundation, and to audio sounding.
  struct ChapterStartReport: Equatable {
    let trackKey: String
    /// Load start to audio sounding, or nil if it never did.
    let audibleAfter: TimeInterval?
    /// Load start to the first byte the resource loader handed over, or nil if
    /// none did.
    let firstByteAfter: TimeInterval?
    let bytesBeforeAudio: Int
    /// How long the start was observed, which is what "never" is measured in.
    let observedFor: TimeInterval

    var description: String {
      let audible = audibleAfter.map { String(format: "audible %.1fs after the load began", $0) }
        ?? String(format: "never became audible in %.1fs", observedFor)
      let firstByte = firstByteAfter.map { String(format: "first byte %.1fs after", $0) }
        ?? "no byte reached AVFoundation"
      return "LCP chapter start for \(trackKey): \(audible); \(firstByte); "
        + "\(bytesBeforeAudio) byte(s) served before audio"
    }
  }

  private var chapterStartSampler: Timer?
  private var chapterStartTrackKey: String?
  private var chapterStartedAt: Date?

  static let chapterStartSampleInterval: TimeInterval = 0.25

  /// Starts timing a chapter the patron is waiting on.
  func beginChapterStartSampling(trackKey: String, at date: Date = Date()) {
    chapterStartSampler?.invalidate()
    chapterStartTrackKey = trackKey
    chapterStartedAt = date
    sharedResourceLoader?.markChapterLoadStart(trackKey: trackKey, at: date)
    chapterStartSampler = Timer.scheduledTimer(
      withTimeInterval: Self.chapterStartSampleInterval, repeats: true
    ) { [weak self] _ in
      guard let self, self.isPlayingAudibly else { return }
      self.reportChapterStart(becameAudible: true)
    }
  }

  /// Ends the timing. Reports what happened, including a start that never
  /// sounded, which is the case worth having in the log.
  func endChapterStartSampling() {
    guard chapterStartSampler != nil else { return }
    reportChapterStart(becameAudible: false)
  }

  func chapterStartReport(becameAudible: Bool, now: Date = Date()) -> ChapterStartReport? {
    guard let trackKey = chapterStartTrackKey, let startedAt = chapterStartedAt else { return nil }
    let mark = sharedResourceLoader?.chapterLoadMark
    return ChapterStartReport(
      trackKey: trackKey,
      audibleAfter: becameAudible ? now.timeIntervalSince(startedAt) : nil,
      firstByteAfter: mark?.firstByteAt.map { $0.timeIntervalSince(startedAt) },
      bytesBeforeAudio: max(0, (sharedResourceLoader?.bytesServed ?? 0) - (mark?.bytesAtStart ?? 0)),
      observedFor: now.timeIntervalSince(startedAt)
    )
  }

  private func reportChapterStart(becameAudible: Bool) {
    chapterStartSampler?.invalidate()
    chapterStartSampler = nil
    // At `.error` like the other per-chapter lines: only error and fault reach
    // the log a patron can export.
    if let report = chapterStartReport(becameAudible: becameAudible) {
      ATLog(.error, report.description)
    }
    chapterStartTrackKey = nil
    chapterStartedAt = nil
  }

  /// One exit from a streaming load: disarm its timeout and release the
  /// provider. Called from every path that leaves the load — loaded, failed,
  /// timed out, rebuilt, torn down — because a load left open leaves the
  /// patron's background download suspended.
  func finishStreamingLoad() {
    loadTimeoutWorkItem?.cancel()
    loadTimeoutWorkItem = nil
    endChapterStartSampling()
    endStreamingLoad()
  }

  /// Whether a load that has not finished within its progress window is still
  /// worth waiting for.
  ///
  /// The window alone cannot tell a stalled load from a slow one, and failing
  /// a slow one loses the book. Bytes arriving since the last check is the
  /// discriminator; the ceiling bounds how long "still arriving" may go on.
  enum LoadTimeoutOutcome: Equatable { case rearm, fail, notStreaming }

  typealias LoaderActivity = LCPResourceLoaderDelegate.LoaderActivity

  /// `loaderRequestsReceived` is nil when the track cannot be named to the
  /// loader, which is "unknown" and keeps the previous behaviour; zero is the
  /// positive fact that nothing asked.
  nonisolated static func loadTimeoutOutcome(
    bytesServed: Int,
    bytesAtLastCheck: Int,
    loaderRequestsReceived: Int?,
    elapsed: TimeInterval,
    ceiling: TimeInterval
  ) -> LoadTimeoutOutcome {
    // Nothing has asked the resource loader for this track, so the bytes this
    // guard counts were never going to come from it and their absence says
    // nothing about the chapter. Failing here reported the publication as timed
    // out over a package that had opened from disk in 0.3 s.
    if loaderRequestsReceived == 0 { return .notStreaming }
    guard bytesServed > bytesAtLastCheck else { return .fail }
    return elapsed < ceiling ? .rearm : .fail
  }

  /// What a load timeout measured, as the exported log and the error report it.
  struct LoadTimeoutReport: Equatable {
    let trackKey: String
    let hasSavedAssets: Bool
    let isForcedToStream: Bool
    let bytesServed: Int
    let loaderRequests: LoaderActivity?

    var description: String {
      let assets = hasSavedAssets ? "has saved assets" : "has no saved assets"
      let forced = isForcedToStream ? "is forced to stream" : "streaming is not forced"
      let asked: String
      switch loaderRequests {
      case .none:
        asked = "an unknown number of loading requests reached the resource loader for it"
      case let .some(activity) where activity.received == 0:
        asked = "no loading request for it reached the resource loader"
      case let .some(activity):
        asked = "\(activity.received) loading request(s) for it reached the resource loader, "
          + "\(activity.failed) failed"
      }
      return "LCP chapter load timeout for \(trackKey): \(bytesServed) bytes served; "
        + "the track \(assets); \(forced); \(asked)"
    }
  }

  /// The facts a load timeout's verdict rests on, for `track`.
  private func loadTimeoutReport(for track: any Track) -> LoadTimeoutReport {
    LoadTimeoutReport(
      trackKey: track.key,
      hasSavedAssets: trackHasSavedAssets(track),
      isForcedToStream: forceStreamingTrackKeys.contains(track.key),
      bytesServed: streamedBytesServed,
      loaderRequests: streamedRequests(for: track)
    )
  }

  /// What the resource loader was asked for `track`, or nil when the track
  /// cannot be named to the loader: no loader, or no item built through it.
  /// Nil is "unknown", not "none".
  func streamedRequests(for track: any Track) -> LoaderActivity? {
    sharedResourceLoader?.loadingRequests(forTrackKey: track.key)
  }

  /// Whether audio the patron can hear is coming out of the player.
  var isPlayingAudibly: Bool {
    avQueuePlayer.timeControlStatus == .playing && !avQueuePlayer.isMuted
  }

  /// Whether AVFoundation can read a queued asset without the resource loader.
  nonisolated static func assetIsLocal(_ asset: AVAsset) -> Bool {
    if let urlAsset = asset as? AVURLAsset { return urlAsset.url.isFileURL }
    return true
  }

  /// Whether the queue's item for a track must be rebuilt from its files.
  ///
  /// Audible playback outranks the switch: a rebuild is a gap the patron hears,
  /// and the item it replaces is playing from the loader well enough to be
  /// audible. So the switch waits for a moment with nothing to interrupt — a
  /// load that ended without starting, a stall, or the next chapter boundary,
  /// which builds from live file state anyway.
  nonisolated static func needsLocalHandover(
    itemIsRemote: Bool,
    trackIsLocallyPlayable: Bool,
    isPlayingAudibly: Bool
  ) -> Bool {
    itemIsRemote && trackIsLocallyPlayable && !isPlayingAudibly
  }

  /// Tracks already switched over, so a track is switched at most once a
  /// session. `buildPlayerItem` can still return a streaming item for a track
  /// whose files are present — a multi-part composition that fails to build —
  /// and without this bound every later stall would rebuild the queue again.
  private var localHandoverTrackKeys = Set<String>()

  /// Switches the queue to a track's own files when they landed after its item
  /// was built. Returns whether a rebuild was asked for.
  @discardableResult
  func switchToLocalAssetsIfLanded(at position: TrackPosition) -> Bool {
    let key = position.track.key
    guard !localHandoverTrackKeys.contains(key),
          let item = avQueuePlayer.items().first(where: { $0.trackIdentifier == key }),
          Self.needsLocalHandover(
            itemIsRemote: !Self.assetIsLocal(item.asset),
            trackIsLocallyPlayable: trackIsLocallyPlayable(position.track),
            isPlayingAudibly: isPlayingAudibly
          )
    else { return false }

    localHandoverTrackKeys.insert(key)
    ATLog(.info, "LCP chapter switching to its decrypted files: \(key)")
    rebuildPlayerQueueAndNavigate(to: position, shouldResumePlayback: true)
    return true
  }

  /// The decryption-completion entry point. Only the chapter the patron is on
  /// is switched here: rebuilding the queue for a track further down it would
  /// interrupt the chapter playing now, and that track is built from live file
  /// state at the boundary it is reached through.
  @discardableResult
  func switchToLocalAssetsIfLanded(forTrackKey key: String) -> Bool {
    guard let position = currentTrackPosition, position.track.key == key else { return false }
    return switchToLocalAssetsIfLanded(at: position)
  }

  /// Watches a track whose item reads through the resource loader for its own
  /// decrypted files landing.
  ///
  /// `OpenAccessPlayer.buildPlayerItems` subscribes to the download task of a
  /// track it cannot build a local item for, and that is how an open-access
  /// book picks up a download that finishes while the player is up. This class
  /// overrides `buildPlayerItems`, so for an LCP book nothing was subscribed
  /// and the queue kept its streaming item until the patron changed chapter.
  func listenForDecryptionCompletion(of track: any Track) {
    guard let task = track.downloadTask, !decryptionWatchKeys.contains(track.key) else { return }
    decryptionWatchKeys.insert(track.key)
    let key = track.key
    task.statePublisher
      .receive(on: DispatchQueue.main)
      .sink { [weak self] state in
        guard case .completed = state else { return }
        self?.switchToLocalAssetsIfLanded(forTrackKey: key)
      }
      .store(in: &decryptionWatchers)
  }

  private var decryptionWatchKeys = Set<String>()
  private var decryptionWatchers = Set<AnyCancellable>()

  /// Whether the seek target can be played from its own files right now.
  func trackIsLocallyPlayable(_ track: any Track) -> Bool {
    Self.trackIsLocallyPlayable(
      hasSavedAssets: trackHasSavedAssets(track),
      isForcedToStream: forceStreamingTrackKeys.contains(track.key)
    )
  }

  /// Whether the track's decrypted audio is on disk, in the terms
  /// `buildPlayerItem` gates on.
  func trackHasSavedAssets(_ track: any Track) -> Bool {
    guard let lcpTrack = track as? LCPTrack,
          let task = lcpTrack.downloadTask as? LCPDownloadTask,
          case let .saved(urls) = task.assetFileStatus()
    else { return false }
    return !urls.isEmpty
  }

  /// Arms the publication load timeout for the load that has just begun.
  /// Internal so the lifecycle tests drive the shipped timer rather than a
  /// re-implementation of it.
  func armLoadTimeout(
    for position: TrackPosition,
    startedAt: Date,
    bytesAtLastCheck: Int,
    onceCompletion: @escaping (Error?) -> Void
  ) {
    // Cancel any prior fallback from an earlier play(at:) so stale timers don't
    // fire after the queue has advanced past the startup window. Without this,
    // rapid re-presentations stack multiple timers that all log at once.
    loadTimeoutWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak self] in
      guard let self = self, !self.isLoaded else { return }
      let outcome = Self.loadTimeoutOutcome(
        bytesServed: self.streamedBytesServed,
        bytesAtLastCheck: bytesAtLastCheck,
        loaderRequestsReceived: self.streamedRequests(for: position.track)?.received,
        elapsed: Date().timeIntervalSince(startedAt),
        ceiling: self.loadCeiling
      )
      switch outcome {
      case .rearm:
        self.armLoadTimeout(
          for: position,
          startedAt: startedAt,
          bytesAtLastCheck: self.streamedBytesServed,
          onceCompletion: onceCompletion
        )
      case .fail:
        self.failStreamingLoad(at: position, onceCompletion: onceCompletion)
      case .notStreaming:
        self.concludeLoadNothingIsStreaming(at: position, onceCompletion: onceCompletion)
      }
    }
    loadTimeoutWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + loadProgressWindow, execute: workItem)
  }

  /// Ends a load the resource loader was never asked to serve.
  ///
  /// No failure is published. The guard measures bytes the resource loader
  /// served, nothing asked it for this track, so its silence is not evidence
  /// about this chapter and an alert over it closes a book that may be fine.
  /// The load is released so the patron is not left muted behind a spinner, and
  /// the track's own files are taken up if they landed since its item was built.
  private func concludeLoadNothingIsStreaming(
    at position: TrackPosition,
    onceCompletion: @escaping (Error?) -> Void
  ) {
    let report = loadTimeoutReport(for: position.track)
    ATLog(.warn, "\(report.description) — so the load ends without failing it")
    suppressAudibleUntilPlaying = false
    avQueuePlayer.isMuted = false
    isLoaded = true
    switchToLocalAssetsIfLanded(at: position)
    onceCompletion(nil)
  }

  /// Surfaces a load that never completed as a playback failure.
  private func failStreamingLoad(at position: TrackPosition, onceCompletion: @escaping (Error?) -> Void) {
    let report = loadTimeoutReport(for: position.track)
    ATLog(.error, report.description)
    isLoaded = true
    suppressAudibleUntilPlaying = false
    avQueuePlayer.isMuted = false

    // Emit a playback failure so AudiobookManager → Palace surfaces the
    // "Audiobook Unavailable" alert and the app's open lock releases
    // instead of latching. Without this, a stalled resource loader looks
    // identical to a successful open from the UI's perspective.
    // The message names what was measured — this chapter's audio — rather than
    // the publication, which on the reported device had opened from a local
    // package before the chapter was asked for. The measurement travels with
    // the error so the alert can be traced without a second log export.
    let timeoutError = NSError(
      domain: "LCPStreamingPlayer",
      code: -1,
      userInfo: [
        NSLocalizedDescriptionKey: "Timed out waiting for this chapter's audio",
        NSDebugDescriptionErrorKey: report.description
      ]
    )
    // PP-5205: the seek never landed, so the optimistic position must not
    // outlive it. Leaving it set would have the UI — and position reporting,
    // which drives bookmarks and progress sync — claim a chapter that never
    // started playing.
    queuedTrackPosition = nil
    playbackStatePublisher.send(.failed(position, timeoutError))
    onceCompletion(timeoutError)
  }

  override var currentOffset: Double {
    guard let currentTrackPosition, let currentChapter else {
      return 0
    }

    let offset = (try? currentTrackPosition - currentChapter.position) ?? 0.0
    return offset
  }

  init(tableOfContents: AudiobookTableOfContents, drmDecryptor: DRMDecryptor? = nil) {
    decryptionDelegate = drmDecryptor
    super.init(tableOfContents: tableOfContents)
  }

  required init(tableOfContents _: AudiobookTableOfContents) {
    fatalError("init(tableOfContents:) has not been implemented")
  }

  override func configurePlayer() {
    setupAudioSession()

    avQueuePlayer.actionAtItemEnd = .none
    avQueuePlayer.automaticallyWaitsToMinimizeStalling = true
    avQueuePlayer.isMuted = false
    isLoaded = false
  }

  override func addPlayerObservers() {
    super.addPlayerObservers()
    guard !isObservingTimeControlStatus else {
      return
    }
    avQueuePlayer.addObserver(self, forKeyPath: "timeControlStatus", options: [.new], context: nil)
    isObservingTimeControlStatus = true
  }

  override func removePlayerObservers() {
    if isObservingTimeControlStatus {
      avQueuePlayer.removeObserver(self, forKeyPath: "timeControlStatus")
      isObservingTimeControlStatus = false
    }
    super.removePlayerObservers()
  }

  /// The streamed queue holds only the chapter being played and preloads the
  /// next one itself (`followingChapterIndex`), so the base class's top-up at a
  /// chapter end stays off here.
  override var keepsQueueFilled: Bool { false }

  override func buildPlayerQueue() { // no-override-state: the base resets lastKnownPosition to first-track-at-0.0 (OpenAccessPlayer:587); LCP must PRESERVE a restored position, so not assigning it is the correct behaviour here, not a dropped one
    resetPlayerQueue()
    isLoaded = false
  }

  /// Build player items preferring local decrypted files, falling back to streaming
  override public func buildPlayerItems(fromTracks tracks: [any Track]) -> [AVPlayerItem] {
    var items = [AVPlayerItem]()

    for (index, track) in tracks.enumerated() {
      if let lcpTrack = track as? LCPTrack,
         !forceStreamingTrackKeys.contains(track.key),
         let task = lcpTrack.downloadTask as? LCPDownloadTask,
         case let .saved(urls) = task.assetFileStatus(), !urls.isEmpty
      {
        let localItem: AVPlayerItem
        if urls.count == 1 {
          let asset = AVURLAsset(url: urls[0])
          localItem = AVPlayerItem(asset: asset)
        } else {
          if let compositionItem = createConcatenatedItem(from: urls) {
            localItem = compositionItem
          } else {
            let item = createStreamingPlayerItem(for: track, index: index)
            items.append(item)
            addEndObserver(for: item)
            continue
          }
        }
        localItem.audioTimePitchAlgorithm = .timeDomain
        localItem.trackIdentifier = track.key
        items.append(localItem)
        safeAddObserver(to: localItem)
      } else {
        let item = createStreamingPlayerItem(for: track, index: index)
        items.append(item)
        addEndObserver(for: item)
        ATLog(.debug, "🎵 Created STREAMING item for track \(index): fake://lcp-streaming/track/\(index)")
      }
    }

    return items
  }

  // MARK: - Navigation aligned with LCPPlayer
  
  override public func seekTo(position: TrackPosition, completion: ((TrackPosition?) -> Void)?) {
    let isSameTrackSeek = avQueuePlayer.currentItem?.trackIdentifier == position.track.key
    
    if isSameTrackSeek {
      isSeekingWithinSameTrack = true
    }
    
    super.seekTo(position: position) { [weak self] resultPosition in
      // Clear flag once seek completes
      if isSameTrackSeek {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
          self?.isSeekingWithinSameTrack = false
        }
      }
      completion?(resultPosition)
    }
  }

  /// LCP-specific callback implementation. Overrides the base
  /// `playCallback(at:completion:)` so the existing fast-path /
  /// rebuild logic still drives playback. The async protocol override
  /// (below) bridges into this through a continuation.
  override public func playCallback(at position: TrackPosition, completion: ((Error?) -> Void)?) {
    // Multiple async paths below — the 30s load-timeout work item, the
    // avQueuePlayer.seek callback, the rebuild-fallback, the target-not-found
    // branch — can all race to fire `completion`. If the timeout surfaces a
    // failure and the underlying seek later succeeds (or vice versa), the
    // `play(at:) async` bridge resumes its continuation twice and traps with
    // SWIFT TASK CONTINUATION MISUSE. Wrap once at entry so every downstream
    // call site is fire-at-most-once and thread-safe.
    let rawOnceCompletion = Self.makeOnceCompletion(completion)

    // PP-5205: ONE funnel for dropping the optimistic position, rather than a clear
    // at each exit.
    //
    // The first version of this fix cleared at the exits it could see: the timeout,
    // the two seek completions, the target-not-found branch. It missed the case it
    // was itself modelling — a seek to a chapter INSIDE the current track. That
    // changes no item, so the `.playing` observer's clear (gated on the current item
    // changing) never opened, and `currentTrackPosition` — which prefers this value —
    // froze at the target until the next track boundary, taking the timecodes and the
    // SAVED position with it. A frozen saved position is lost progress and lost
    // bookmarks, which is worse than the label lag this whole changeset is about.
    //
    // Every exit from `playCallback` already funnels through the fire-at-most-once
    // completion, so clearing here makes "an exit that forgets" unrepresentable
    // instead of merely fixed. The timeout path keeps its own explicit clear because
    // it publishes `.failed` BEFORE completing and must not do so with a stale
    // optimistic position still readable.
    // The clear sits OUTSIDE the once-gate on purpose. A superseded seek's late
    // callback therefore clears a NEWER seek's optimistic position — and that is the
    // right direction to fail: nil means "read the live player", which is at worst a
    // moment of truth. Moving it inside the gate would restore the freeze this exists
    // to prevent, so do not "tidy" it there.
    let onceCompletion: (Error?) -> Void = { [weak self] error in
      self?.queuedTrackPosition = nil
      rawOnceCompletion(error)
    }

    // PP-5205: publish the TARGET position immediately, before any queue work.
    //
    // `currentTrackPosition` already prefers `queuedTrackPosition` when a seek is in
    // flight (OpenAccessPlayer:91-94) precisely so the UI can render where the patron
    // is GOING rather than where the audio still is. The base class sets it on its own
    // seek path (:270); this override replaced that path wholesale and never did, so
    // for LCP the UI fell through to `avQueuePlayer.currentItem` — the PREVIOUS track.
    //
    // Symptom, reported on build 509: tap a chapter, the TOC dismisses, and the player
    // renders the chapter you just left for about a second before switching. The
    // full-screen "Downloading…" panel used to cover that second, so removing the panel
    // exposed it rather than caused it.
    //
    // Cleared when the new item actually starts (`timeControlStatus == .playing`) and
    // on every failure exit, so a stale optimistic position can never outlive the seek
    // that set it.
    queuedTrackPosition = position

    var needsRebuild = avQueuePlayer.items().isEmpty

    if !needsRebuild {
      if let targetIndex = avQueuePlayer.items().firstIndex(where: { $0.trackIdentifier == position.track.key }) {
        let item = avQueuePlayer.items()[targetIndex]
        let isCurrentlyLocal = Self.assetIsLocal(item.asset)
        if let lcpTrack = position.track as? LCPTrack {
          let shouldBeLocal = lcpTrack.hasLocalFiles() && !forceStreamingTrackKeys.contains(lcpTrack.key)
          if shouldBeLocal != isCurrentlyLocal {
            needsRebuild = true
          }
        }
      } else {
        needsRebuild = true
      }
    }

    let isSeekWithinSameTrack: Bool = {
      if needsRebuild { return false }
      if let currentItem = avQueuePlayer.currentItem,
         currentItem.trackIdentifier == position.track.key {
        return true
      }
      return false
    }()
    
    // Set flag BEFORE pausing to prevent race condition with observer
    isSeekingWithinSameTrack = isSeekWithinSameTrack
    
    // Now safe to pause
    avQueuePlayer.pause()
    // PP-5240: navigation does not cancel the loader's requests. AVFoundation
    // cancels the ones a seek or queue change supersedes (didCancel), and the
    // loader now stops those. A request it is still waiting on — a read-ahead
    // that already covers the seek target — must keep being served: cancelling
    // it leaves it unanswered and playback stalls when the buffer runs out.
    // Before PP-5240 this call only disarmed the 30 s timers; the byte reads ran
    // in detached tasks it could not reach.
    
    // PP-5205: a seek to a chapter whose audio is ALREADY ON DISK is not a wait.
    //
    // The loading state used to be gated on `!isSeekWithinSameTrack` alone, which is
    // false for ANY track change — so choosing a later chapter muted the player and
    // published `isLoaded = false` even when every byte of that chapter was local.
    // Palace turned that into a full-screen "Downloading…" panel over a playing book
    // (PP-5205): a download announced for content already downloaded, with the audio
    // stopping while it was on screen.
    //
    // The common path is worse than it looks. With streaming ON the queue is built
    // from REMOTE assets before anything is local, and nothing re-queues when the
    // archive lands — `needsRebuild` is only ever evaluated here, inside
    // `playCallback(at:)`. So the first cross-track seek after a download completes
    // discovers the streaming/local mismatch and rebuilds. That rebuild is worth
    // doing, but over local file assets it is fast and needs no network: there is
    // nothing for the patron to wait ON, and so nothing to announce.
    //
    // Locality is the right question, not track identity. A seek to a track still
    // being STREAMED keeps the previous behaviour exactly — that one is a real wait,
    // and the mute is what stops the previous chapter bleeding over the buffer.
    // Asks the question `buildPlayerItem` asks, not a neighbouring one. It was fed
    // `hasLocalFiles()` — "the decrypted URLs exist on disk" — while the builder
    // gates on `assetFileStatus() == .saved(urls)` with a non-empty list (:630-634).
    // Two predicates over the same fact disagree eventually, and here the
    // disagreement would declare a wait over before the item that serves it exists.
    let targetIsLocallyPlayable = trackIsLocallyPlayable(position.track)

    if !isSeekWithinSameTrack && !targetIsLocallyPlayable {
      isLoaded = false
      suppressAudibleUntilPlaying = true
      avQueuePlayer.isMuted = true
      lastStartedItemKey = nil

      // The patron is waiting on bytes for this chapter, so ask the provider
      // to yield the link to it until the load ends (PP-5367).
      beginStreamingLoad()
      beginChapterStartSampling(trackKey: position.track.key)
      armLoadTimeout(
        for: position,
        startedAt: Date(),
        bytesAtLastCheck: streamedBytesServed,
        onceCompletion: onceCompletion
      )
    } else if !isSeekWithinSameTrack {
      // PP-5205: a local cross-track seek arms NO load timeout — there is no load to
      // time out. But a timer armed by an EARLIER streaming seek may still be in
      // flight, and letting it fire here would surface "Audiobook Unavailable" over a
      // book that is playing fine from disk. Cancel it, and make sure the audible
      // suppression from that earlier seek cannot outlive it either.
      if suppressAudibleUntilPlaying {
        suppressAudibleUntilPlaying = false
        avQueuePlayer.isMuted = false
      }
      isLoaded = true

      // NO failure backstop on this path, and that is a KNOWN GAP (PP-5213), not an
      // oversight.
      //
      // `needsRebuild` is decided by the SAME locality expression (:222-226), so the
      // streaming→local transition always lands here AND still rebuilds. The rebuild
      // publishes `.started` even when its seek FAILS (:484-489), so a failed rebuild
      // is indistinguishable from a successful one: no alert, no Retry, and the
      // host's open lock never released.
      //
      // A guard was written twice and keyed wrong twice, each time on a predicate
      // ADJACENT to the one that matters — playback state where the question was
      // queue state, then queue CONTENTS where the question was whether NAVIGATION
      // landed (the rebuild inserts the target item first, :455, so that is already
      // true before the seek runs). Reverted rather than attempted a third time on a
      // release candidate.
      //
      // The right signal is the rebuild's own seek completion, and the right SHAPE is
      // `OpenAccessPlayer.waitForItemReady` (:816-846): `item.observe(\.status)`
      // cancelling in the observer, which is pause-independent by construction rather
      // than by a condition someone has to get right. PP-5213 carries the trace.
    }

    if !needsRebuild {
      let queueItems = avQueuePlayer.items()
      if let targetIndex = queueItems.firstIndex(where: { $0.trackIdentifier == position.track.key }) {
        let currentIndex = queueItems.firstIndex(where: { $0 == avQueuePlayer.currentItem }) ?? 0
        if targetIndex > currentIndex {
          for _ in currentIndex..<targetIndex { avQueuePlayer.advanceToNextItem() }
        }
        let safeTs = safeTimestamp(for: position)
        let seekTime = CMTime(seconds: safeTs, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        let tolerance = CMTime(seconds: 0.15, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        avQueuePlayer.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: .zero) { [weak self] success in
          guard let self = self else {
            return
          }

          if !success {
            ATLog(.error, "🎵 [LCPStreamingPlayer] Seek failed — rebuilding queue to recover position")
            // Seek failure can cause position drift. Rebuild the queue to force correct positioning
            // rather than silently continuing at the wrong position.
            rebuildPlayerQueueAndNavigate(to: position, shouldResumePlayback: true) { _ in
              onceCompletion(nil)
            }
            return
          }

          // Ensure session is active before resuming
          do {
            let session = AVAudioSession.sharedInstance()
            try session.setActive(true)
          } catch {
            ATLog(.error, "🔊 [LCPStreamingPlayer] Failed to activate audio session: \(error)")
          }

          isPausedByPatron.value = false
          avQueuePlayer.play()
          restorePlaybackRate()

          if !isSeekWithinSameTrack {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
              if let self = self, !self.isLoaded {
                isLoaded = true
                suppressAudibleUntilPlaying = false
                avQueuePlayer.isMuted = false
              }
            }
          } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
              self?.isSeekingWithinSameTrack = false
            }
          }

          onceCompletion(nil)
        }
        return
      }
    }

    // Clear seek flag before rebuilding queue
    isSeekingWithinSameTrack = false
    
    let allTracks = tableOfContents.allTracks
    // Reset rather than emptied, because each item carries an end observer.
    // Reached whenever the target is not already queued — a jump outside the
    // queued window, a track change inside a multi-track chapter, a first play,
    // a streaming-to-local switch — and the preloaded following chapter means
    // there can be two observed items to drop rather than one.
    resetPlayerQueue()

    // Find target track index for windowing
    let targetTrackIndex = allTracks.firstIndex { $0.key == position.track.key } ?? 0

    // Add the target item FIRST so currentItem immediately reflects the intended chapter
    if targetTrackIndex < allTracks.count {
      let targetTrack = allTracks[targetTrackIndex]
      let targetItem = buildPlayerItem(for: targetTrack, index: targetTrackIndex)
      avQueuePlayer.insert(targetItem, after: nil)
      addEndObserver(for: targetItem)
    }
    for i in Self.queueWindow(targetIndex: targetTrackIndex, trackCount: allTracks.count)
      where i != targetTrackIndex
    {
      let track = allTracks[i]
      let item = buildPlayerItem(for: track, index: i)
      avQueuePlayer.insert(item, after: nil)
      addEndObserver(for: item)
    }

    let queueItems = avQueuePlayer.items()
    if let targetQueueIndex = queueItems.firstIndex(where: { $0.trackIdentifier == position.track.key }) {
      for _ in 0..<targetQueueIndex { avQueuePlayer.advanceToNextItem() }
      let safeTs = safeTimestamp(for: position)
      let seekTime = CMTime(seconds: safeTs, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
      let tolerance = CMTime(seconds: 0.15, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
      avQueuePlayer.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: .zero) { [weak self] success in
        guard let self = self else {
          return
        }

        if !success {
          ATLog(.error, "🎵 [LCPStreamingPlayer] Seek failed in queue rebuild — position may be inaccurate, notifying playback state")
          // Notify observers that the seek didn't land precisely so position can be corrected
          if let currentPos = currentTrackPosition {
            playbackStatePublisher.send(.started(currentPos))
          }
        }

        do {
          let session = AVAudioSession.sharedInstance()
          try session.setActive(true)
          ATLog(
            .debug,
            "🔊 [LCPStreamingPlayer] Audio route (lazy window): \(session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ", "))"
          )
        } catch {
          ATLog(.error, "🔊 [LCPStreamingPlayer] Failed to activate audio session (lazy window): \(error)")
        }

        isPausedByPatron.value = false
        avQueuePlayer.play()
        restorePlaybackRate()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
          if let self = self, !self.isLoaded {
            isLoaded = true
            suppressAudibleUntilPlaying = false
            avQueuePlayer.isMuted = false
          }
        }

        onceCompletion(nil)
      }
    } else {
      // Nothing was enqueued, so nothing is loading and nothing will arrive to
      // end the load later.
      finishStreamingLoad()
      onceCompletion(NSError(
        domain: "LCPStreamingPlayer",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Target track not found in queue"]
      ))
    }
  }

  /// Which tracks a rebuild enqueues, in playback order.
  ///
  /// The target and nothing else; the chapter after it is added by
  /// `preloadFollowingChapter` once playback has started. A track beyond that
  /// is never played from the queue: `playerItemDidReachEnd` rebuilds for a
  /// chapter that continues and calls `playCallback` for one that starts, and
  /// deliberately does not advance through the queue, because AVQueuePlayer's
  /// order need not match the logical track order. An extra item therefore only
  /// costs AVFoundation a content-information request and is then discarded.
  ///
  /// On a streamed package each of those requests costs a whole archive fill —
  /// the plaintext length comes from decrypting the final block, so it is a read
  /// far from the data offset. Seven items cost about 88 MB before any audio,
  /// which is what put a first open past the 30 s publication load timeout while
  /// a second open, reading bytes already fetched, started normally (PP-5368).
  ///
  /// The window used to start at `targetIndex - 1`, and since items are
  /// appended after the target, the item queued to play next was the track just
  /// finished.
  nonisolated static func queueWindow(targetIndex: Int, trackCount: Int) -> [Int] {
    guard trackCount > 0, targetIndex >= 0, targetIndex < trackCount else { return [] }
    return [targetIndex]
  }

  /// The chapter to put behind the one playing, once it is playing.
  ///
  /// Preloaded rather than enqueued up front, because AVFoundation asks every
  /// queued item for content information at once and each answer costs an
  /// archive fill on a streamed package. A second item therefore competes for
  /// the link with the chapter the patron is waiting to hear, and a resumed
  /// chapter is the case where that wait is already longest. Loading it after
  /// playback starts keeps a chapter boundary seamless without charging the
  /// cold open for it.
  nonisolated static func followingChapterIndex(after index: Int, trackCount: Int) -> Int? {
    guard trackCount > 0, index >= 0, index + 1 < trackCount else { return nil }
    return index + 1
  }

  override public func rebuildPlayerQueueAndNavigate(
    to trackPosition: TrackPosition?,
    shouldResumePlayback: Bool = true,
    completion: ((Bool) -> Void)? = nil
  ) {
    guard let position = trackPosition else {
      completion?(false); return
    }
    let wasPlaying = avQueuePlayer.rate > 0
    avQueuePlayer.pause()
    // PP-5240: no cancelAllRequests() here either; see playCallback(at:). The
    // items removed below have their requests cancelled by AVFoundation.
    isLoaded = false

    let allTracks = tableOfContents.allTracks
    resetPlayerQueue()

    guard let targetTrackIndex = allTracks.firstIndex(where: { $0.key == position.track.key }) else {
      // Nothing was enqueued, so nothing is loading. The clear above would
      // otherwise hold the UI on a spinner and then offer a retry.
      isLoaded = true
      completion?(false)
      return
    }

    let targetTrack = allTracks[targetTrackIndex]
    let targetItem = buildPlayerItem(for: targetTrack, index: targetTrackIndex)
    avQueuePlayer.insert(targetItem, after: nil)
    addEndObserver(for: targetItem)

    for i in Self.queueWindow(targetIndex: targetTrackIndex, trackCount: allTracks.count)
      where i != targetTrackIndex
    {
      let track = allTracks[i]
      let item = buildPlayerItem(for: track, index: i)
      avQueuePlayer.insert(item, after: nil)
      addEndObserver(for: item)
    }

    let safeTs = safeTimestamp(for: position)
    let seekTime = CMTime(seconds: safeTs, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    let tolerance = CMTime(seconds: 0.15, preferredTimescale: CMTimeScale(NSEC_PER_SEC))

    if let targetQueueIndex = avQueuePlayer.items().firstIndex(where: { $0.trackIdentifier == position.track.key }) {
      for _ in 0..<targetQueueIndex { avQueuePlayer.advanceToNextItem() }
      avQueuePlayer.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: .zero) { [weak self] _ in
        guard let self else {
          completion?(false); return
        }
        if wasPlaying && shouldResumePlayback && !isPausedByPatron.value {
          suppressAudibleUntilPlaying = true
          avQueuePlayer.isMuted = true
          avQueuePlayer.play()
          restorePlaybackRate()
        }
        // The rebuild is finished and the item is seeked, so the player is no
        // longer loading whether or not playback resumes. `seekTo` passes
        // `shouldResumePlayback: false`, and leaving `isLoaded` false over a
        // player that is merely paused holds a spinner in the UI and then
        // offers a retry. Reachable from back-15 across a track boundary.
        isLoaded = true
        completion?(true)
      }
    } else {
      // The target is not in the queue it was just built for, so there is
      // nothing to wait on either.
      isLoaded = true
      completion?(false)
    }
  }

  override public func move(to value: Double) async -> TrackPosition? {
    guard let currentTrackPosition,
          let currentChapter = try? tableOfContents.chapter(forPosition: currentTrackPosition)
    else {
      return currentTrackPosition
    }

    let chapterDuration = currentChapter.duration ?? 0.0
    let offset = value * chapterDuration
    var newPosition = currentTrackPosition
    newPosition.timestamp = offset

    let safeTs = safeTimestamp(for: newPosition)
    newPosition.timestamp = safeTs
    let seekTime = CMTime(seconds: safeTs, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
    let tolerance = CMTime(seconds: 0.15, preferredTimescale: CMTimeScale(NSEC_PER_SEC))

    return await withCheckedContinuation { (continuation: CheckedContinuation<TrackPosition?, Never>) in
      avQueuePlayer.seek(to: seekTime, toleranceBefore: tolerance, toleranceAfter: .zero) { [weak self] _ in
        if let self, avQueuePlayer.rate > 0 {
          avQueuePlayer.play()
        }
        continuation.resume(returning: newPosition)
      }
    }
  }

  // MARK: - Helpers

  /// Whether a seek target can be played from disk RIGHT NOW — the predicate that
  /// decides whether a chapter change is a wait worth announcing (PP-5205).
  ///
  /// Extracted from the call site and made static so it can be table-tested: it
  /// carries the headline behaviour of this ticket and needs no AVFoundation, unlike
  /// the rest of `playCallback`. Having the assets is necessary but not sufficient —
  /// a track in `forceStreamingTrackKeys` has been deliberately pushed onto the
  /// streaming path (a failed local open, say) and must keep the streaming
  /// behaviour, mute included, even though its files are present.
  ///
  /// NOT sufficient on its own for "no wait": `buildPlayerItem` can still fall back
  /// to a streaming item when a multi-URL composition fails, which no predicate over
  /// file state can foresee. NOTHING currently covers that residue — the backstop
  /// that once did was reverted, and the gap is PP-5213. Do not read this predicate
  /// as a guarantee that the seek will succeed; it only says a wait is not expected.
  nonisolated static func trackIsLocallyPlayable(hasSavedAssets: Bool, isForcedToStream: Bool) -> Bool {
    hasSavedAssets && !isForcedToStream
  }

  private func safeTimestamp(for position: TrackPosition) -> TimeInterval {
    let duration = position.track.duration

    let epsilon: TimeInterval = 0.1

    if position.timestamp >= duration {
      return max(0, duration - epsilon)
    }

    return max(0, min(position.timestamp, duration - epsilon))
  }

  // Build a single AVPlayerItem by concatenating multiple local parts
  private func createConcatenatedItem(from urls: [URL]) -> AVPlayerItem? {
    let composition = AVMutableComposition()
    guard let compositionAudioTrack = composition.addMutableTrack(
      withMediaType: .audio,
      preferredTrackID: kCMPersistentTrackID_Invalid
    ) else {
      return nil
    }
    var currentInsertTime = CMTime.zero
    for url in urls {
      let asset = AVURLAsset(url: url)
      guard let track = asset.tracks(withMediaType: .audio).first else {
        continue
      }
      let timeRange = CMTimeRange(start: .zero, duration: asset.duration)
      do {
        try compositionAudioTrack.insertTimeRange(timeRange, of: track, at: currentInsertTime)
        currentInsertTime = CMTimeAdd(currentInsertTime, asset.duration)
      } catch {
        ATLog(.error, "Failed to build composition: \(error)")
        return nil
      }
    }
    let item = AVPlayerItem(asset: composition)
    // PP-4518: preserve narrator pitch across the full 0.5×–3.0× range.
    item.audioTimePitchAlgorithm = .timeDomain
    return item
  }

  // Build a single item for a specific index using the same priority: local file -> streaming -> placeholder
  func buildPlayerItem(for track: any Track, index: Int) -> AVPlayerItem {
    if let lcpTrack = track as? LCPTrack,
       !forceStreamingTrackKeys.contains(track.key),
       let task = lcpTrack.downloadTask as? LCPDownloadTask,
       case let .saved(urls) = task.assetFileStatus(), !urls.isEmpty
    {
      if urls.count == 1 {
        let asset = AVURLAsset(url: urls[0])
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        item.trackIdentifier = track.key
        safeAddObserver(to: item)
        return item
      } else if let compositionItem = createConcatenatedItem(from: urls) {
        compositionItem.audioTimePitchAlgorithm = .timeDomain
        compositionItem.trackIdentifier = track.key
        safeAddObserver(to: compositionItem)
        return compositionItem
      }
    }

    let item = createStreamingPlayerItem(for: track, index: index)
    return item
  }

  private func createStreamingPlayerItem(for track: any Track, index: Int) -> AVPlayerItem {
    /// The reading-order href this item reads, in the reading order's own
    /// spelling, or nil when there is no publication to read it from.
    ///
    /// Taken from the reading order rather than back out of the URL: `URL.path`
    /// percent-decodes, and admission compares against the reading-order
    /// spelling, so a track whose href carries an escape would never match.
    var readingOrderHref: String?
    let assetURL: URL = {
      if let publication = streamingProvider?.getPublication(), index < publication.readingOrder.count {
        let readingOrderLink = publication.readingOrder[index]
        readingOrderHref = readingOrderLink.href.components(separatedBy: "#").first ?? readingOrderLink.href
        let customURL = URL(string: "readium-lcp://track\(index)/\(readingOrderLink.href)")!
        ATLog(.debug, "🎵 Creating streaming item \(index) with custom URL: \(customURL.absoluteString)")
        return customURL
      } else {
        ATLog(.debug, "🎵 Creating streaming item \(index) with fallback URL (no publication)")
        return URL(string: "fake://lcp-streaming/track/\(index)")!
      }
    }()

    let assetOptions: [String: Any] = [
      AVURLAssetPreferPreciseDurationAndTimingKey: false
    ]
    let asset = AVURLAsset(url: assetURL, options: assetOptions)

    if let sharedResourceLoader = sharedResourceLoader {
      // The track and the href its item reads are both in hand here, so the
      // loader is told the pairing rather than deriving it a second way.
      sharedResourceLoader.noteTrack(
        key: track.key,
        servesHref: LCPResourceLoaderDelegate.requestedHref(for: assetURL),
        readingOrderHref: readingOrderHref
      )
      objc_setAssociatedObject(
        asset,
        Self.resourceLoaderAssocKey.rawValue,
        sharedResourceLoader,
        .OBJC_ASSOCIATION_RETAIN_NONATOMIC
      )
      asset.resourceLoader.setDelegate(sharedResourceLoader, queue: resourceLoaderQueue)
      ATLog(.debug, "🎵 Resource loader delegate set for track \(index)")
    } else {
      ATLog(.error, "🎵 ERROR: No resource loader available for track \(index)!")
    }

    // This item reads through the loader, so the track's own files landing is
    // what the queue has to follow.
    listenForDecryptionCompletion(of: track)

    let item = AVPlayerItem(asset: asset)
    item.audioTimePitchAlgorithm = .timeDomain
    item.trackIdentifier = track.key
    item.preferredForwardBufferDuration = 0.5
    item.canUseNetworkResourcesForLiveStreamingWhilePaused = true

    safeAddObserver(to: item)

    return item
  }

  /// Puts the next chapter behind the one playing, if it is not there already.
  ///
  /// Inserted after the current item rather than appended. Appending put it
  /// behind every other queued item, which is how the queue came to hold the
  /// PREVIOUS chapter in the next position.
  func preloadFollowingChapter() {
    guard let currentKey = avQueuePlayer.currentItem?.trackIdentifier else { return }
    let allTracks = tableOfContents.allTracks
    guard let index = allTracks.firstIndex(where: { $0.key == currentKey }),
          let nextIndex = Self.followingChapterIndex(after: index, trackCount: allTracks.count)
    else {
      return
    }
    let nextTrack = allTracks[nextIndex]
    guard !avQueuePlayer.items().contains(where: { $0.trackIdentifier == nextTrack.key }) else {
      return
    }
    let item = buildPlayerItem(for: nextTrack, index: nextIndex)
    // Asked before observing: a refused insert would otherwise leave an end
    // observer registered for an item no queue holds, which never fires and
    // never unregisters. The base class asks the same question at every insert.
    guard avQueuePlayer.canInsert(item, after: avQueuePlayer.currentItem) else { return }
    avQueuePlayer.insert(item, after: avQueuePlayer.currentItem)
    addEndObserver(for: item)
  }

  /// Short enough that a chapter boundary is still covered, long enough that
  /// the preload's first read does not land while the current chapter is still
  /// filling its own buffer.
  static let defaultPreloadDelay: TimeInterval = 3

  /// When to ask for the next chapter, given how much of this one is left.
  ///
  /// Audio that ends before the preload fires leaves the queue empty at the
  /// boundary and turns a seam into a rebuild. Half the remainder still lets
  /// the current chapter read first and still beats its end. Keying on the
  /// remainder rather than the track's length also covers a chapter resumed
  /// near its end, which has a full-length duration and seconds of audio.
  ///
  /// A remainder of zero or less means the manifest carried no duration, or
  /// carried one the position has already passed; halving that would preload
  /// immediately, which is what the delay exists to avoid.
  nonisolated static func preloadDelay(forTimeRemaining remaining: TimeInterval) -> TimeInterval {
    guard remaining > 0 else { return defaultPreloadDelay }
    return min(defaultPreloadDelay, remaining / 2)
  }

  // Inherit all the KVO management from LCPPlayer
  private var observedItems = Set<ObjectIdentifier>()
  private let observerQueue = DispatchQueue(label: "com.palace.lcp-streaming-observer", qos: .utility)

  private func safeAddObserver(to item: AVPlayerItem) {
    observerQueue.async { [weak self, weak item] in
      guard let self = self, let item = item else {
        return
      }
      let itemId = ObjectIdentifier(item)
      guard !observedItems.contains(itemId) else {
        return
      }

      item.addObserver(self, forKeyPath: "status", options: [.new], context: nil)
      observedItems.insert(itemId)
    }
  }

  override public func observeValue(
    forKeyPath keyPath: String?,
    of object: Any?,
    change: [NSKeyValueChangeKey: Any]?,
    context: UnsafeMutableRawPointer?
  ) {
    if keyPath == "timeControlStatus", let player = object as? AVQueuePlayer {
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        stopRecorder.timeControlStatusDidChange(
          to: player.timeControlStatus,
          reasonForWaitingToPlay: player.reasonForWaitingToPlay,
          currentStatus: { player.timeControlStatus }
        )

        switch player.timeControlStatus {
        case .playing:
          self.isLoaded = true
          if suppressAudibleUntilPlaying {
            avQueuePlayer.isMuted = false
            suppressAudibleUntilPlaying = false
          }
          if let currentKey = avQueuePlayer.currentItem?.trackIdentifier, lastStartedItemKey != currentKey {
            lastStartedItemKey = currentKey
            // PP-5205: the real item is now playing, so the optimistic position has
            // served its purpose — drop it and let `currentTrackPosition` derive from
            // the live queue again.
            queuedTrackPosition = nil
            if let pos = currentTrackPosition {
              playbackStatePublisher.send(.started(pos))
            }
            // Let the chapter that just started settle before asking the
            // origin for the next one, so the preload cannot stall the audio
            // it is meant to follow.
            let settle = Self.preloadDelay(
              forTimeRemaining: currentTrackPosition
                .map { $0.track.duration - $0.timestamp } ?? 0
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
              self?.preloadFollowingChapter()
            }
          }
          if isSeekingWithinSameTrack {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
              self?.isSeekingWithinSameTrack = false
            }
          }
        case .waitingToPlayAtSpecifiedRate:
          // AVPlayer enters this state for ordinary mid-playback buffering, not just
          // initial load. Only treat it as "not loaded" while we've never confirmed
          // `.playing` for the current play(at:) call — otherwise every LCP decrypt
          // gap re-mutes the player and leaves the user on a silent spinner.
          if lastStartedItemKey == nil, !isSeekingWithinSameTrack {
            self.isLoaded = false
            if !self.avQueuePlayer.isMuted {
              avQueuePlayer.isMuted = true
              suppressAudibleUntilPlaying = true
            }
          }
        default:
          break
        }
      }
      return
    }

    guard keyPath == "status",
          let item = object as? AVPlayerItem
    else {
      super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
      return
    }

    DispatchQueue.main.async { [weak self] in
      switch item.status {
      case .readyToPlay:
        if let currentItem = self?.avQueuePlayer.currentItem, currentItem == item {
          // Defer isLoaded to timeControlStatus changes to avoid premature hiding of loading view
        }
      case .failed:
        if let key = item.trackIdentifier {
          self?.forceStreamingTrackKeys.insert(key)
          self?.rebuildPlayerQueueAndNavigate(to: self?.currentTrackPosition)
        }
      case .unknown:
        break
      @unknown default:
        break
      }
    }
  }

  // MARK: - Chapter Position Tracking for Multi-Track Chapters

  @objc override func playerItemDidReachEnd(_ notification: Notification) {
    guard let endedItem = notification.object as? AVPlayerItem,
          let endedTrackKey = endedItem.trackIdentifier,
          let endedTrack = tableOfContents.track(forKey: endedTrackKey)
    else {
      return
    }

    let endedPosition = TrackPosition(track: endedTrack, timestamp: endedTrack.duration, tracks: tableOfContents.tracks)
    // See `OpenAccessPlayer.playerItemDidReachEnd` — same handler, same reason.
    let currentChapter = try? tableOfContents.chapter(
      forPosition: endedPosition, preferChapterEndingHere: true
    )

    if let nextTrack = tableOfContents.tracks.nextTrack(endedTrack) {
      let nextStart = TrackPosition(track: nextTrack, timestamp: 0.0, tracks: tableOfContents.tracks)
      // Unpinned while the ended side stays pinned — see the note in
      // `OpenAccessPlayer`'s end-of-track handler. The asymmetry is what makes
      // a real chapter ending distinguishable from a chapter that merely spans
      // two tracks.
      let nextChapter = try? tableOfContents.chapter(forPosition: nextStart)

      if let cur = currentChapter, let nxt = nextChapter, cur == nxt {
        // Same chapter continues on next track - navigate explicitly
        // CRITICAL: Don't use advanceToNextItem() - AVQueuePlayer's internal order
        // may not match our logical track order
        playCallback(at: nextStart, completion: nil)
        return
      } else {
        // Different chapters - let parent handle chapter transition
        super.playerItemDidReachEnd(notification)
        return
      }
    } else {
      // No next track - end of book
      recordPlaybackEnd(at: endedTrack)
      handlePlaybackEnd(currentTrack: endedTrack, completion: nil)
      return
    }
  }

  // MARK: - End of Book Handling

  override func handlePlaybackEnd(currentTrack _: any Track, completion: ((TrackPosition?) -> Void)?) {
    // 1. Publish book completed event
    playbackStatePublisher.send(.bookCompleted)
    
    guard let firstTrack = tableOfContents.tracks.first else {
      completion?(nil)
      return
    }
    
    // Create position at the beginning (first track, timestamp 0)
    let beginningPosition = TrackPosition(
      track: firstTrack,
      timestamp: 0.0,
      tracks: tableOfContents.tracks
    )
    
    // 2. Seek to the beginning position
    seekTo(position: beginningPosition) { [weak self] finalPosition in
      guard let self = self else {
        completion?(nil)
        return
      }
      
      // 3. Pause at the beginning
      self.avQueuePlayer.pause()
      self.lastKnownPosition = beginningPosition
      
      // 4. Trigger player view update
      DispatchQueue.main.async {
        self.playbackStatePublisher.send(.stopped(beginningPosition))
      }
      
      completion?(finalPosition)
    }
  }

  func publicationDidLoad() {
    ATLog(.debug, "🎵 [LCPStreamingPlayer] Publication loaded - enabling streaming")
    // Keyed on the queue alone. A rebuild that finds no target empties the
    // queue and then reports the player loaded, so reading `isLoaded` here
    // left the player resting at loaded with nothing queued. The override
    // below enqueues nothing; it returns the player to not-loaded, and
    // `playCallback` builds the queue on the next tap.
    if avQueuePlayer.items().isEmpty {
      buildPlayerQueue()
    }
  }

  // No `deinit`. `LCPResourceLoaderDelegate` now cancels its own in-flight
  // requests and timeout guards when it deallocates, so there is nothing here
  // to reach across for.

  override func unload() {
    // Unconditional, and before anything else drops the provider: a load left
    // open here strands the patron's background download suspended.
    finishStreamingLoad()
    decryptionWatchers.removeAll()
    decryptionWatchKeys.removeAll()
    super.unload()
    (sharedResourceLoader as? LCPResourceLoaderDelegate)?.shutdown()
    streamingProvider = nil
  }
}
