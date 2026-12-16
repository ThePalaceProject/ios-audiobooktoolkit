//
//  AudiobookPlaybackModelTests.swift
//  PalaceAudiobookToolkitTests
//
//  Regression coverage for PP-4156 — download indicator visibility.
//

import AVFoundation
import Combine
import XCTest
@testable import PalaceAudiobookToolkit

// Exercises @MainActor playback API; isolated to match.
@MainActor
final class AudiobookPlaybackModelTests: XCTestCase {
  // MARK: - PP-4156 — download-indicator visibility rule
  //
  // The download indicator must be visible whenever overall download progress is
  // less than 1.0, regardless of player type. A prior commit branched on
  // `audiobookManager.audiobook.player is LCPStreamingPlayer` and forced
  // `isDownloading = false` for LCP titles, which silently hid the indicator
  // while LCP tracks were decrypting in the background.
  //
  // The rule lives on AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress:),
  // a static function whose signature accepts only progress. Re-introducing player-type
  // branching would require changing the signature, which would fail this build.

  func test_shouldShowDownloadIndicator_isVisibleAtZeroProgress() {
    XCTAssertTrue(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 0.0))
  }

  func test_shouldShowDownloadIndicator_isVisibleAtPartialProgress() {
    XCTAssertTrue(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 0.01))
    XCTAssertTrue(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 0.5))
    XCTAssertTrue(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 0.999))
  }

  func test_shouldShowDownloadIndicator_isHiddenAtCompleteProgress() {
    XCTAssertFalse(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 1.0))
  }

  func test_shouldShowDownloadIndicator_isHiddenAboveCompleteProgress() {
    // Defensive: NetworkService now clamps to monotonic-max, but if a future change
    // ever published a value > 1, the indicator must remain hidden — not flicker on.
    XCTAssertFalse(AudiobookPlaybackModel.shouldShowDownloadIndicator(forOverallProgress: 1.5))
  }

  // MARK: - PP-4971 — remaining time is wall-clock, not book time
  //
  // `timeLeftInBook` is book time: how much recording is left. A listener at 2×
  // finishes a 60-minute remainder in 30 minutes, so the figure we SHOW must be
  // divided by the speed multiplier. Shipping book time told one reviewer hours
  // remained on a book they were about to finish.
  //
  // The rule lives on `remainingWallClock(bookTimeRemaining:rate:)`, a static
  // whose signature REQUIRES a rate — a caller cannot render remaining time
  // without supplying one, so the defect cannot be reintroduced by forgetting.

  func test_remainingWallClock_atNormalSpeed_isUnchanged() {
    XCTAssertEqual(
      AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: 3600, rate: .normalTime),
      3600, accuracy: 0.001
    )
  }

  func test_remainingWallClock_atDoubleSpeed_isHalved() {
    XCTAssertEqual(
      AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: 3600, rate: .doubleTime),
      1800, accuracy: 0.001
    )
  }

  func test_remainingWallClock_belowNormalSpeed_takesLonger() {
    // 0.75× — an hour of recording takes eighty minutes to hear.
    XCTAssertEqual(
      AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: 3600, rate: .threeQuartersTime),
      4800, accuracy: 0.001
    )
  }

  func test_remainingWallClock_scalesAcrossTheEntireSpeedRail() {
    // PP-4518 extended the rail to 0.50×–3.00× in 0.05 steps. Every step must
    // divide, not just the six presets — a table test rather than three samples.
    for rate in PlaybackRate.allCases {
      let multiplier = Double(PlaybackRate.convert(rate: rate))
      XCTAssertEqual(
        AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: 7200, rate: rate),
        7200 / multiplier, accuracy: 0.001,
        "rate \(rate.rawValue) did not scale the remaining time"
      )
    }
  }

  func test_remainingWallClock_finishedBookReadsZeroAtEverySpeed() {
    for rate in PlaybackRate.allCases {
      XCTAssertEqual(
        AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: 0, rate: rate),
        0, accuracy: 0.001,
        "rate \(rate.rawValue) did not report a finished book as zero"
      )
    }
  }

  func test_remainingWallClock_rejectsNonFiniteAndNegativeInput() {
    // `timeLeftInBook` can go negative if the playhead overruns the manifest
    // duration, and non-finite if a track reports a bad duration. Neither may
    // reach the label as "-1 min remaining" or "nan".
    XCTAssertEqual(AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: .infinity, rate: .doubleTime), 0)
    XCTAssertEqual(AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: .nan, rate: .doubleTime), 0)
    XCTAssertEqual(AudiobookPlaybackModel.remainingWallClock(bookTimeRemaining: -60, rate: .doubleTime), 0)
  }

  // MARK: - PP-5205 — a chapter selection is not undone by the old playhead
  //
  // Choosing a chapter writes `currentLocation` immediately, and
  // `currentChapterTitle` reads it. But the item the patron is LEAVING keeps
  // emitting periodic positions while the seek settles, and every one of those
  // used to overwrite `currentLocation` — so the title snapped back to the
  // chapter just left, while the duration and remaining-time labels (which read
  // the PLAYER's position, and that already prefers the seek target) showed the
  // one chosen. Reported on build 509: "you land on the previous chapter and
  // then it switches."
  //
  // The rule is content-keyed, not timed: a seek that takes longer than the
  // skip-suppression window must still not be dragged backwards.

  func test_positionUpdateIsForNavigationTarget_withNoTargetAcceptsAnyTrack() {
    XCTAssertTrue(AudiobookPlaybackModel.positionUpdateIsForNavigationTarget(
      incomingTrackKey: "track-a", navigationTargetTrackKey: nil
    ), "with nothing in flight every position is authoritative")
  }

  func test_positionUpdateIsForNavigationTarget_acceptsTheTargetsOwnTrack() {
    XCTAssertTrue(AudiobookPlaybackModel.positionUpdateIsForNavigationTarget(
      incomingTrackKey: "track-b", navigationTargetTrackKey: "track-b"
    ), "the seek landing is exactly the position that must be shown")
  }

  func test_positionUpdateIsForNavigationTarget_rejectsTheTrackBeingLeft() {
    XCTAssertFalse(AudiobookPlaybackModel.positionUpdateIsForNavigationTarget(
      incomingTrackKey: "track-a", navigationTargetTrackKey: "track-b"
    ), "the old item's periodic tick must not move the display off the target")
  }

  /// End-to-end wiring: the gate is actually consulted by the fast-position
  /// subscription, and it releases once the target's own position arrives.
  ///
  /// `selectedLocation` also opens the 1.5s skip suppression window, which
  /// would reject the foreign position on its own — so the assertion is made
  /// AFTER that window expires, where only the content-keyed hold can still be
  /// responsible. Without the hold this test fails: the foreign tick lands and
  /// `currentLocation` reverts to track A.
  ///
  /// Both clocks are controlled. The window lapses by advancing the model's
  /// `wallClock`, and the hold's own fallback timeout is set far beyond the
  /// test, so a slow runner cannot expire the hold before the ticks arrive and
  /// the hold can only be released by the target's own position.
  ///
  /// `isLoaded = false` is load-bearing, not incidental. It routes the selection
  /// down the `pendingLocation` branch, so the mock never receives `play(at:)`,
  /// never reports `isPlaying`, and `DefaultAudiobookManager`'s 1-second
  /// now-playing poll therefore cannot re-publish the mock's static
  /// `currentTrackPosition` as a `.positionUpdated` in between the emits. With
  /// `isLoaded = true` that poll races every assertion here and the test measures
  /// the timer rather than the gate. The hold is armed BEFORE the branch, so the
  /// rule under test is identical on both.
  func test_chapterSelection_holdsDisplayedLocationAgainstTheTrackBeingLeft() async throws {
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: "pp5205-nav-hold", decryptor: nil, token: nil)
    )
    let player = PlayerMock(tableOfContents: audiobook.tableOfContents)
    player.isLoaded = false
    audiobook.player = player
    let manager = DefaultAudiobookManager(
      metadata: AudiobookMetadata(title: "Nav Hold", authors: ["A"]),
      audiobook: audiobook,
      networkService: DefaultAudiobookNetworkService(tracks: audiobook.tableOfContents.allTracks)
    )
    let model = AudiobookPlaybackModel(audiobookManager: manager)
    var wallNow = Date(timeIntervalSinceReferenceDate: 0)
    model.wallClock = { wallNow }
    model.navigationHoldTimeout = 600

    let tracks = audiobook.tableOfContents.allTracks
    let leavingTrack = try XCTUnwrap(tracks.first)
    let targetTrack = try XCTUnwrap(tracks.dropFirst().first)
    XCTAssertNotEqual(leavingTrack.key, targetTrack.key, "fixture must supply two distinct tracks")

    let allTracks = audiobook.tableOfContents.tracks
    model.selectedLocation = TrackPosition(track: targetTrack, timestamp: 0, tracks: allTracks)
    XCTAssertEqual(model.currentLocation?.track.key, targetTrack.key,
                   "the selection must be shown immediately")

    // Past the 1.5s skip-suppression window: only the content-keyed hold is left.
    wallNow += 1.6

    player._emitPosition(TrackPosition(track: leavingTrack, timestamp: 12, tracks: allTracks))
    await drainMainQueue()
    XCTAssertEqual(model.currentLocation?.track.key, targetTrack.key,
                   "a tick from the track being left must not move the display")

    // The seek lands: the target's own position is applied and the hold releases.
    player._emitPosition(TrackPosition(track: targetTrack, timestamp: 3, tracks: allTracks))
    await drainMainQueue()
    XCTAssertEqual(model.currentLocation?.track.key, targetTrack.key)
    XCTAssertEqual(model.currentLocation?.timestamp ?? -1, 3, accuracy: 0.001,
                   "the target's own position must be applied, not swallowed")

    // Hold released — an ordinary rollover to the next track is honoured again.
    player._emitPosition(TrackPosition(track: leavingTrack, timestamp: 42, tracks: allTracks))
    await drainMainQueue()
    XCTAssertEqual(model.currentLocation?.track.key, leavingTrack.key,
                   "the hold must not outlive the seek that set it")
  }

  /// `positionPublisher` is delivered on the main queue; this returns once every
  /// block enqueued before it has run, so the sink has seen each emitted tick.
  private func drainMainQueue() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  /// PP-5205: the chapter NAME must move on the tap, not on the audio.
  ///
  /// `currentChapterTitle` derives from `currentLocation`, which `selectedLocation`
  /// writes synchronously — so the name is correct before any seek has been issued,
  /// let alone completed. The ios-core player mirrors this exact string onto the
  /// same tick as its chapter timecodes; it previously rendered a separate cache
  /// that only position events wrote, which left the name a seek behind the times
  /// printed beside it.
  func test_currentChapterTitle_followsASelectionImmediately() throws {
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: "pp5205-title", decryptor: nil, token: nil)
    )
    let player = PlayerMock(tableOfContents: audiobook.tableOfContents)
    player.isLoaded = false
    audiobook.player = player
    let manager = DefaultAudiobookManager(
      metadata: AudiobookMetadata(title: "Title Follows", authors: ["A"]),
      audiobook: audiobook,
      networkService: DefaultAudiobookNetworkService(tracks: audiobook.tableOfContents.allTracks)
    )
    let model = AudiobookPlaybackModel(audiobookManager: manager)

    let toc = audiobook.tableOfContents.toc
    let first = try XCTUnwrap(toc.first)
    let later = try XCTUnwrap(toc.dropFirst(2).first)
    XCTAssertNotEqual(first.title, later.title, "fixture must supply two distinctly-titled chapters")
    XCTAssertEqual(model.currentChapterTitle, first.title, "premise: the model starts on the first chapter")

    model.selectedLocation = later.position

    XCTAssertEqual(model.currentChapterTitle, later.title,
                   "the name must be the chapter the patron chose, with no seek having run yet")
    XCTAssertTrue(player.playAtCalls.isEmpty,
                  "premise: `isLoaded` is false, so nothing has been asked to play — the title moved on the tap alone")
  }

  // MARK: - When the loading panel is shown
  //
  // The view used to read `!player.isLoaded` directly. That flag goes false on
  // every chapter change not served from disk, so a change that resolved in a
  // few hundred milliseconds still threw up a full-screen panel and took it
  // away again: chrome, panel, player, in under a second. The rule below keeps
  // the chrome for a short wait and reserves the panel for a long one.

  private static let start = Date(timeIntervalSince1970: 1_000_000)

  /// `transportIsWaiting` defaults to `isLoading`, which is what the rule used
  /// to key the "stays up" branch on, so the cases below that predate the
  /// prediction keep their original meaning. The cases that care about the two
  /// diverging pass both.
  private func panelVisible(
    isLoading: Bool,
    transportIsWaiting: Bool? = nil,
    expectsSlowStart: Bool = false,
    panelRetired: Bool = false,
    loadingSince: TimeInterval?,
    panelShownAt: TimeInterval?,
    now: TimeInterval
  ) -> Bool {
    AudiobookPlaybackModel.loadingPanelIsVisible(
      isLoading: isLoading,
      transportIsWaiting: transportIsWaiting ?? isLoading,
      expectsSlowStart: expectsSlowStart,
      panelRetired: panelRetired,
      loadingSince: loadingSince.map { Self.start.addingTimeInterval($0) },
      panelShownAt: panelShownAt.map { Self.start.addingTimeInterval($0) },
      now: Self.start.addingTimeInterval(now),
      delay: AudiobookPlaybackModel.loadingPanelDelay,
      minimumVisible: AudiobookPlaybackModel.loadingPanelMinimumVisible
    )
  }

  /// The blink. After the panel hands over to the chrome the load is still
  /// running — `isLoading` is `!isLoaded || transportIsWaiting`, and the
  /// transport goes ready first — so a rule that only asks "is it loading"
  /// puts the panel straight back on the next poll, roughly once a second.
  /// Reported from a device: "it flashes only for a brief moment and looks
  /// glitchy".
  func test_loadingPanel_afterHandingOver_doesNotComeBackForTheSameLoad() {
    XCTAssertFalse(
      panelVisible(
        isLoading: true, transportIsWaiting: false, expectsSlowStart: true,
        panelRetired: true, loadingSince: 0, panelShownAt: nil, now: 5
      ),
      "one panel per load; re-showing after the hand-over is what blinks"
    )
  }

  /// And the wait-and-see path cannot bring it back either, which is the same
  /// blink by the other route once the delay has already elapsed.
  func test_loadingPanel_afterHandingOver_staysDownEvenPastTheDelay() {
    XCTAssertFalse(
      panelVisible(
        isLoading: true, transportIsWaiting: false, expectsSlowStart: false,
        panelRetired: true, loadingSince: 0, panelShownAt: nil,
        now: AudiobookPlaybackModel.loadingPanelDelay * 3
      )
    )
  }

  /// A panel already up is unaffected: retirement is recorded when it comes
  /// down, so it must not cut short the minimum that stops a flash.
  func test_loadingPanel_retirementDoesNotCutShortAPanelStillUp() {
    XCTAssertTrue(
      panelVisible(
        isLoading: true, transportIsWaiting: true, expectsSlowStart: true,
        panelRetired: true, loadingSince: 0, panelShownAt: 0, now: 0.1
      ),
      "the transport is waiting again, so the panel it is showing stays"
    )
  }

  /// A start predicted slow gets the panel at once rather than after the
  /// delay: the two seconds spent finding out are the two in which the player
  /// looks broken. Measured on device, a cold streamed chapter takes 2-10 s.
  func test_loadingPanel_forAPredictedSlowStart_appearsImmediately() {
    XCTAssertTrue(
      panelVisible(isLoading: true, expectsSlowStart: true,
                   loadingSince: 0, panelShownAt: nil, now: 0)
    )
  }

  /// The prediction only ever promotes a wait that exists. Nothing loading,
  /// nothing shown, however slow the next chapter is expected to be.
  func test_loadingPanel_predictedSlowButNothingLoading_staysHidden() {
    XCTAssertFalse(
      panelVisible(isLoading: false, expectsSlowStart: true,
                   loadingSince: nil, panelShownAt: nil, now: 0)
    )
  }

  /// The hand-over to the skeleton. Once the transport has bytes the panel
  /// goes even though the load is not finished, so the patron sees the player
  /// settle and then hears it — rather than a panel over a ready player.
  func test_loadingPanel_onceTheTransportHasData_hidesBeforeTheLoadCompletes() {
    let shownFor = AudiobookPlaybackModel.loadingPanelMinimumVisible
    XCTAssertFalse(
      panelVisible(isLoading: true, transportIsWaiting: false,
                   loadingSince: 0, panelShownAt: 3, now: 3 + shownFor)
    )
  }

  /// And that hand-over still respects the minimum, so it cannot flash.
  func test_loadingPanel_transportReadyWhileThePanelIsYoung_staysUp() {
    XCTAssertTrue(
      panelVisible(isLoading: true, transportIsWaiting: false,
                   loadingSince: 0, panelShownAt: 3, now: 3.1)
    )
  }

  /// A prediction that proves wrong costs the minimum and no more: the panel
  /// appears, the bytes turn out to be near, and it goes at its floor. This is
  /// the cost of predicting, stated rather than hidden.
  func test_loadingPanel_aWrongPredictionCostsOnlyTheMinimum() {
    let shownFor = AudiobookPlaybackModel.loadingPanelMinimumVisible
    XCTAssertTrue(
      panelVisible(isLoading: true, transportIsWaiting: false, expectsSlowStart: true,
                   loadingSince: 0, panelShownAt: 0, now: shownFor / 2)
    )
    XCTAssertFalse(
      panelVisible(isLoading: true, transportIsWaiting: false, expectsSlowStart: true,
                   loadingSince: 0, panelShownAt: 0, now: shownFor)
    )
  }

  /// The flicker case: a wait shorter than the delay never shows a panel.
  func test_loadingPanel_forAShortWait_staysHidden() {
    XCTAssertFalse(panelVisible(isLoading: true, loadingSince: 0, panelShownAt: nil, now: 0.5))
  }

  /// A wait the patron would otherwise think had hung gets the panel.
  func test_loadingPanel_forAWaitPastTheDelay_appears() {
    XCTAssertTrue(
      panelVisible(
        isLoading: true,
        loadingSince: 0,
        panelShownAt: nil,
        now: AudiobookPlaybackModel.loadingPanelDelay
      )
    )
  }

  /// A panel that vanishes the instant it appears reads as a fault, so it
  /// stays for its minimum even once the wait is over.
  func test_loadingPanel_whenTheWaitEndsWhileThePanelIsYoung_staysUp() {
    XCTAssertTrue(panelVisible(isLoading: false, loadingSince: nil, panelShownAt: 3, now: 3.5))
  }

  /// And goes once it has had that minimum.
  func test_loadingPanel_whenTheWaitEndsAfterTheMinimum_hides() {
    let shownFor = AudiobookPlaybackModel.loadingPanelMinimumVisible
    XCTAssertFalse(
      panelVisible(isLoading: false, loadingSince: nil, panelShownAt: 3, now: 3 + shownFor)
    )
  }

  /// Nothing to wait for, nothing shown — whatever the clock says.
  func test_loadingPanel_withNothingToWaitFor_staysHidden() {
    XCTAssertFalse(panelVisible(isLoading: false, loadingSince: nil, panelShownAt: nil, now: 99))
  }

  /// A load still running keeps the panel up past the minimum; the minimum is
  /// a floor on how long it shows, not a ceiling.
  func test_loadingPanel_whileTheWaitContinues_staysUpBeyondTheMinimum() {
    XCTAssertTrue(panelVisible(isLoading: true, loadingSince: 0, panelShownAt: 3, now: 60))
  }
}

