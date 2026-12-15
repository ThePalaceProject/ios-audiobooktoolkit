//
//  PlaybackSliderAccessibilityTests.swift
//  PalaceAudiobookToolkitTests
//
//  The seek bar must be one adjustable VoiceOver element: a swipe up or down
//  seeks, and focus stays on it while the position updates.
//

import SwiftUI
import UIKit
import XCTest
@testable import PalaceAudiobookToolkit

@MainActor
final class PlaybackSliderAccessibilityTests: XCTestCase {

  /// Hosted SwiftUI views publish an accessibility tree only while the
  /// accessibility runtime is on, as it is under VoiceOver or XCUITest. This
  /// turns on the same automation mode for the test and puts it back after.
  private enum AutomationMode {
    typealias Getter = @convention(c) () -> Int32
    typealias Setter = @convention(c) (Int32) -> Void
    static let symbols: (get: Getter, set: Setter)? = {
      guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
            let get = dlsym(handle, "_AXSAutomationEnabled"),
            let set = dlsym(handle, "_AXSSetAutomationEnabled") else { return nil }
      return (unsafeBitCast(get, to: Getter.self), unsafeBitCast(set, to: Setter.self))
    }()
  }

  private var originalAutomation: Int32?
  private var window: UIWindow?

  override func setUp() async throws {
    try await super.setUp()
    let symbols = try XCTUnwrap(AutomationMode.symbols, "the accessibility runtime cannot be reached")
    originalAutomation = symbols.get()
    symbols.set(1)
  }

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
    if let originalAutomation, let symbols = AutomationMode.symbols {
      symbols.set(originalAutomation)
    }
    try await super.tearDown()
  }

  private final class SeekSpy {
    var commits: [Double] = []
  }

  private final class PositionBox {
    var value: Double
    init(_ value: Double) { self.value = value }
  }

  /// Lets SwiftUI re-render until the bar reads `value`, or 5 s pass.
  private func waitForValue(_ value: String, in view: UIView) {
    let deadline = Date().addingTimeInterval(5)
    while adjustableElements(in: view).first?.accessibilityValue != value, Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
  }

  private func host(
    value: Double, spy: SeekSpy, bound box: PositionBox? = nil,
    scheduleReset: ((@escaping () -> Void) -> Void)? = nil
  ) -> UIView {
    // Built as AudiobookPlayerView builds it, so the spoken value is the one
    // the app ships.
    let binding = box.map { box in Binding(get: { box.value }, set: { box.value = $0 }) } ?? .constant(value)
    var slider = PlaybackSliderView(value: binding) { spy.commits.append($0) }
    if let scheduleReset { slider.scheduleReset = scheduleReset }
    let controller = UIHostingController(rootView: slider.frame(width: 300))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
    window.rootViewController = controller
    window.isHidden = false
    controller.view.setNeedsLayout()
    controller.view.layoutIfNeeded()
    self.window = window
    return controller.view
  }

  private func elements(in object: NSObject) -> [NSObject] {
    var found: [NSObject] = []
    let children: [NSObject]
    if let list = object.accessibilityElements as? [NSObject] {
      children = list
    } else if let view = object as? UIView {
      children = view.subviews
    } else {
      children = []
    }
    for child in children {
      if child.isAccessibilityElement {
        found.append(child)
      } else {
        found.append(contentsOf: elements(in: child))
      }
    }
    return found
  }

  private func adjustableElements(in view: UIView) -> [NSObject] {
    // The tree is built on the next run-loop turn after layout.
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    return elements(in: view).filter { $0.accessibilityTraits.contains(.adjustable) }
  }

  func testSeekBar_IsOneAdjustableElement_WithLabelAndValue() throws {
    let view = host(value: 0.4, spy: SeekSpy())

    let adjustable = adjustableElements(in: view)

    XCTAssertEqual(adjustable.count, 1)
    let element = try XCTUnwrap(adjustable.first)
    XCTAssertEqual(element.accessibilityLabel, Strings.ScrubberView.playbackPosition)
    XCTAssertEqual(element.accessibilityValue, "40%")
  }

  /// 0.29 is stored just under 29%, so the spoken percent rounds rather than
  /// truncates.
  func testSeekBar_SpokenValue_RoundsToTheNearestPercent() throws {
    let element = try XCTUnwrap(adjustableElements(in: host(value: 0.29, spy: SeekSpy())).first)

    XCTAssertEqual(element.accessibilityValue, "29%")
  }

  /// A position just past the chapter end reads as 100%, never more.
  func testSeekBar_SpokenValue_PastTheEnd_ReadsOneHundredPercent() throws {
    let element = try XCTUnwrap(adjustableElements(in: host(value: 1.02, spy: SeekSpy())).first)

    XCTAssertEqual(element.accessibilityValue, "100%")
  }

  func testSeekBar_VoiceOverIncrement_SeeksForwardOneStep() throws {
    let spy = SeekSpy()
    let element = try XCTUnwrap(adjustableElements(in: host(value: 0.4, spy: spy)).first)

    element.accessibilityIncrement()

    XCTAssertEqual(spy.commits.count, 1)
    XCTAssertEqual(try XCTUnwrap(spy.commits.first), 0.45, accuracy: 0.0001)
  }

  func testSeekBar_VoiceOverDecrement_SeeksBackOneStep() throws {
    let spy = SeekSpy()
    let element = try XCTUnwrap(adjustableElements(in: host(value: 0.4, spy: spy)).first)

    element.accessibilityDecrement()

    XCTAssertEqual(spy.commits.count, 1)
    XCTAssertEqual(try XCTUnwrap(spy.commits.first), 0.35, accuracy: 0.0001)
  }

  /// The bar shows the new position as soon as VoiceOver steps, before the
  /// player reports it.
  func testSeekBar_VoiceOverIncrement_ShowsTheNewPositionAtOnce() throws {
    // The reset never runs, so the read cannot race it.
    let view = host(value: 0.4, spy: SeekSpy(), scheduleReset: { _ in })
    try XCTUnwrap(adjustableElements(in: view).first).accessibilityIncrement()
    waitForValue("45%", in: view)

    XCTAssertEqual(adjustableElements(in: view).first?.accessibilityValue, "45%")
  }

  /// Once the step settles, the bar shows the player's position again.
  func testSeekBar_AfterTheStepSettles_ShowsTheLivePositionAgain() throws {
    var pendingReset: (() -> Void)?
    let view = host(value: 0.4, spy: SeekSpy(), scheduleReset: { pendingReset = $0 })
    try XCTUnwrap(adjustableElements(in: view).first).accessibilityIncrement()
    // The bar reads 40% before the step too, so see the held 45% first.
    waitForValue("45%", in: view)
    XCTAssertEqual(adjustableElements(in: view).first?.accessibilityValue, "45%")
    try XCTUnwrap(pendingReset)()
    waitForValue("40%", in: view)

    XCTAssertEqual(adjustableElements(in: view).first?.accessibilityValue, "40%")
  }

  func testSeekBar_VoiceOverIncrement_UpdatesTheBoundPosition() throws {
    let box = PositionBox(0.4)
    try XCTUnwrap(adjustableElements(in: host(value: 0.4, spy: SeekSpy(), bound: box)).first)
      .accessibilityIncrement()

    XCTAssertEqual(box.value, 0.45, accuracy: 0.0001)
  }

  func testSteppedValue_StaysWithinTheTrack() {
    XCTAssertEqual(PlaybackSliderView.steppedValue(from: 0.98, by: 0.05), 1)
    XCTAssertEqual(PlaybackSliderView.steppedValue(from: 0.02, by: -0.05), 0)
    XCTAssertEqual(PlaybackSliderView.steppedValue(from: 0.5, by: 0.05), 0.55, accuracy: 0.0001)
  }
}
