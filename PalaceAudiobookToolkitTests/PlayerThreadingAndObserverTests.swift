//
//  PlayerThreadingAndObserverTests.swift
//  PalaceAudiobookToolkitTests
//
//  Play and pause change player state that the main thread also reads, so the
//  debounced work must run on the main thread. Each audio-session handler and
//  the status observer must be registered once per player, so one system event
//  runs its handler once.
//

import AVFoundation
import Combine
import XCTest
@testable import PalaceAudiobookToolkit

@MainActor
final class PlayerThreadingAndObserverTests: XCTestCase {

  /// Skips the initial queue build, so no item status change can start playback
  /// on its own and only `play()` can send `.started`.
  private final class QueuelessPlayer: OpenAccessPlayer {
    override func configurePlayer() {}
  }

  private final class FakePort: AVAudioSessionPortDescription, @unchecked Sendable {
    private let type: AVAudioSession.Port
    init(_ type: AVAudioSession.Port) {
      self.type = type
      super.init()
    }
    override var portType: AVAudioSession.Port { type }
    override var portName: String { "Headphones" }
  }

  private final class FakeRoute: AVAudioSessionRouteDescription, @unchecked Sendable {
    private let ports: [AVAudioSessionPortDescription]
    init(_ ports: [AVAudioSessionPortDescription]) {
      self.ports = ports
      super.init()
    }
    override var outputs: [AVAudioSessionPortDescription] { ports }
  }