// MARK: - PP-4964 — the automatic save rides the playback clock

/// The automatic listening-position save used to be driven by
/// `DefaultAudiobookManager`'s main-runloop `Timer.publish`, re-throttled on
/// `RunLoop.main`. iOS coalesces and suspends that kind of timer during long
/// screen-locked playback, so a patron who locks the phone and listens untouched
/// is saved only by the lifecycle backstops. The save now subscribes to
/// `player.positionPublisher`, which every player feeds from its playback clock.
///
/// These tests never let the manager's timer produce a position: the mock player
/// reports `isPlaying == false`, so `setupNowPlayingInfoTimer`'s `compactMap`
/// yields nothing. Any save they observe came from the playback-clock stream.
/// Remove that subscription and `test_lockedListen_savesFromThePlaybackClockAlone`
/// records zero saves.
@MainActor
final class AudiobookPlaybackModelAutosaveTests: XCTestCase {
  private final class SpyBookmarkDelegate: AudiobookBookmarkDelegate {
    private(set) var savedPositions: [TrackPosition] = []
    func saveListeningPosition(at location: TrackPosition, completion: ((String?) -> Void)?) {
      savedPositions.append(location)
      completion?("server-id")
    }
    func saveBookmark(at location: TrackPosition, completion: ((TrackPosition?) -> Void)?) { completion?(nil) }
    func deleteBookmark(at location: TrackPosition, completion: ((Bool) -> Void)?) { completion?(false) }
    func fetchBookmarks(for tracks: Tracks, toc: [Chapter], completion: @escaping ([TrackPosition]) -> Void) { completion([]) }
    func flushPendingOperations() {}
    func saveListeningPositionSync(at position: TrackPosition) { savedPositions.append(position) }
  }

