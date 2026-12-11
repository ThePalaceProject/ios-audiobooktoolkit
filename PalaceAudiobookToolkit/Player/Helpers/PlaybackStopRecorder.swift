//
//  PlaybackStopRecorder.swift
//  PalaceAudiobookToolkit
//
//  One error-level device-log line per reason playback stopped, so an exported
//  log says why a book went quiet. Lines carry kinds, counts and system enum
//  names only: never a book, a track address, a URL or an account.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import AVFoundation
import Foundation

// MARK: - PlaybackStopCause

enum PlaybackStopCause: Equatable, Sendable {
  /// `pause()` on the player: the patron, a remote command, the sleep timer, or
  /// the app itself (before an unload on sign-out or return, or on DRM expiry).
  case patronPause
  case routeChange(reason: String, previousOutputs: [String], newOutputs: [String])
  case interruptionBegan(wasPlaying: Bool)
  case interruptionEndedWithoutResume(options: UInt)
  case itemEnded(trackIndex: Int, isLastTrack: Bool)
  case itemFailed(errorDomain: String, code: Int)
  /// The player went from playing (or waiting) to paused and nothing recorded
  /// here explains it.
  case rateZeroWithoutPause(previousStatus: String, reasonForWaitingToPlay: String)
  case unload

  /// Repeats of one kind inside the coalescing window write one line.
  var kind: String {
    switch self {
    case .patronPause: "patronPause"
    case .routeChange: "routeChange"
    case .interruptionBegan: "interruptionBegan"
    case .interruptionEndedWithoutResume: PlaybackStopCause.interruptionEndedKind
    case .itemEnded: "itemEnded"
    case .itemFailed: "itemFailed"
    case .rateZeroWithoutPause: "rateZeroWithoutPause"
    case .unload: "unload"
    }
  }

  static let interruptionEndedKind = "interruptionEnded"

  var description: String {
    switch self {
    case .patronPause:
      "pause requested (patron, remote command, sleep timer or the app)"
    case let .routeChange(reason, previousOutputs, newOutputs):
      "audio route changed, reason \(reason), previous outputs [\(previousOutputs.joined(separator: ", "))], "
        + "new outputs [\(newOutputs.joined(separator: ", "))]"
    case let .interruptionBegan(wasPlaying):
      "audio interruption began, was playing: \(wasPlaying)"
    case let .interruptionEndedWithoutResume(options):
      "audio interruption ended without resume, options \(options)"
    case let .itemEnded(trackIndex, isLastTrack):
      "reached the end of track index \(trackIndex), last track: \(isLastTrack)"
    case let .itemFailed(errorDomain, code):
      "player item failed, \(errorDomain) code \(code)"
    case let .rateZeroWithoutPause(previousStatus, reasonForWaitingToPlay):
      "player stopped with no recorded cause, previous status \(previousStatus), waiting reason \(reasonForWaitingToPlay)"
    case .unload:
      "player unloaded"
    }
  }

  /// Port types only (`BluetoothA2DPOutput`, `Speaker`). Port names are the
  /// patron's own device names and stay out of the log.
  static func routeChange(
    reason: AVAudioSession.RouteChangeReason,
    previousOutputs: [AVAudioSessionPortDescription],
    newOutputs: [AVAudioSessionPortDescription]
  ) -> PlaybackStopCause {
    .routeChange(
      reason: reason.logName,
      previousOutputs: previousOutputs.map(\.portType.rawValue),
      newOutputs: newOutputs.map(\.portType.rawValue)
    )
  }
}

private extension AVAudioSession.RouteChangeReason {
  var logName: String {
    switch self {
    case .unknown: "unknown"
    case .newDeviceAvailable: "newDeviceAvailable"
    case .oldDeviceUnavailable: "oldDeviceUnavailable"
    case .categoryChange: "categoryChange"
    case .override: "override"
    case .wakeFromSleep: "wakeFromSleep"
    case .noSuitableRouteForCategory: "noSuitableRouteForCategory"
    case .routeConfigurationChange: "routeConfigurationChange"
    @unknown default: "raw \(rawValue)"
    }
  }
}