  private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?
    var value: Bool? { lock.withLock { stored } }
    func set(_ flag: Bool) { lock.withLock { stored = flag } }
  }

  private final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] { lock.withLock { storage } }
    func write(_ line: String) { lock.withLock { storage.append(line) } }
  }

  /// A clock that moves two seconds on every read, so the recorder never folds
  /// two deliveries of the same cause into one line: each delivery is counted.
  private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    func now() -> Date {
      lock.withLock {
        current = current.addingTimeInterval(2)
        return current
      }
    }
  }

  private var toc: AudiobookTableOfContents!
  private var players: [OpenAccessPlayer] = []
  private var cancellables = Set<AnyCancellable>()

  override func setUp() async throws {
    try await super.setUp()
    let manifest = try Manifest.from(jsonFileName: "alice_manifest", bundle: Bundle(for: type(of: self)))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: "urn:isbn:9781603935067", decryptor: nil, token: nil),
      "Fixture manifest failed to parse"
    )
    toc = audiobook.tableOfContents
  }

  override func tearDown() async throws {
    players.forEach { $0.unload() }
    players.removeAll()
    cancellables.removeAll()
    try await super.tearDown()
  }

  private func countingRecorder(_ sink: LineSink) -> PlaybackStopRecorder {
    let clock = SteppingClock()
    return PlaybackStopRecorder(sink: { sink.write($0) }, now: { clock.now() }, schedule: { _, _ in })
  }

  private func postInterruptionBegan() {
    NotificationCenter.default.post(
      name: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
    )
  }

  private func interruptionLines(_ sink: LineSink) -> Int {
    sink.lines.filter { $0.contains("audio interruption began") }.count
  }

  private func timeControlStatusObservances(on queuePlayer: AVQueuePlayer, by observer: AnyObject) -> Int {
    guard let info = queuePlayer.observationInfo else { return 0 }
    let address = String(format: "%lx", UInt(bitPattern: Unmanaged.passUnretained(observer).toOpaque()))
    return Unmanaged<AnyObject>.fromOpaque(info).takeUnretainedValue().description
      .split(separator: "\n")
      .filter { $0.contains(address) && $0.contains("timeControlStatus") }
      .count
  }

  // MARK: - Observer registration

  func testOpenAccessPlayer_OneInterruption_RunsTheHandlerOnce() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let sink = LineSink()
    player.stopRecorder = countingRecorder(sink)

    postInterruptionBegan()

    XCTAssertEqual(interruptionLines(sink), 1)
  }

  func testLCPStreamingPlayer_OneInterruption_RunsTheHandlerOnce() {
    let player = LCPStreamingPlayer(tableOfContents: toc, drmDecryptor: nil)
    players.append(player)
    let sink = LineSink()
    player.stopRecorder = countingRecorder(sink)

    postInterruptionBegan()

    XCTAssertEqual(interruptionLines(sink), 1)
  }

  func testOpenAccessPlayer_AfterUnload_InterruptionIsNotHandled() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    let sink = LineSink()
    player.stopRecorder = countingRecorder(sink)
    player.unload()
    let linesAfterUnload = interruptionLines(sink)

    postInterruptionBegan()

    XCTAssertEqual(interruptionLines(sink), linesAfterUnload)
  }

  func testLCPStreamingPlayer_TimeControlStatus_IsObservedOnceAndRemovedOnUnload() {
    let player = LCPStreamingPlayer(tableOfContents: toc, drmDecryptor: nil)
    let queuePlayer = player.avQueuePlayer

    XCTAssertEqual(timeControlStatusObservances(on: queuePlayer, by: player), 1)

    player.unload()

    XCTAssertEqual(timeControlStatusObservances(on: queuePlayer, by: player), 0)
  }

  func testAddPlayerObservers_CalledAgain_DoesNotAddASecondRegistration() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let sink = LineSink()
    player.stopRecorder = countingRecorder(sink)

    player.addPlayerObservers()
    postInterruptionBegan()

    XCTAssertEqual(interruptionLines(sink), 1)
  }

  /// The session can post from a secondary thread; the handler still runs on
  /// the main thread, where the player state lives.
  func testInterruption_PostedFromABackgroundThread_IsHandledOnTheMainThread() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let handled = expectation(description: "the interruption is handled")
    let handledOnMain = LockedFlag()
    let clock = SteppingClock()
    player.stopRecorder = PlaybackStopRecorder(
      sink: { line in
        if line.contains("audio interruption began") {
          handledOnMain.set(Thread.isMainThread)
          handled.fulfill()
        }
      },
      now: { clock.now() },
      schedule: { _, _ in }
    )

    DispatchQueue.global(qos: .userInitiated).async {
      NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification,
        object: AVAudioSession.sharedInstance(),
        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
      )
    }

    wait(for: [handled], timeout: 5)
    XCTAssertEqual(handledOnMain.value, true)
  }

  func testLCPStreamingPlayer_AddPlayerObserversCalledAgain_KeepsOneStatusObservance() {
    let player = LCPStreamingPlayer(tableOfContents: toc, drmDecryptor: nil)
    players.append(player)

    player.addPlayerObservers()

    XCTAssertEqual(timeControlStatusObservances(on: player.avQueuePlayer, by: player), 1)
  }

  /// A route change posted off the main thread is handled on the main thread.
  func testRouteChange_PostedFromABackgroundThread_IsHandledOnTheMainThread() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let handled = expectation(description: "the route change is handled")
    let handledOnMain = LockedFlag()
    let clock = SteppingClock()
    player.stopRecorder = PlaybackStopRecorder(
      sink: { line in
        if line.contains("route") {
          handledOnMain.set(Thread.isMainThread)
          handled.fulfill()
        }
      },
      now: { clock.now() },
      schedule: { _, _ in }
    )
    let previousRoute = FakeRoute([FakePort(.headphones)])

    DispatchQueue.global(qos: .userInitiated).async {
      NotificationCenter.default.post(
        name: AVAudioSession.routeChangeNotification,
        object: AVAudioSession.sharedInstance(),
        userInfo: [
          AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
          AVAudioSessionRouteChangePreviousRouteKey: previousRoute,
        ]
      )
    }

    wait(for: [handled], timeout: 5)
    XCTAssertEqual(handledOnMain.value, true)
  }

  /// AVFoundation can stop the player between posting an interruption and the
  /// main thread handling it; the handler keeps the state at the post, so a
  /// patron who was listening is still resumed.
  func testInterruptionBegan_PlayerStoppedBeforeMainHandlesIt_RecordsWasPlaying() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let started = expectation(description: "play sends .started")
    player.playbackStatePublisher
      .sink { if case .started = $0 { started.fulfill() } }
      .store(in: &cancellables)
    player.play()
    wait(for: [started], timeout: 5)
    XCTAssertNotEqual(player.avQueuePlayer.rate, 0, "precondition: the queue player is playing")
    let sink = LineSink()
    player.stopRecorder = countingRecorder(sink)
    let queuePlayer = player.avQueuePlayer

    // The main thread blocks while the session posts from another thread
    // (a sync dispatch would run on this thread). The system's own stop is
    // queued on main ahead of the handler, so it lands first, as it can on a
    // device.
    let posted = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      DispatchQueue.main.async { queuePlayer.pause() }
      NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification,
        object: AVAudioSession.sharedInstance(),
        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
      )
      posted.signal()
    }
    XCTAssertEqual(posted.wait(timeout: .now() + 5), .success)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))

    XCTAssertEqual(sink.lines.filter { $0.contains("audio interruption began, was playing: true") }.count, 1)
  }

  /// A play still inside its debounce window does not run after unload.
  func testPlayThenUnload_WithinTheDebounceWindow_DoesNotStartPlayback() {
    let player = QueuelessPlayer(tableOfContents: toc)
    var startedCount = 0
    player.playbackStatePublisher
      .sink { if case .started = $0 { startedCount += 1 } }
      .store(in: &cancellables)
    let windowPassed = expectation(description: "the debounce window has passed")

    player.play()
    player.unload()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { windowPassed.fulfill() }

    wait(for: [windowPassed], timeout: 5)
    XCTAssertEqual(startedCount, 0)
  }

  // MARK: - Threading of the debounced play and pause work

  func testPlay_DebouncedWork_RunsOnTheMainThread() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let started = expectation(description: "play sends .started")
    var startedOnMain: Bool?
    player.playbackStatePublisher
      .sink { state in
        if case .started = state, startedOnMain == nil {
          startedOnMain = Thread.isMainThread
          started.fulfill()
        }
      }
      .store(in: &cancellables)

    player.play()

    wait(for: [started], timeout: 5)
    XCTAssertEqual(startedOnMain, true)
  }

  /// The queue player reports its rate change on the thread that paused it, so
  /// the change handler shows which thread ran the debounced pause.
  func testPause_DebouncedWork_RunsOnTheMainThread() {
    let player = OpenAccessPlayer(tableOfContents: toc)
    players.append(player)
    let started = expectation(description: "play sends .started")
    player.playbackStatePublisher
      .sink { if case .started = $0 { started.fulfill() } }
      .store(in: &cancellables)
    player.play()
    wait(for: [started], timeout: 5)
    XCTAssertNotEqual(player.avQueuePlayer.rate, 0, "precondition: the queue player is playing")

    let paused = expectation(description: "pause sets the rate to 0")
    let pausedOnMain = LockedFlag()
    let observation = player.avQueuePlayer.observe(\.rate, options: [.new]) { queuePlayer, _ in
      if queuePlayer.rate == 0 {
        pausedOnMain.set(Thread.isMainThread)
        paused.fulfill()
      }
    }
    defer { observation.invalidate() }

    player.pause()

    wait(for: [paused], timeout: 5)
    XCTAssertEqual(pausedOnMain.value, true)
  }

  /// Moving the debounce to the main queue keeps its cancel: a pause inside the
  /// window drops the earlier play.
  func testPlayThenPause_WithinTheDebounceWindow_RunsOnlyThePause() {
    let player = QueuelessPlayer(tableOfContents: toc)
    players.append(player)
    var startedCount = 0
    player.playbackStatePublisher
      .sink { if case .started = $0 { startedCount += 1 } }
      .store(in: &cancellables)
    let windowPassed = expectation(description: "the debounce window has passed")

    player.play()
    player.pause()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { windowPassed.fulfill() }

    wait(for: [windowPassed], timeout: 5)
    XCTAssertEqual(startedCount, 0)
  }
}