  private struct Harness {
    let model: AudiobookPlaybackModel
    let player: PlayerMock
    let spy: SpyBookmarkDelegate
    let track: any Track
    let tracks: Tracks
    let clock: FakeUptime
  }

  private final class FakeUptime {
    var now: TimeInterval = 1_000
  }

  private func makeHarness() throws -> Harness {
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: "pp4964-autosave", decryptor: nil, token: nil)
    )
    let player = PlayerMock(tableOfContents: audiobook.tableOfContents)
    player.isLoaded = false
    player.isPlaying = false
    audiobook.player = player
    let manager = DefaultAudiobookManager(
      metadata: AudiobookMetadata(title: "Autosave", authors: ["A"]),
      audiobook: audiobook,
      networkService: DefaultAudiobookNetworkService(tracks: audiobook.tableOfContents.allTracks)
    )
    let spy = SpyBookmarkDelegate()
    manager.bookmarkDelegate = spy
    let model = AudiobookPlaybackModel(audiobookManager: manager)
    let clock = FakeUptime()
    model.uptime = { clock.now }
    let track = try XCTUnwrap(audiobook.tableOfContents.allTracks.first)
    return Harness(model: model, player: player, spy: spy, track: track,
                   tracks: audiobook.tableOfContents.tracks, clock: clock)
  }

  /// `positionPublisher` is delivered on the main queue; this returns once every
  /// block enqueued before it has run, so the sink has seen each emitted tick.
  private func drainMainQueue() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  /// Emits a tick every 0.25s of playback (the periodic observer's cadence),
  /// advancing the monotonic clock in step. Drains after EACH tick: the sink
  /// reads the clock when it runs, so emitting a batch and draining once would
  /// deliver every tick at the batch's final time.
  private func play(_ h: Harness, from start: Double, seconds: Double) async {
    var t = start
    while t <= start + seconds {
      h.clock.now += 0.25
      h.player._emitPosition(TrackPosition(track: h.track, timestamp: t, tracks: h.tracks))
      await drainMainQueue()
      t += 0.25
    }
  }

  // MARK: Decision table

  func test_autosaveDecision_withNoBaseline_seedsWithoutWriting() throws {
    let h = try makeHarness()
    let candidate = TrackPosition(track: h.track, timestamp: 30, tracks: h.tracks)
    XCTAssertEqual(AudiobookPlaybackModel.autosaveDecision(since: nil, candidate: candidate, now: 5), .seed)
  }

  func test_autosaveDecision_insideTheInterval_waitsEvenAfterLargeMovement() throws {
    let h = try makeHarness()
    let mark = AudiobookPlaybackModel.AutosaveMark(
      position: TrackPosition(track: h.track, timestamp: 0, tracks: h.tracks), uptime: 100)
    let far = TrackPosition(track: h.track, timestamp: 300, tracks: h.tracks)
    let justInside = 100 + AudiobookPlaybackModel.autosaveInterval - 0.1
    XCTAssertEqual(AudiobookPlaybackModel.autosaveDecision(since: mark, candidate: far, now: justInside), .wait)
  }

  func test_autosaveDecision_atTheInterval_savesRealMovement() throws {
    let h = try makeHarness()
    let mark = AudiobookPlaybackModel.AutosaveMark(
      position: TrackPosition(track: h.track, timestamp: 10, tracks: h.tracks), uptime: 100)
    let moved = TrackPosition(track: h.track, timestamp: 25, tracks: h.tracks)
    let exactlyDue = 100 + AudiobookPlaybackModel.autosaveInterval
    XCTAssertEqual(AudiobookPlaybackModel.autosaveDecision(since: mark, candidate: moved, now: exactlyDue), .save)
  }

  func test_autosaveDecision_afterTheInterval_waitsWhenThePlayheadHasNotMoved() throws {
    let h = try makeHarness()
    let mark = AudiobookPlaybackModel.AutosaveMark(
      position: TrackPosition(track: h.track, timestamp: 10, tracks: h.tracks), uptime: 100)
    let barelyMoved = TrackPosition(track: h.track, timestamp: 11.5, tracks: h.tracks)
    XCTAssertEqual(AudiobookPlaybackModel.autosaveDecision(since: mark, candidate: barelyMoved, now: 160), .wait)
  }

  // MARK: Wiring

  func test_lockedListen_savesFromThePlaybackClockAlone() async throws {
    let h = try makeHarness()

    await play(h, from: 0, seconds: 180)

    // 180s at one save per 15s is 12 after the seeding tick. The bound matters in
    // both directions: zero is the defect, and more is a write cadence the host
    // pays for with a full registry rewrite each time.
    XCTAssertGreaterThanOrEqual(h.spy.savedPositions.count, 11,
      "three minutes of playback-clock ticks with no runloop timer must keep saving the position")
    XCTAssertLessThanOrEqual(h.spy.savedPositions.count, 12,
      "the save must be rate-limited to one write per interval, not one per tick")
    let last = try XCTUnwrap(h.spy.savedPositions.last)
    XCTAssertGreaterThanOrEqual(last.timestamp, 175,
      "the saved place must track the playhead, not the moment playback began")
  }

  func test_firstTick_isABaselineNotAWrite() async throws {
    let h = try makeHarness()

    await play(h, from: 600, seconds: 4)

    XCTAssertTrue(h.spy.savedPositions.isEmpty,
      "the first ticks after load must not write: a transient position there would replace the restored place")
  }

  func test_saveSuppression_holdsTheAutosaveOff() async throws {
    let h = try makeHarness()
    h.model.beginSaveSuppression(for: 600)

    await play(h, from: 0, seconds: 60)

    XCTAssertTrue(h.spy.savedPositions.isEmpty,
      "the restore window's suppression must also cover the playback-clock save")
  }

  /// A suppressed tick must not count as a write. If it moved the baseline,
  /// the first save after the window would slip another interval, and a
  /// suppression that outlasts playback would leave nothing saved at all.
  func test_saveSuppression_whenItLapses_theNextDueTickWrites() async throws {
    let h = try makeHarness()
    // The suppression window runs on the model's wall clock. Pinning it keeps
    // the window open for all 20 s of ticks however long they take to deliver,
    // then lapses it in one step.
    var wallNow = Date(timeIntervalSinceReferenceDate: 0)
    h.model.wallClock = { wallNow }
    h.model.beginSaveSuppression(for: 0.4)

    await play(h, from: 0, seconds: 20)
    XCTAssertTrue(h.spy.savedPositions.isEmpty, "premise: the window covered the first ticks")

    wallNow += 0.5
    await play(h, from: 20.25, seconds: 0.25)

    let saved = try XCTUnwrap(h.spy.savedPositions.first,
      "the first tick after the window is already due and must write")
    XCTAssertEqual(saved.timestamp, 20.25, accuracy: 0.001)
  }
}