private extension AVPlayer.TimeControlStatus {
  var logName: String {
    switch self {
    case .paused: "paused"
    case .waitingToPlayAtSpecifiedRate: "waiting"
    case .playing: "playing"
    @unknown default: "raw \(rawValue)"
    }
  }
}

// MARK: - PlaybackStopRecorder

/// Called from notification threads, the player's debounce queue and the main
/// queue, so its state sits behind one lock; the sink runs outside it.
final class PlaybackStopRecorder: @unchecked Sendable {
  typealias Sink = (String) -> Void
  typealias Scheduler = (TimeInterval, @escaping @Sendable () -> Void) -> Void

  /// One system event can reach a handler two or three times while the
  /// audio-session observers are registered more than once.
  static let coalescingWindow: TimeInterval = 1
  /// How long a pause must hold before it counts as a stop. Seeks and queue
  /// rebuilds pause the player and start it again within this time.
  static let stopConfirmationDelay: TimeInterval = 1

  private let sink: Sink
  private let now: () -> Date
  private let schedule: Scheduler
  private let lock = NSLock()
  private var lastWrittenByKind: [String: Date] = [:]
  private var lastCauseAt: Date?
  private var lastStatus: AVPlayer.TimeControlStatus?
  private var lastWaitingReason: AVPlayer.WaitingReason?

  init(
    sink: @escaping Sink = { ATLog(.error, $0) },
    now: @escaping () -> Date = Date.init,
    schedule: @escaping Scheduler = { delay, work in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  ) {
    self.sink = sink
    self.now = now
    self.schedule = schedule
  }

  func record(_ cause: PlaybackStopCause) {
    let line: String? = lock.withLock {
      let at = now()
      lastCauseAt = at
      return admit(kind: cause.kind, at: at) ? "Playback stop: \(cause.description)" : nil
    }
    if let line {
      sink(line)
    }
  }

  /// An interruption handler resumed playback. A second registration of the
  /// same handler that then finds no reason to resume is not a stop.
  func recordInterruptionResumed() {
    lock.withLock {
      lastWrittenByKind[PlaybackStopCause.interruptionEndedKind] = now()
    }
  }

  /// Fed from the player's `timeControlStatus` observer. A change to paused
  /// from playing or waiting is written as a stop when it still holds after
  /// `stopConfirmationDelay` and no cause was recorded from one coalescing
  /// window before it onward.
  func timeControlStatusDidChange(
    to status: AVPlayer.TimeControlStatus,
    reasonForWaitingToPlay: AVPlayer.WaitingReason?,
    currentStatus: @escaping @Sendable () -> AVPlayer.TimeControlStatus
  ) {
    let pending: (stoppedAt: Date, previous: AVPlayer.TimeControlStatus, reason: AVPlayer.WaitingReason?)? =
      lock.withLock {
        let previous = lastStatus
        lastStatus = status
        if let reasonForWaitingToPlay {
          lastWaitingReason = reasonForWaitingToPlay
        }
        guard status == .paused, let previous, previous != .paused else {
          return nil
        }
        return (now(), previous, lastWaitingReason)
      }
    guard let pending else {
      return
    }
    schedule(Self.stopConfirmationDelay) { [self] in
      guard currentStatus() == .paused else {
        return
      }
      let line: String? = lock.withLock {
        if let lastCauseAt, lastCauseAt >= pending.stoppedAt.addingTimeInterval(-Self.coalescingWindow) {
          return nil
        }
        let cause = PlaybackStopCause.rateZeroWithoutPause(
          previousStatus: pending.previous.logName,
          reasonForWaitingToPlay: pending.reason?.rawValue ?? "none"
        )
        return admit(kind: cause.kind, at: now()) ? "Playback stop: \(cause.description)" : nil
      }
      if let line {
        sink(line)
      }
    }
  }

  /// Call with the lock held.
  private func admit(kind: String, at: Date) -> Bool {
    if let last = lastWrittenByKind[kind], at.timeIntervalSince(last) < Self.coalescingWindow {
      return false
    }
    lastWrittenByKind[kind] = at
    return true
  }
}
