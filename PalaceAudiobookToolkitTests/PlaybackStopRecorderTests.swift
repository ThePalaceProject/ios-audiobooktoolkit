//
//  PlaybackStopRecorderTests.swift
//  PalaceAudiobookToolkitTests
//
//  The device log must say why playback stopped. Each cause writes one
//  "Playback stop:" line, repeats of one cause within a second write once, and
//  a stop that no recorded cause explains writes its own line.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import AVFoundation
import XCTest
@testable import PalaceAudiobookToolkit

// MARK: - Test doubles

private final class SpySink: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String] = []

  var lines: [String] { lock.withLock { storage } }

  func write(_ line: String) {
    lock.withLock { storage.append(line) }
  }

  func lines(containing fragment: String) -> [String] {
    lines.filter { $0.contains(fragment) }
  }
}

private final class TestClock: @unchecked Sendable {
  var current = Date(timeIntervalSince1970: 1_000_000)
  func now() -> Date { current }
  func advance(_ seconds: TimeInterval) { current = current.addingTimeInterval(seconds) }
}

private final class ManualScheduler: @unchecked Sendable {
  private(set) var pending: [(TimeInterval, @Sendable () -> Void)] = []

  func schedule(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
    pending.append((delay, work))
  }

  func runAll() {
    let work = pending
    pending.removeAll()
    work.forEach { $0.1() }
  }
}

/// A queue player whose `timeControlStatus` the test sets, because a real one
/// cannot be made to play without audio hardware and media.
private final class StubQueuePlayer: AVQueuePlayer {
  nonisolated(unsafe) var stubStatus: AVPlayer.TimeControlStatus = .paused
  override var timeControlStatus: AVPlayer.TimeControlStatus { stubStatus }
  override var reasonForWaitingToPlay: AVPlayer.WaitingReason? { nil }
}

// MARK: - Recorder

@MainActor
final class PlaybackStopRecorderTests: XCTestCase {
  private var sink: SpySink!
  private var clock: TestClock!
  private var scheduler: ManualScheduler!
  private var recorder: PlaybackStopRecorder!

  override func setUp() async throws {
    try await super.setUp()
    sink = SpySink()
    clock = TestClock()
    scheduler = ManualScheduler()
    recorder = makeRecorder()
  }

  private func makeRecorder() -> PlaybackStopRecorder {
    let sink = sink!, clock = clock!, scheduler = scheduler!
    return PlaybackStopRecorder(
      sink: { sink.write($0) },
      now: { clock.now() },
      schedule: { scheduler.schedule($0, $1) }
    )
  }

  // MARK: One line per cause

  /// Each cause names itself in the line, so a reader of the export can tell
  /// a patron pause from a lost headset or a failed chapter.
  func testRecord_EachCause_WritesOnePrefixedLineNamingTheCause() {
    let cases: [(PlaybackStopCause, String)] = [
      (.patronPause, "Playback stop: pause requested (patron, remote command, sleep timer or the app)"),
      (
        .routeChange(reason: "oldDeviceUnavailable", previousOutputs: ["BluetoothA2DPOutput"], newOutputs: ["Speaker"]),
        "Playback stop: audio route changed, reason oldDeviceUnavailable, previous outputs [BluetoothA2DPOutput], new outputs [Speaker]"
      ),
      (.interruptionBegan(wasPlaying: true), "Playback stop: audio interruption began, was playing: true"),
      (.interruptionEndedWithoutResume(options: 0), "Playback stop: audio interruption ended without resume, options 0"),
      (.itemEnded(trackIndex: 12, isLastTrack: true), "Playback stop: reached the end of track index 12, last track: true"),
      (.itemFailed(errorDomain: NSURLErrorDomain, code: -1001), "Playback stop: player item failed, NSURLErrorDomain code -1001"),
      (
        .rateZeroWithoutPause(previousStatus: "playing", reasonForWaitingToPlay: "none"),
        "Playback stop: player stopped with no recorded cause, previous status playing, waiting reason none"
      ),
      (.unload, "Playback stop: player unloaded"),
    ]

    for (cause, expected) in cases {
      let sink = SpySink()
      let recorder = PlaybackStopRecorder(sink: { sink.write($0) }, now: { Date() }, schedule: { _, _ in })
      recorder.record(cause)
      XCTAssertEqual(sink.lines, [expected], "\(cause)")
    }
  }