// MARK: - Play state without a poll

/// The model follows player events and ticks instead of a twice-a-second poll
/// (PP-5504): nothing runs while paused, and a stall shows as ticks stopping.
@MainActor
final class AudiobookPlaybackModelPlayStateTests: XCTestCase {
  private var player: ThreadRecordingPlayerMock!
  private var model: AudiobookPlaybackModel!
  private var wallNow = Date()

  override func setUp() async throws {
    try makeModel()
  }

  override func tearDown() async throws {
    model?.stop()
    model = nil
    player = nil
  }

  private func makeModel(
    loadWatchTicks: @escaping () -> AnyPublisher<Date, Never> = AudiobookPlaybackModel.loadWatchTimerTicks
  ) throws {
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(OpenAccessAudiobook(manifest: manifest, bookIdentifier: "play-state", decryptor: nil, token: nil))
    player = ThreadRecordingPlayerMock(tableOfContents: audiobook.tableOfContents)
    player.isLoaded = true
    audiobook.player = player
    let manager = DefaultAudiobookManager(
      metadata: AudiobookMetadata(title: "Play State", authors: ["A"]),
      audiobook: audiobook,
      networkService: DefaultAudiobookNetworkService(tracks: audiobook.tableOfContents.allTracks)
    )
    manager.nowPlayingWriter = nil
    model = AudiobookPlaybackModel(audiobookManager: manager, loadWatchTicks: loadWatchTicks)
    // Past the open's watch window, so only the events under test start a watch.
    wallNow = Date().addingTimeInterval(100)
    model.wallClock = { [unowned self] in wallNow }
  }

