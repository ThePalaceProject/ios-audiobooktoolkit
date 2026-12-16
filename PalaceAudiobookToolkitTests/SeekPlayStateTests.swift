//
//  SeekPlayStateTests.swift
//  PalaceAudiobookToolkitTests
//
//  A skip or a seek moves the position and nothing else: a book that the patron
//  paused stays paused, a playing book plays on at the chosen speed. Choosing a chapter is
//  the exception, because it is a request to play. Each test drives a real
//  AVQueuePlayer over silent local files.
//

import AVFoundation
import Combine
import XCTest
@testable import PalaceAudiobookToolkit

@MainActor
final class SeekPlayStateTests: XCTestCase {

  // MARK: - Test doubles

  /// Two minutes of silence, the length the test book gives every track.
  private static let silence: URL = {
    let sampleRate: UInt32 = 8000
    let byteCount = sampleRate * 120
    func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    var wav = Data("RIFF".utf8) + bytes(36 + byteCount) + Data("WAVEfmt ".utf8)
    wav += bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(UInt16(1)) + bytes(sampleRate) + bytes(sampleRate)
    wav += bytes(UInt16(1)) + bytes(UInt16(8)) + Data("data".utf8) + bytes(byteCount)
    wav += Data(repeating: 128, count: Int(byteCount))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("silence-\(UUID().uuidString).wav")
    try? wav.write(to: url)
    return url
  }()

  private static func silentItem(for track: any Track) -> AVPlayerItem {
    let item = AVPlayerItem(url: silence)
    item.trackIdentifier = track.key
    return item
  }

  /// Plays silence for every track and leaves the shared audio session alone.
  private final class SilentPlayer: OpenAccessPlayer {
    override func configurePlayer() {}
    override func addPlayerObservers() {}
    var finishedRebuilds = 0
    /// Seconds to add before a new item counts as loaded.
    var loadDelay: TimeInterval = 0
    override func waitForItemReady(_ item: AVPlayerItem, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
      super.waitForItemReady(item, timeout: timeout) { [loadDelay] ready in
        DispatchQueue.main.asyncAfter(deadline: .now() + loadDelay) { completion(ready) }
      }
    }
    override func buildPlayerItems(fromTracks tracks: [any Track]) -> [AVPlayerItem] {
      tracks.map(SeekPlayStateTests.silentItem)
    }
    override func rebuildPlayerQueueAndNavigate(
      to trackPosition: TrackPosition?,
      shouldResumePlayback: Bool = true,
      completion: ((Bool) -> Void)? = nil
    ) {
      super.rebuildPlayerQueueAndNavigate(to: trackPosition, shouldResumePlayback: shouldResumePlayback) {
        completion?($0)
        self.finishedRebuilds += 1
      }
    }
  }

  private final class SilentLCPPlayer: LCPStreamingPlayer {
    override func configurePlayer() {}
    override func addPlayerObservers() {}
    override func removePlayerObservers() {}
    override func buildPlayerItem(for track: any Track, index _: Int) -> AVPlayerItem {
      SeekPlayStateTests.silentItem(for: track)
    }
  }

  /// Lands every seek 0.6 s late, after a pause made meanwhile has acted, as
  /// audio that is not loaded yet does. It stores nothing, so an existing queue
  /// player can be turned into one.
  private final class SlowSeekQueuePlayer: AVQueuePlayer {
    override func seek(to time: CMTime, completionHandler: @escaping @Sendable (Bool) -> Void) {
      super.seek(to: time) { finished in
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { completionHandler(finished) }
      }
    }
  }

  // MARK: - Fixture

  private let rateKey = "playback_rate"
  private var savedRate: Any?
  private var toc: AudiobookTableOfContents!
  private var tracks: [any Track] { toc.allTracks }