  // MARK: Coalescing

  /// The audio-session observers can be registered more than once, so one
  /// system event reaches the handler two or three times.
  func testRecord_SameCauseThreeTimesWithinOneSecond_WritesOneLine() {
    recorder.record(.interruptionBegan(wasPlaying: true))
    clock.advance(0.4)
    recorder.record(.interruptionBegan(wasPlaying: false))
    clock.advance(0.5)
    recorder.record(.interruptionBegan(wasPlaying: false))

    XCTAssertEqual(sink.lines, ["Playback stop: audio interruption began, was playing: true"])
  }

  func testRecord_SameCauseOneSecondApart_WritesTwoLines() {
    recorder.record(.unload)
    clock.advance(1.0)
    recorder.record(.unload)

    XCTAssertEqual(sink.lines.count, 2)
  }

  func testRecord_SameCauseTwoSecondsApart_WritesTwoLines() {
    recorder.record(.patronPause)
    clock.advance(2)
    recorder.record(.patronPause)

    XCTAssertEqual(sink.lines.count, 2)
  }

  /// The window runs from the last line written, so a steady stream of
  /// repeats still writes a line each second.
  func testRecord_RepeatsSpanningMoreThanOneSecond_WriteAgainAfterTheWindow() {
    recorder.record(.patronPause)
    clock.advance(0.6)
    recorder.record(.patronPause)
    clock.advance(0.6)
    recorder.record(.patronPause)

    XCTAssertEqual(sink.lines.count, 2)
  }

  func testRecord_TwoDifferentCausesAtTheSameInstant_WritesTwoLines() {
    recorder.record(.routeChange(reason: "oldDeviceUnavailable", previousOutputs: [], newOutputs: []))
    recorder.record(.patronPause)

    XCTAssertEqual(sink.lines.count, 2)
  }

  /// One handler resumed after an interruption; a duplicate registration of
  /// the same handler then sees no reason to resume. That is not a stop.
  func testInterruptionResumed_ThenEndedWithoutResumeWithinOneSecond_WritesNothing() {
    recorder.recordInterruptionResumed()
    clock.advance(0.2)
    recorder.record(.interruptionEndedWithoutResume(options: 0))

    XCTAssertEqual(sink.lines, [])
  }

  func testInterruptionResumed_ThenEndedWithoutResumeTwoSecondsLater_WritesTheLine() {
    recorder.recordInterruptionResumed()
    clock.advance(2)
    recorder.record(.interruptionEndedWithoutResume(options: 0))

    XCTAssertEqual(sink.lines, ["Playback stop: audio interruption ended without resume, options 0"])
  }

  // MARK: Stops nothing explains

  func testStatus_PlayingToPausedWithNoCause_WritesUnexplainedLineOnceConfirmed() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    XCTAssertEqual(sink.lines, [], "the line waits for the pause to hold")

    clock.advance(1)
    scheduler.runAll()