  private var position: TrackPosition {
    let tracks = model.audiobookManager.audiobook.tableOfContents
    return TrackPosition(track: tracks.allTracks[0], timestamp: 5, tracks: tracks.tracks)
  }

  private func wait(_ seconds: TimeInterval) {
    let waited = expectation(description: "waited \(seconds)s")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { waited.fulfill() }
    wait(for: [waited], timeout: seconds + 5)
  }

  private func startPlaying() {
    player.isPlaying = true
    player.playbackStatePublisher.send(.started(position))
    wait(0.1)
  }

  /// A stall delay that no test run reaches, so the stall watch fires only where a test shortens it.
  private static let neverStalls: TimeInterval = 3600

  /// Starts playback on loading-watch ticks sent by hand, ends the start event's
  /// watch, and leaves the stall watch armed with `neverStalls`.
  private func startPlayingPastTheLoadingWatch() throws -> PassthroughSubject<Date, Never> {
    model.stop()
    let ticks = PassthroughSubject<Date, Never>()
    try makeModel(loadWatchTicks: { ticks.eraseToAnyPublisher() })
    model.stallWatchDelay = Self.neverStalls
    player.isPlaying = true
    player.playbackStatePublisher.send(.started(position))
    waitUntil("the start event reaches the model") { self.model.isPlaying }
    wallNow += 3
    ticks.send(wallNow)
    XCTAssertFalse(model.isWatchingForLoading, "premise: the start event's watch has ended")
    return ticks
  }