  /// Four tracks; the second chapter spans the second and third.
  override func setUp() async throws {
    try await super.setUp()
    savedRate = UserDefaults.standard.object(forKey: rateKey)
    UserDefaults.standard.set(PlaybackRate.oneAndAHalfTime.rawValue, forKey: rateKey)
    let order = (1...4).map { #"{"href":"https://audio.test/\#($0).wav","type":"audio/wav","duration":120,"title":"Track \#($0)"}"# }
    let chapters = [1, 2, 4].map { #"{"href":"https://audio.test/\#($0).wav","title":"Chapter \#($0)"}"# }
    let json = """
    {"@context":"https://readium.org/webpub-manifest/context.jsonld",
     "metadata":{"@type":"http://schema.org/Audiobook","identifier":"seek-state","title":"Seek State","language":"en","duration":480},
     "readingOrder":[\(order.joined(separator: ","))],"toc":[\(chapters.joined(separator: ","))]}
    """
    let manifest = try Manifest.customDecoder().decode(Manifest.self, from: Data(json.utf8))
    toc = AudiobookTableOfContents(manifest: manifest, tracks: Tracks(manifest: manifest, audiobookID: "seek-state", token: nil))
    XCTAssertEqual(tracks.count, 4)
  }

  override func tearDown() async throws {
    UserDefaults.standard.set(savedRate, forKey: rateKey)
    try await super.tearDown()
  }

  private func position(_ track: Int, _ seconds: TimeInterval) -> TrackPosition {
    TrackPosition(track: tracks[track], timestamp: seconds, tracks: toc.tracks)
  }

  private func waitUntil(_ what: String, _ condition: @escaping () -> Bool) async {
    let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
    await fulfillment(of: [met], timeout: 15)
    XCTAssertTrue(condition(), what)
  }

  /// AVPlayer reports the 1.0 of its own `play()` for a few hundredths of a
  /// second after the chosen speed is set, so a speed counts once it has held.
  private func assertPlays(
    _ player: OpenAccessPlayer, at rate: Float = 1.5, _ message: String, file: StaticString = #filePath, line: UInt = #line
  ) async {
    let start = Date()
    var heldSince: Date?
    while Date().timeIntervalSince(start) < 5 {
      let now = Date()
      if player.avQueuePlayer.rate == rate {
        if now.timeIntervalSince(heldSince ?? now) >= 0.2 { return }
        heldSince = heldSince ?? now
      } else {
        heldSince = nil
      }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("\(message): the speed is \(player.avQueuePlayer.rate), not a steady \(rate)", file: file, line: line)
  }

  /// A skip with a time limit: one that never lands fails the test instead of
  /// holding up the run.
  private func skip(_ player: OpenAccessPlayer, by interval: TimeInterval) async -> TrackPosition? {
    let landed = expectation(description: "the skip of \(interval) s landed")
    var place: TrackPosition?
    Task { @MainActor in
      place = await player.skipPlayhead(interval)
      landed.fulfill()
    }
    await fulfillment(of: [landed], timeout: 15)
    return place
  }

  /// `play()` and `pause()` act 0.3 s after the call.
  private func letDebouncedActionsRun() async {
    try? await Task.sleep(nanoseconds: 800_000_000)
  }

  private enum Kind: CaseIterable { case openAccess, lcp }

  /// A player that has played to `seconds` into `track`, then been left
  /// playing or paused the way a patron leaves it. The LCP queue holds the
  /// first two tracks: a longer one would need a licensed publication.
  private func makePlayer(
    _ kind: Kind = .openAccess, at track: Int = 0, _ seconds: TimeInterval = 50, playing: Bool
  ) async throws -> OpenAccessPlayer {
    let player: OpenAccessPlayer
    switch kind {
    case .openAccess:
      player = SilentPlayer(tableOfContents: toc)
      player.buildPlayerQueue()
    case .lcp:
      player = SilentLCPPlayer(tableOfContents: toc, drmDecryptor: nil)
      for track in tracks.prefix(2) {
        player.avQueuePlayer.insert(Self.silentItem(for: track), after: nil)
      }
    }
    player.skipCoalesceWindow = 0
    try await player.play(at: position(track, seconds))
    await assertPlays(player, "precondition: the book plays at the chosen speed")
    if !playing {
      player.pause()
      await waitUntil("precondition: the book is paused") { player.avQueuePlayer.rate == 0 }
    }
    return player
  }

  /// What the player's scrubber does: the manager hands the target to `seekTo`.
  private func barSeek(_ player: OpenAccessPlayer, to target: TrackPosition) async -> TrackPosition? {
    let landed = expectation(description: "the seek landed")
    let place = LockIsolated<TrackPosition?>(nil)
    player.seekTo(position: target) {
      place.value = $0
      landed.fulfill()
    }
    await fulfillment(of: [landed], timeout: 15)
    return place.value
  }

  /// The first seek has paused the player when the second one starts.
  private func seekTwiceAtOnce(_ player: OpenAccessPlayer) async {
    let landed = expectation(description: "second seek landed")
    player.seekTo(position: position(0, 70), completion: nil)
    player.seekTo(position: position(0, 90)) { _ in landed.fulfill() }
    await fulfillment(of: [landed], timeout: 15)
  }

  // MARK: - Paused: the book stays paused

  func testSkip_WhilePaused_StaysPaused() async throws {
    for kind in Kind.allCases {
      for interval in [30.0, -30.0] {
        let player = try await makePlayer(kind, playing: false)
        let landed = await skip(player, by: interval)
        XCTAssertEqual(landed?.timestamp ?? 0, 50 + interval, accuracy: 2)
        XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind): a skip of \(interval) s started a paused book")
      }
    }
  }

  func testTwoQuickSeeks_WhilePaused_StayPaused() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: false)
      await seekTwiceAtOnce(player)
      XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind)")
    }
  }

  func testBarSeek_WhilePaused_StaysPaused() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: false)
      let landed = await barSeek(player, to: position(0, 90))
      XCTAssertEqual(landed?.timestamp ?? 0, 90, accuracy: 1)
      XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind)")
    }
  }

  /// Forward finds the next track in the queue; back rebuilds the queue.
  private let skipsIntoAnotherTrack: [(kind: Kind, from: Int, seconds: TimeInterval, interval: TimeInterval)] = [
    (.openAccess, 0, 100, 30), (.openAccess, 2, 10, -30), (.lcp, 0, 100, 30),
  ]

  func testSkipIntoAnotherTrack_WhilePaused_StaysPaused() async throws {
    for move in skipsIntoAnotherTrack {
      let player = try await makePlayer(move.kind, at: move.from, move.seconds, playing: false)
      let landed = await skip(player, by: move.interval)
      XCTAssertEqual(landed?.track.key, tracks[1].key)
      XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(move) started a paused book")
    }
  }

  /// The position otherwise comes from a clock that runs only while audio
  /// plays, so the scrubber and the saved place would stay where the pause was.
  func testSeek_WhilePaused_PublishesTheNewPositionOnMain() async throws {
    let seeks: [(kind: Kind, from: TrackPosition, to: TrackPosition)] = [
      (.openAccess, position(0, 50), position(0, 90)),
      (.openAccess, position(0, 100), position(1, 10)),
      (.openAccess, position(2, 10), position(1, 100)),
      (.lcp, position(0, 50), position(0, 90)),
      (.lcp, position(0, 100), position(1, 10)),
    ]
    for seek in seeks {
      let player = try await makePlayer(
        seek.kind, at: seek.from.track.index, seek.from.timestamp, playing: false
      )
      var published: [TrackPosition] = []
      let subscription = player.positionPublisher.sink {
        XCTAssertTrue(Thread.isMainThread)
        published.append($0)
      }
      _ = await barSeek(player, to: seek.to)
      await letDebouncedActionsRun()
      XCTAssertEqual(published.map(\.track.key), [seek.to.track.key], "\(seek.kind)")
      XCTAssertEqual(published.last?.timestamp ?? 0, seek.to.timestamp, accuracy: 1, "\(seek.kind)")
      subscription.cancel()
    }
  }

  func testSpeedChange_WhilePaused_StaysPausedAndIsUsedAtTheNextPlay() async throws {
    for kind in Kind.allCases {
      UserDefaults.standard.set(PlaybackRate.oneAndAHalfTime.rawValue, forKey: rateKey)
      let player = try await makePlayer(kind, playing: false)
      player.playbackRate = .doubleTime
      XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind): a speed change started a paused book")
      player.play()
      await assertPlays(player, at: 2, "\(kind): the next play uses the new speed")
    }
  }

  func testPlay_AfterAPausedSkip_StartsWhereTheSkipLanded() async throws {
    for move in skipsIntoAnotherTrack + [(.openAccess, 0, 50, 30), (.openAccess, 0, 50, -30), (.lcp, 0, 50, 30)] {
      let player = try await makePlayer(move.kind, at: move.from, move.seconds, playing: false)
      let skipped = await skip(player, by: move.interval)
      let landed = try XCTUnwrap(skipped, "\(move)")
      player.play()
      await assertPlays(player, "\(move): the book plays")
      let now = try XCTUnwrap(player.currentTrackPosition, "\(move)")
      XCTAssertEqual(now.track.key, landed.track.key, "\(move)")
      XCTAssertEqual(now.timestamp, landed.timestamp, accuracy: 2, "\(move)")
    }
  }

  // MARK: - Pause and a seek at almost the same time

  /// Seeks and returns the rate at the landing: nothing stops the player again
  /// when a seek lands after the pause has acted.
  private func rateAtLanding(_ player: OpenAccessPlayer, of target: TrackPosition, then action: () -> Void = {}) async -> Float {
    let landed = expectation(description: "the seek landed")
    let rate = LockIsolated<Float>(-1)
    player.seekTo(position: target) { _ in
      rate.value = player.avQueuePlayer.rate
      landed.fulfill()
    }
    action()
    await fulfillment(of: [landed], timeout: 15)
    return rate.value
  }

  /// A pause stops the player 0.3 s after the tap, so a seek made next still
  /// finds it playing.
  func testPauseThenSeek_BeforeThePauseActs_StaysPaused() async throws {
    for kind in Kind.allCases {
      for target in [position(0, 20), position(0, 90), position(1, 10)] {
        let player = try await makePlayer(kind, playing: true)
        player.pause()
        let rate = await rateAtLanding(player, of: target)
        XCTAssertEqual(rate, 0, "\(kind), track \(target.track.index): the landing started a paused book")
        await letDebouncedActionsRun()
        XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind), track \(target.track.index)")
      }
    }
  }

  func testPause_WhileASlowSeekIsInFlight_StaysPausedWhenItLands() async throws {
    for kind in Kind.allCases {
      for target in [position(0, 90), position(1, 10)] {
        let player = try await makePlayer(kind, playing: true)
        object_setClass(player.avQueuePlayer, SlowSeekQueuePlayer.self)
        let rate = await rateAtLanding(player, of: target) { player.pause() }
        XCTAssertEqual(rate, 0, "\(kind), track \(target.track.index): the landing started a paused book")
        await letDebouncedActionsRun()
        XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(kind), track \(target.track.index): the book plays on")
      }
    }
  }

  func testPlay_WhileASlowSeekIsInFlight_PlaysFromTheLanding() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: false)
      object_setClass(player.avQueuePlayer, SlowSeekQueuePlayer.self)
      _ = await rateAtLanding(player, of: position(0, 90)) { player.play() }
      await assertPlays(player, "\(kind)")
    }
  }

  /// Rebuilds the queue the way a token refresh or a finished download does,
  /// and returns the rate when the rebuild has finished.
  private func rateAfterResumingRebuild(_ player: OpenAccessPlayer) async -> Float {
    let rebuilt = expectation(description: "the rebuild finished")
    let rate = LockIsolated<Float>(-1)
    player.rebuildPlayerQueueAndNavigate(to: position(1, 10), shouldResumePlayback: true) { _ in
      rate.value = player.avQueuePlayer.rate
      rebuilt.fulfill()
    }
    await fulfillment(of: [rebuilt], timeout: 15)
    return rate.value
  }

  func testPauseThenResumingRebuild_StaysPaused() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      player.pause()
      let rate = await rateAfterResumingRebuild(player)
      XCTAssertEqual(rate, 0, "\(kind): the rebuild started a paused book")
    }
  }

  /// The item loads for longer than the pause needs to act.
  func testPause_WhileAResumingRebuildLoads_StaysPaused() async throws {
    let made = try await makePlayer(playing: true)
    let player = try XCTUnwrap(made as? SilentPlayer)
    player.loadDelay = 1
    player.pause()
    let rate = await rateAfterResumingRebuild(player)
    XCTAssertEqual(rate, 0, "the rebuild started a paused book")
  }

  func testResumingRebuild_WhilePlaying_PlaysOn() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      _ = await rateAfterResumingRebuild(player)
      await assertPlays(player, "\(kind): after the rebuild")
    }
  }

  /// Only a patron's pause holds the book back: a seek or a new speed after
  /// another stop plays on, as before.
  func testSeekAndSpeedChange_WhenStoppedWithoutAPatronPause_Play() async throws {
    for kind in Kind.allCases {
      UserDefaults.standard.set(PlaybackRate.oneAndAHalfTime.rawValue, forKey: rateKey)
      let player = try await makePlayer(kind, playing: true)
      player.avQueuePlayer.pause()
      _ = await barSeek(player, to: position(0, 90))
      await assertPlays(player, "\(kind): after a seek")
      player.avQueuePlayer.pause()
      player.playbackRate = .doubleTime
      await assertPlays(player, at: 2, "\(kind): after a speed change")
    }
  }

  // MARK: - Playing: the book plays on at the chosen speed

  func testSkipAndBarSeek_WhilePlaying_PlayOnAtTheChosenSpeed() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      _ = await skip(player, by: 30)
      await assertPlays(player, "\(kind): after a skip forward")
      _ = await skip(player, by: -30)
      await assertPlays(player, "\(kind): after a skip back")
      _ = await barSeek(player, to: position(0, 90))
      await assertPlays(player, "\(kind): after a bar seek")
    }
  }

  func testTwoQuickSeeks_WhilePlaying_PlayOn() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      await seekTwiceAtOnce(player)
      await assertPlays(player, "\(kind): two quick seeks stopped a playing book")
    }
  }

  func testSkipIntoAnotherTrack_WhilePlaying_PlaysOn() async throws {
    for move in skipsIntoAnotherTrack {
      let player = try await makePlayer(move.kind, at: move.from, move.seconds, playing: true)
      let landed = await skip(player, by: move.interval)
      XCTAssertEqual(landed?.track.key, tracks[1].key)
      await assertPlays(player, "\(move) stopped a playing book")
    }
  }

  func testSpeedChange_WhilePlaying_AppliesAtOnce() async throws {
    for kind in Kind.allCases {
      UserDefaults.standard.set(PlaybackRate.oneAndAHalfTime.rawValue, forKey: rateKey)
      let player = try await makePlayer(kind, playing: true)
      player.playbackRate = .doubleTime
      XCTAssertEqual(player.avQueuePlayer.rate, 2, "\(kind)")
    }
  }

  // MARK: - The pause ends

  /// Two quick seeks tell a pause that has ended from one that has not: the
  /// second seek finds the player paused by the first.
  func testPlayAfterAPause_ThenTwoQuickSeeks_PlaysOn() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: false)
      player.play()
      await assertPlays(player, "\(kind): the book plays again")
      await seekTwiceAtOnce(player)
      await assertPlays(player, "\(kind)")
    }
  }

  /// Choosing a chapter is a request to play it.
  func testChooseAChapter_WhilePaused_PlaysItAndPlaysOnAfterTwoQuickSeeks() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, at: 1, playing: false)
      try await player.play(at: position(1, 0))
      await assertPlays(player, "\(kind)")
      let landed = expectation(description: "second seek landed")
      player.seekTo(position: position(1, 70), completion: nil)
      player.seekTo(position: position(1, 90)) { _ in landed.fulfill() }
      await fulfillment(of: [landed], timeout: 15)
      await assertPlays(player, "\(kind)")
    }
  }

  // MARK: - Token refresh

  /// A token refresh pauses the player itself and rebuilds the queue; the book
  /// then goes back to what the patron left it doing. The stub answers after
  /// that pause has run, as a server does.
  func testTokenRefresh_RestoresWhatThePatronLeft() async throws {
    URLProtocol.registerClass(RefreshStubProtocol.self)
    defer { URLProtocol.unregisterClass(RefreshStubProtocol.self) }
    RefreshStubProtocol.configure(statusCode: 200, body: Data(#"{"access_token":"new"}"#.utf8), delay: 1)
    toc.tracks.fulfillURL = URL(string: "https://refresh.test/fulfill")
    for playing in [true, false] {
      let made = try await makePlayer(playing: playing)
      let player = try XCTUnwrap(made as? SilentPlayer)
      let rebuilds = player.finishedRebuilds
      player.refreshBearerTokenAndRebuildQueue()
      await waitUntil("the refresh rebuilds the queue") { player.finishedRebuilds > rebuilds }
      if playing {
        await assertPlays(player, "left playing")
      } else {
        XCTAssertEqual(player.avQueuePlayer.rate, 0, "left paused")
      }
    }
  }
}
