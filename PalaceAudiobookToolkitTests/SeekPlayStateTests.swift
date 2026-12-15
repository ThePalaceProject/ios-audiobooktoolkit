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
    XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "precondition: the book plays at the chosen speed")
    if !playing {
      player.pause()
      await waitUntil("precondition: the book is paused") { player.avQueuePlayer.rate == 0 }
    }
    return player
  }

  /// What the player's scrubber does: the manager hands the target to `seekTo`.
  private func barSeek(_ player: OpenAccessPlayer, to target: TrackPosition) async -> TrackPosition? {
    await withCheckedContinuation { continuation in
      player.seekTo(position: target) { continuation.resume(returning: $0) }
    }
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
        let landed = await player.skipPlayhead(interval)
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
    for skip in skipsIntoAnotherTrack {
      let player = try await makePlayer(skip.kind, at: skip.from, skip.seconds, playing: false)
      let landed = await player.skipPlayhead(skip.interval)
      XCTAssertEqual(landed?.track.key, tracks[1].key)
      XCTAssertEqual(player.avQueuePlayer.rate, 0, "\(skip) started a paused book")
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
      await waitUntil("\(kind): the next play uses the new speed") { player.avQueuePlayer.rate == 2 }
    }
  }

  // MARK: - Playing: the book plays on at the chosen speed

  func testSkipAndBarSeek_WhilePlaying_PlayOnAtTheChosenSpeed() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      _ = await player.skipPlayhead(30)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind): after a skip forward")
      _ = await player.skipPlayhead(-30)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind): after a skip back")
      _ = await barSeek(player, to: position(0, 90))
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind): after a bar seek")
    }
  }

  func testTwoQuickSeeks_WhilePlaying_PlayOn() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, playing: true)
      await seekTwiceAtOnce(player)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind): two quick seeks stopped a playing book")
    }
  }

  func testSkipIntoAnotherTrack_WhilePlaying_PlaysOn() async throws {
    for skip in skipsIntoAnotherTrack {
      let player = try await makePlayer(skip.kind, at: skip.from, skip.seconds, playing: true)
      let landed = await player.skipPlayhead(skip.interval)
      XCTAssertEqual(landed?.track.key, tracks[1].key)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(skip) stopped a playing book")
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
      await waitUntil("\(kind): the book plays again") { player.avQueuePlayer.rate == 1.5 }
      await seekTwiceAtOnce(player)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind)")
    }
  }

  /// Choosing a chapter is a request to play it.
  func testChooseAChapter_WhilePaused_PlaysItAndPlaysOnAfterTwoQuickSeeks() async throws {
    for kind in Kind.allCases {
      let player = try await makePlayer(kind, at: 1, playing: false)
      try await player.play(at: position(1, 0))
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind)")
      let landed = expectation(description: "second seek landed")
      player.seekTo(position: position(1, 70), completion: nil)
      player.seekTo(position: position(1, 90)) { _ in landed.fulfill() }
      await fulfillment(of: [landed], timeout: 15)
      XCTAssertEqual(player.avQueuePlayer.rate, 1.5, "\(kind)")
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
      XCTAssertEqual(player.avQueuePlayer.rate, playing ? 1.5 : 0, "left \(playing ? "playing" : "paused")")
    }
  }
}