    XCTAssertEqual(
      sink.lines,
      ["Playback stop: player stopped with no recorded cause, previous status playing, waiting reason none"]
    )
  }

  func testStatus_WaitingToPaused_NamesTheLastWaitingReason() {
    recorder.timeControlStatusDidChange(
      to: .waitingToPlayAtSpecifiedRate,
      reasonForWaitingToPlay: .toMinimizeStalls,
      currentStatus: { .waitingToPlayAtSpecifiedRate }
    )
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines.count, 1)
    XCTAssertTrue(
      sink.lines.first?.hasSuffix("previous status waiting, waiting reason \(AVPlayer.WaitingReason.toMinimizeStalls.rawValue)") == true,
      sink.lines.first ?? "no line"
    )
  }

  /// A patron pause reaches the player 0.3 s after `pause()` is called, so the
  /// status change must count as explained by it.
  func testStatus_PatronPauseThenPlayingToPaused_WritesOnlyThePatronLine() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.record(.patronPause)
    clock.advance(0.3)
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    clock.advance(1)
    scheduler.runAll()

    XCTAssertEqual(sink.lines, ["Playback stop: pause requested (patron, remote command, sleep timer or the app)"])
  }

  /// A cause posted just after the status change (an interruption notification
  /// can trail the pause) still explains it.
  func testStatus_CauseRecordedAfterThePauseBeforeConfirmation_ExplainsIt() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    clock.advance(0.2)
    recorder.record(.interruptionBegan(wasPlaying: true))
    clock.advance(1)
    scheduler.runAll()

    XCTAssertEqual(sink.lines, ["Playback stop: audio interruption began, was playing: true"])
  }

  func testStatus_CauseExactlyOneSecondBeforeThePause_StillExplainsIt() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.record(.patronPause)
    clock.advance(1.0)
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines.count, 1)
  }

  func testStatus_PlayingToPaused_WaitsOneSecondBeforeConfirming() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })

    XCTAssertEqual(scheduler.pending.map(\.0), [1.0])
  }

  /// Two stops nothing explains, confirmed within one second, write once.
  func testStatus_TwoUnexplainedStopsWithinOneSecond_WriteOneLine() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines.count, 1)
  }

  func testStatus_CauseMoreThanOneSecondBeforeThePause_DoesNotExplainIt() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .playing })
    recorder.record(.patronPause)
    clock.advance(1.5)
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines.count, 2)
    XCTAssertEqual(sink.lines.last?.contains("no recorded cause"), true)
  }

  /// Seeks and queue rebuilds pause the player and start it again; only a
  /// pause that holds is a stop.
  func testStatus_PausedThenPlayingAgainBeforeConfirmation_WritesNothing() {
    let observed = StubQueuePlayer()
    observed.stubStatus = .paused
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { observed.timeControlStatus })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { observed.timeControlStatus })
    observed.stubStatus = .playing
    scheduler.runAll()

    XCTAssertEqual(sink.lines, [])
  }

  func testStatus_PausedWhileAlreadyPaused_SchedulesNothing() {
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines, [])
  }

  /// The timeControlStatus observer is registered twice on the LCP player, so
  /// each change arrives twice; the stop is still written once.
  func testStatus_PausedDeliveredTwice_WritesOneLine() {
    recorder.timeControlStatusDidChange(to: .playing, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    recorder.timeControlStatusDidChange(to: .paused, reasonForWaitingToPlay: nil, currentStatus: { .paused })
    scheduler.runAll()

    XCTAssertEqual(sink.lines.count, 1)
  }
}

// MARK: - Player call sites

@MainActor
final class PlaybackStopPlayerCallSiteTests: XCTestCase {

  /// Skips the audio session setup and the initial queue build; the session
  /// observers and every handler under test are the real ones. `play()` is
  /// counted instead of run so a resume does not start a real load.
  private final class TestOpenAccessPlayer: OpenAccessPlayer {
    var playCalls = 0
    var pauseCalls = 0
    override func configurePlayer() {}
    override func play() { playCalls += 1 }
    override func pause() {
      pauseCalls += 1
      super.pause()
    }
  }

  private final class TestLCPStreamingPlayer: LCPStreamingPlayer {
    override func configurePlayer() {}
    override func addPlayerObservers() {}
    override func removePlayerObservers() {}
  }

  private final class FakePort: AVAudioSessionPortDescription, @unchecked Sendable {
    private let type: AVAudioSession.Port
    init(_ type: AVAudioSession.Port) {
      self.type = type
      super.init()
    }
    override var portType: AVAudioSession.Port { type }
    override var portName: String { "Patron's Headphones" }
  }