  /// The limit only ends a run where the event never comes.
  private func waitUntil(_ what: String, _ condition: () -> Bool) {
    let limit = Date().addingTimeInterval(30)
    while !condition(), Date() < limit {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(condition(), "never happened: \(what)")
  }

  func test_pausedAndLoaded_nothingReadsThePlayerOnceTheOpenSettles() {
    player.isPlaying = false
    wait(0.7)
    player.resetReads()

    wait(1.2)

    XCTAssertEqual(player.reads.total, 0)
    XCTAssertFalse(model.isWatchingForLoading)
    XCTAssertFalse(model.isWatchingForStall)
  }

  func test_stoppedEvent_showsPausedAtOnce() {
    startPlaying()
    XCTAssertTrue(model.isPlaying, "premise: the start event marked the model playing")

    player.isPlaying = false
    player.playbackStatePublisher.send(.stopped(position))
    wait(0.1)

    XCTAssertFalse(model.isPlaying)
    XCTAssertFalse(model.isWatchingForStall)
  }

  /// AVFoundation pauses the player itself for an interruption and sends no
  /// state event, so the interruption notice is what updates the button.
  func test_audioInterruption_whilePlaying_showsPausedAtOnce() {
    startPlaying()
    player.isPlaying = false

    NotificationCenter.default.post(
      name: AVAudioSession.interruptionNotification,
      object: nil,
      userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
    )
    wait(0.1)

    XCTAssertFalse(model.isPlaying)
  }

  /// A stop inside a skip's settling window is held off, then applied when the
  /// window ends.
  func test_stoppedEvent_insideASkipWindow_isAppliedWhenTheWindowEnds() {
    model.wallClock = { Date() }
    startPlaying()
    model.skipForward()
    player.isPlaying = false
    player.playbackStatePublisher.send(.stopped(position))
    wait(0.2)
    XCTAssertTrue(model.isPlaying, "the stop must wait for the skip window")

    wait(1.5)

    XCTAssertFalse(model.isPlaying)
  }

  /// A stall mid-chapter: the player still reports playing but its ticks stop.
  /// The stall watch starts the loading watch, which then raises the panel.
  func test_ticksStop_whilePlaying_raisesTheLoadingPanel() throws {
    let ticks = try startPlayingPastTheLoadingWatch()

    player.isLoaded = false
    model.stallWatchDelay = 0.1
    player._emitPosition(position)
    waitUntil("the stall watch fires") { self.model.stallWatchFireCount > 0 }
    XCTAssertTrue(model.isWatchingForLoading, "the stall watch must start the loading watch")
    XCTAssertEqual(model.stallWatchFireCount, 1)
    wallNow += AudiobookPlaybackModel.loadingPanelDelay + 0.1
    ticks.send(wallNow)

    XCTAssertTrue(model.showsLoadingPanel)
  }

  /// The loading watch outlives its minimum window while a load is in view.
  /// Ticks are sent by hand, so a slow run loop cannot end or stall the watch.
  func test_loadInView_keepsTheLoadingWatchRunningPastItsWindow() throws {
    model.stop()
    let ticks = PassthroughSubject<Date, Never>()
    try makeModel(loadWatchTicks: { ticks.eraseToAnyPublisher() })
    player.isLoaded = false

    ticks.send(wallNow)
    ticks.send(wallNow)

    XCTAssertTrue(model.isWatchingForLoading, "a load in view must keep the watch past its window")

    player.isLoaded = true
    ticks.send(wallNow)
    XCTAssertFalse(model.isWatchingForLoading, "premise: the window has passed, so only the load kept the watch")
  }

  /// A tick after the load ends hides the panel on that tick.
  func test_tickAfterTheLoadEnds_hidesThePanelAtOnce() {
    player.isLoaded = false
    player.playbackStatePublisher.send(.stopped(position))
    wait(0.1)
    wallNow += AudiobookPlaybackModel.loadingPanelDelay + 0.1
    wait(0.6)
    XCTAssertTrue(model.showsLoadingPanel, "premise: the panel is up")

    wallNow += AudiobookPlaybackModel.loadingPanelMinimumVisible + 0.1
    player.isLoaded = true
    player._emitPosition(position)
    wait(0.02)

    XCTAssertFalse(model.showsLoadingPanel)
  }

  /// Play state syncs again from the instant the play/pause window ends.
  func test_tickAtTheEndOfThePlayPauseWindow_syncsPlayState() {
    startPlaying()
    model.playPause()
    XCTAssertFalse(model.isPlaying, "premise: the tap paused")
    player.isPlaying = true

    wallNow += 1.0
    player._emitPosition(position)
    wait(0.02)

    XCTAssertTrue(model.isPlaying)
  }

  /// In steady playback each tick moves the stall deadline, so the watch never fires.
  /// Short deadlines are set by an event and by ticks, each with the tick that
  /// moves it queued directly behind, so a slow machine puts no gap between them.
  func test_steadyTicks_whilePlaying_neverStartTheLoadingWatch() throws {
    let ticks = try startPlayingPastTheLoadingWatch()
    let shortDelay = 0.3
    func queueTick(stallDelay: TimeInterval) {
      DispatchQueue.main.async { self.model.stallWatchDelay = stallDelay }
      player._emitPosition(position)
    }

    DispatchQueue.main.async { self.model.stallWatchDelay = shortDelay }
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    DispatchQueue.main.async {
      self.wallNow += 3
      ticks.send(self.wallNow)
      XCTAssertFalse(self.model.isWatchingForLoading, "premise: the event's own watch has ended")
    }
    queueTick(stallDelay: Self.neverStalls)
    for _ in 0..<8 {
      queueTick(stallDelay: shortDelay)
      queueTick(stallDelay: Self.neverStalls)
    }
    // Past the short deadlines. A longer run cannot change the result.
    RunLoop.main.run(until: Date().addingTimeInterval(shortDelay * 3))

    XCTAssertFalse(model.isWatchingForLoading)
    XCTAssertTrue(model.isWatchingForStall)
    XCTAssertEqual(model.stallWatchFireCount, 0, "a tick must move the stall deadline, not queue a callback")

    // The last tick must still move the deadline, not only the first.
    queueTick(stallDelay: 0.1)
    waitUntil("the stall watch fires after the last tick") { self.model.stallWatchFireCount > 0 }
    XCTAssertEqual(model.stallWatchFireCount, 1)
  }
}