  private final class FakeRoute: AVAudioSessionRouteDescription, @unchecked Sendable {
    private let ports: [AVAudioSessionPortDescription]
    init(_ ports: [AVAudioSessionPortDescription]) {
      self.ports = ports
      super.init()
    }
    override var outputs: [AVAudioSessionPortDescription] { ports }
  }

  private static let bookIdentifier = "urn:isbn:9781603935067"

  private var toc: AudiobookTableOfContents!
  private var sink: SpySink!
  private var clock: TestClock!
  private var scheduler: ManualScheduler!
  private var players: [OpenAccessPlayer] = []

  override func setUp() async throws {
    try await super.setUp()
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: Self.bookIdentifier, decryptor: nil, token: nil),
      "Fixture manifest failed to parse"
    )
    toc = audiobook.tableOfContents
    sink = SpySink()
    clock = TestClock()
    scheduler = ManualScheduler()
  }

  override func tearDown() async throws {
    players.forEach { $0.removePlayerObservers() }
    players.removeAll()
    try await super.tearDown()
  }

  private func spyRecorder() -> PlaybackStopRecorder {
    let sink = sink!, clock = clock!, scheduler = scheduler!
    return PlaybackStopRecorder(
      sink: { sink.write($0) },
      now: { clock.now() },
      schedule: { scheduler.schedule($0, $1) }
    )
  }

  private func makeOpenAccessPlayer() -> TestOpenAccessPlayer {
    let player = TestOpenAccessPlayer(tableOfContents: toc)
    player.stopRecorder = spyRecorder()
    players.append(player)
    return player
  }

  private func makeLCPPlayer() -> TestLCPStreamingPlayer {
    let player = TestLCPStreamingPlayer(tableOfContents: toc, drmDecryptor: nil)
    player.stopRecorder = spyRecorder()
    players.append(player)
    return player
  }

  private func postInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions = []) {
    var userInfo: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if type == .ended {
      userInfo[AVAudioSessionInterruptionOptionKey] = options.rawValue
    }
    NotificationCenter.default.post(
      name: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      userInfo: userInfo
    )
  }

  private func postOldDeviceUnavailable(previous: AVAudioSession.Port) {
    NotificationCenter.default.post(
      name: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      userInfo: [
        AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
        AVAudioSessionRouteChangePreviousRouteKey: FakeRoute([FakePort(previous)]),
      ]
    )
  }

  private func queuedItem(for track: any Track, in player: OpenAccessPlayer) -> AVPlayerItem {
    let item = AVPlayerItem(url: SilentAudioFixture.url)
    item.trackIdentifier = track.key
    player.avQueuePlayer.insert(item, after: nil)
    return item
  }

  private func drainMainQueue() async {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { drained.fulfill() }
    await fulfillment(of: [drained], timeout: 5)
  }

  // MARK: Pause

  func testPause_WritesThePatronPauseLine() {
    let player = makeOpenAccessPlayer()

    player.pause()

    XCTAssertEqual(sink.lines(containing: "pause requested").count, 1)
  }

  // MARK: Interruption

  func testInterruptionBegan_WritesTheInterruptionLine() {
    let player = makeOpenAccessPlayer()
    _ = player

    postInterruption(.began)

    XCTAssertEqual(sink.lines(containing: "Playback stop: audio interruption began, was playing: false").count, 1)
  }

  func testInterruptionBegan_PostedThreeTimesWithinOneSecond_WritesOneLine() {
    let player = makeOpenAccessPlayer()
    _ = player

    postInterruption(.began)
    postInterruption(.began)
    postInterruption(.began)

    XCTAssertEqual(sink.lines(containing: "audio interruption began").count, 1)
  }

  func testInterruptionEnded_WithoutResumeWhileNotPlaying_WritesTheEndedLineAndDoesNotPlay() {
    let player = makeOpenAccessPlayer()

    postInterruption(.ended, options: [])

    XCTAssertEqual(sink.lines(containing: "Playback stop: audio interruption ended without resume, options 0").count, 1)
    XCTAssertEqual(player.playCalls, 0)
  }

  func testInterruptionEnded_WithShouldResume_PlaysAndWritesNoStopLine() {
    let player = makeOpenAccessPlayer()

    postInterruption(.ended, options: .shouldResume)
    postInterruption(.ended, options: [])

    XCTAssertEqual(player.playCalls, 1)
    XCTAssertEqual(sink.lines(containing: "interruption ended").count, 0, "a resumed interruption is not a stop")
  }

  // MARK: Route change

  /// The handler pauses through the public `pause()`, which must not also
  /// claim the patron asked for it.
  func testRouteChange_OldBluetoothDeviceGone_WritesTheRouteLineAndNoPatronPauseLine() {
    let player = makeOpenAccessPlayer()

    postOldDeviceUnavailable(previous: .bluetoothA2DP)

    let routeLines = sink.lines(containing: "Playback stop: audio route changed, reason oldDeviceUnavailable")
    XCTAssertEqual(routeLines.count, 1)
    XCTAssertEqual(routeLines.first?.contains("previous outputs [BluetoothA2DPOutput]"), true, routeLines.first ?? "")
    XCTAssertEqual(sink.lines(containing: "pause requested").count, 0)
    XCTAssertEqual(player.pauseCalls, 1, "the lost headset still pauses the book")
  }

  func testRouteChange_ThenPatronPause_WritesBothLines() {
    let player = makeOpenAccessPlayer()
    postOldDeviceUnavailable(previous: .headphones)

    player.pause()

    XCTAssertEqual(sink.lines(containing: "audio route changed").count, 1)
    XCTAssertEqual(sink.lines(containing: "pause requested").count, 1)
  }

  // MARK: Item failure

  func testItemFailedToPlayToEnd_WritesDomainAndCode() throws {
    let player = makeOpenAccessPlayer()
    let item = queuedItem(for: try XCTUnwrap(toc.allTracks.first), in: player)

    NotificationCenter.default.post(
      name: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)]
    )

    XCTAssertEqual(sink.lines(containing: "Playback stop: player item failed, NSURLErrorDomain code -1001").count, 1)
  }

  /// A chapter that never becomes ready is failed by the ready timeout; the
  /// error is absent there, so the line says so.
  func testItemReadyTimeout_WritesTheItemFailedLine() async throws {
    let player = makeOpenAccessPlayer()
    let item = AVPlayerItem(url: SilentAudioFixture.url)
    let done = expectation(description: "wait ended")

    player.waitForItemReady(item, timeout: 0) { _ in done.fulfill() }
    await fulfillment(of: [done], timeout: 5)

    XCTAssertEqual(sink.lines(containing: "Playback stop: player item failed, none code 0").count, 1)
  }

  // MARK: End of book

  func testEndOfLastTrack_OpenAccess_WritesTheItemEndedLine() throws {
    let player = makeOpenAccessPlayer()
    let lastTrack = try XCTUnwrap(toc.allTracks.last)
    let item = queuedItem(for: lastTrack, in: player)

    player.playerItemDidReachEnd(Notification(name: .AVPlayerItemDidPlayToEndTime, object: item))

    XCTAssertEqual(
      sink.lines(containing: "Playback stop: reached the end of track index \(lastTrack.index), last track: true").count, 1
    )
  }

  func testEndOfLastTrack_LCP_WritesTheItemEndedLine() throws {
    let player = makeLCPPlayer()
    let lastTrack = try XCTUnwrap(toc.allTracks.last)
    let item = queuedItem(for: lastTrack, in: player)

    player.playerItemDidReachEnd(Notification(name: .AVPlayerItemDidPlayToEndTime, object: item))

    XCTAssertEqual(
      sink.lines(containing: "Playback stop: reached the end of track index \(lastTrack.index), last track: true").count, 1
    )
  }

  func testSeekToTheEndOfTheLastTrack_WritesTheItemEndedLine() throws {
    let player = makeOpenAccessPlayer()
    let lastTrack = try XCTUnwrap(toc.allTracks.last)

    player.performSeek(to: TrackPosition(track: lastTrack, timestamp: lastTrack.duration, tracks: toc.tracks), completion: nil)

    XCTAssertEqual(
      sink.lines(containing: "Playback stop: reached the end of track index \(lastTrack.index), last track: true").count, 1
    )
  }

  func testEndOfMiddleTrack_WritesNoStopLine() throws {
    let player = makeOpenAccessPlayer()
    let middle = try XCTUnwrap(toc.allTracks.dropFirst(3).first)
    let item = queuedItem(for: middle, in: player)

    player.playerItemDidReachEnd(Notification(name: .AVPlayerItemDidPlayToEndTime, object: item))

    XCTAssertEqual(sink.lines(containing: "reached the end").count, 0)
  }

  // MARK: Unload

  func testUnload_WritesTheUnloadLine() {
    let player = makeOpenAccessPlayer()

    player.unload()

    XCTAssertEqual(sink.lines(containing: "Playback stop: player unloaded").count, 1)
  }

  // MARK: LCP timeControlStatus

  func testLCPStatusObserver_PlayingThenPausedWithNoCause_WritesTheUnexplainedLine() async {
    let player = makeLCPPlayer()
    let observed = StubQueuePlayer()

    observed.stubStatus = .playing
    player.observeValue(forKeyPath: "timeControlStatus", of: observed, change: nil, context: nil)
    await drainMainQueue()
    observed.stubStatus = .paused
    player.observeValue(forKeyPath: "timeControlStatus", of: observed, change: nil, context: nil)
    await drainMainQueue()
    scheduler.runAll()

    XCTAssertEqual(
      sink.lines,
      ["Playback stop: player stopped with no recorded cause, previous status playing, waiting reason none"]
    )
  }

  // MARK: Privacy

  /// The lines go into a log the patron can send; none may name the book,
  /// a track address, a URL or the headset's name.
  func testLines_FromEveryPlayerCause_CarryNoIdentifiers() async throws {
    let player = makeOpenAccessPlayer()
    let lastTrack = try XCTUnwrap(toc.allTracks.last)
    let item = queuedItem(for: lastTrack, in: player)

    player.pause()
    clock.advance(2)
    postInterruption(.began)
    postInterruption(.ended, options: [])
    postOldDeviceUnavailable(previous: .bluetoothA2DP)
    NotificationCenter.default.post(
      name: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)]
    )
    player.playerItemDidReachEnd(Notification(name: .AVPlayerItemDidPlayToEndTime, object: item))
    player.unload()

    let lcp = makeLCPPlayer()
    let observed = StubQueuePlayer()
    observed.stubStatus = .playing
    lcp.observeValue(forKeyPath: "timeControlStatus", of: observed, change: nil, context: nil)
    await drainMainQueue()
    clock.advance(5)
    observed.stubStatus = .paused
    lcp.observeValue(forKeyPath: "timeControlStatus", of: observed, change: nil, context: nil)
    await drainMainQueue()
    scheduler.runAll()

    let lines = sink.lines
    XCTAssertEqual(lines.count, 8, "every cause above must have written once: \(lines)")
    var forbidden = [Self.bookIdentifier, "://", "Patron's Headphones"]
    for track in toc.allTracks {
      forbidden.append(track.key)
      if let title = track.title, !title.isEmpty { forbidden.append(title) }
      forbidden.append(contentsOf: (track.urls ?? []).map(\.absoluteString))
    }
    for line in lines {
      for value in forbidden {
        XCTAssertFalse(line.contains(value), "\"\(line)\" contains \"\(value)\"")
      }
    }
  }
}
