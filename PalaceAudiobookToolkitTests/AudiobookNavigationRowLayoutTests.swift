//
//  AudiobookNavigationRowLayoutTests.swift
//  PalaceAudiobookToolkitTests
//
//  Patrons choose a chapter or a bookmark by its name, so the rows show the
//  whole name at every text size.
//

import SwiftUI
import UIKit
import XCTest
@testable import PalaceAudiobookToolkit

@MainActor
final class AudiobookNavigationRowLayoutTests: XCTestCase {

  private final class StubBookmarkDelegate: AudiobookBookmarkDelegate {
    var bookmarks: [TrackPosition] = []
    func saveListeningPosition(at _: TrackPosition, completion: ((String?) -> Void)?) { completion?(nil) }
    func saveBookmark(at _: TrackPosition, completion: ((TrackPosition?) -> Void)?) { completion?(nil) }
    func deleteBookmark(at _: TrackPosition, completion: ((Bool) -> Void)?) { completion?(false) }
    func fetchBookmarks(for _: Tracks, toc _: [Chapter], completion: @escaping ([TrackPosition]) -> Void) {
      completion(bookmarks)
    }
    func flushPendingOperations() {}
    func saveListeningPositionSync(at _: TrackPosition) {}
  }

  /// Hosted SwiftUI views publish an accessibility tree only while the
  /// accessibility runtime is on, as it is under VoiceOver or XCUITest.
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

  private static let shortName = "Tides"
  private static let longName = "Chapter 1: The Extraordinarily Long and Uncharacteristically Stormy Night"
  private static let phone = CGSize(width: 375, height: 667)

  private var originalAutomation: Int32?
  private var windows: [UIWindow] = []

  override func setUp() async throws {
    try await super.setUp()
    let symbols = try XCTUnwrap(AutomationMode.symbols, "the accessibility runtime cannot be reached")
    originalAutomation = symbols.get()
    symbols.set(1)
  }

  override func tearDown() async throws {
    windows.forEach { $0.isHidden = true }
    windows = []
    if let originalAutomation, let symbols = AutomationMode.symbols {
      symbols.set(originalAutomation)
    }
    try await super.tearDown()
  }

  // MARK: - Fixture

  /// A book with one five-minute track for each chapter name.
  private func makeModel(chapters names: [String], bookmarkedChapter: Int? = nil) throws -> AudiobookPlaybackModel {
    let hrefs = names.indices.map { "track-\($0).mp3" }
    let json: [String: Any] = [
      "@context": "http://readium.org/webpub-manifest/context.jsonld",
      "metadata": ["@type": "http://schema.org/Audiobook", "title": "Harbor", "identifier": "urn:test:rows", "language": "en"],
      "readingOrder": hrefs.map { ["href": $0, "title": $0, "type": "audio/mpeg", "duration": 300] as [String: Any] },
      "toc": zip(names, hrefs).map { ["title": $0, "href": "\($1)#t=0"] }
    ]
    let manifest = try Manifest.customDecoder().decode(Manifest.self, from: JSONSerialization.data(withJSONObject: json))
    let audiobook = try XCTUnwrap(
      OpenAccessAudiobook(manifest: manifest, bookIdentifier: "row-layout-test", decryptor: nil, token: nil)
    )
    audiobook.player = PlayerMock(tableOfContents: audiobook.tableOfContents)
    let manager = DefaultAudiobookManager(
      metadata: AudiobookMetadata(title: "Harbor", authors: ["A"]),
      audiobook: audiobook,
      networkService: DefaultAudiobookNetworkService(tracks: audiobook.tableOfContents.allTracks)
    )
    XCTAssertEqual(audiobook.tableOfContents.toc.map(\.title), names, "the fixture lists other chapters")
    if let bookmarkedChapter {
      let delegate = StubBookmarkDelegate()
      var bookmark = audiobook.tableOfContents.toc[bookmarkedChapter].position
      bookmark.lastSavedTimeStamp = "2026-01-01T12:34:56Z"
      delegate.bookmarks = [bookmark]
      manager.bookmarkDelegate = delegate
    }
    return AudiobookPlaybackModel(audiobookManager: manager)
  }

  private func host<Content: View>(_ content: Content, size: CGSize = phone) -> UIView {
    let controller = UIHostingController(rootView: content)
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    window.rootViewController = controller
    window.isHidden = false
    controller.view.layoutIfNeeded()
    windows.append(window)
    return controller.view
  }

  private func hostList(_ model: AudiobookPlaybackModel, _ textSize: DynamicTypeSize) -> UIView {
    host(NavigationStack { AudiobookNavigationView(model: model) }.environment(\.dynamicTypeSize, textSize))
  }

  // MARK: - Reading the list

  private func firstView<V: UIView>(_: V.Type, in view: UIView) -> V? {
    if let match = view as? V { return match }
    return view.subviews.lazy.compactMap { self.firstView(V.self, in: $0) }.first
  }

  /// Runs the main loop until `condition` holds, or fails after 5 s.
  private func wait(for what: String, until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    XCTAssertTrue(condition(), "timed out waiting for \(what)")
  }

  /// `sendActions(for:)` goes through the application object, which a test bundle without a host app lacks.
  private func deliverValueChanged(from control: UIControl) {
    for target in control.allTargets {
      for action in control.actions(forTarget: target, forControlEvent: .valueChanged) ?? [] {
        _ = (target as NSObject).perform(Selector(action), with: control)
      }
    }
  }

  private func cell(_ row: Int, in view: UIView) throws -> UICollectionViewCell {
    let path = IndexPath(item: row, section: 0)
    wait(for: "row \(row)") { self.firstView(UICollectionView.self, in: view)?.cellForItem(at: path) != nil }
    return try XCTUnwrap(firstView(UICollectionView.self, in: view)?.cellForItem(at: path))
  }

  private func rowHeight(_ row: Int, in view: UIView) throws -> CGFloat {
    try cell(row, in: view).bounds.height
  }

  /// The least height `text` needs when it may use the full width of the list.
  private func textHeight(_ text: String, _ textSize: DynamicTypeSize) -> CGFloat {
    UIHostingController(rootView: Text(text).palaceFont(.body).environment(\.dynamicTypeSize, textSize))
      .sizeThatFits(in: CGSize(width: Self.phone.width, height: .greatestFiniteMagnitude)).height
  }

  private func buttonLabels(in object: NSObject) -> [String] {
    if object.isAccessibilityElement {
      return object.accessibilityTraits.contains(.button) ? [object.accessibilityLabel ?? ""] : []
    }
    let children = (object.accessibilityElements as? [NSObject]) ?? (object as? UIView)?.subviews ?? []
    return children.flatMap { buttonLabels(in: $0) }
  }

  // MARK: - Chapters

  func testChapterRow_LargestText_HasRoomForTheWholeName() throws {
    let view = hostList(try makeModel(chapters: [Self.longName, Self.shortName]), .accessibility5)

    XCTAssertGreaterThanOrEqual(try rowHeight(0, in: view), textHeight(Self.longName, .accessibility5))
  }

  func testChapterRow_LargestText_PutsTheDurationUnderTheName() throws {
    let view = hostList(try makeModel(chapters: [Self.shortName]), .accessibility5)

    XCTAssertGreaterThanOrEqual(try rowHeight(0, in: view), 2 * textHeight(Self.shortName, .accessibility5))
  }

  func testChapterRow_DefaultText_LongNameWraps() throws {
    let view = hostList(try makeModel(chapters: [Self.longName, Self.shortName]), .large)

    XCTAssertGreaterThanOrEqual(try rowHeight(0, in: view), textHeight(Self.longName, .large))
    XCTAssertGreaterThan(try rowHeight(0, in: view), try rowHeight(1, in: view))
  }

  func testChapterRow_DefaultText_ShortNameIsFortyPointsHigh() throws {
    let view = hostList(try makeModel(chapters: [Self.longName, Self.shortName]), .large)
    let reference = host(List { Color.clear.frame(height: 40) }.listStyle(.plain))

    XCTAssertEqual(try rowHeight(1, in: view), try rowHeight(0, in: reference), accuracy: 0.5)
  }

  func testChapterRow_VoiceOver_ReadsTheSameAtEveryTextSize() throws {
    let names = [Self.longName, Self.shortName]
    let atDefault = try cell(0, in: hostList(try makeModel(chapters: names), .large))
    let atLargest = try cell(0, in: hostList(try makeModel(chapters: names), .accessibility5))
    wait(for: "spoken rows") { !self.buttonLabels(in: atDefault).isEmpty && !self.buttonLabels(in: atLargest).isEmpty }

    let spoken = buttonLabels(in: atDefault)
    XCTAssertEqual(spoken.count, 1, "a chapter is one item")
    XCTAssertTrue(spoken[0].hasPrefix(Self.longName), "the name comes first: \(spoken[0])")
    XCTAssertGreaterThan(spoken[0].count, Self.longName.count, "the duration is spoken too")
    XCTAssertEqual(buttonLabels(in: atLargest), spoken)
  }

  // MARK: - Bookmarks

  func testBookmarkRow_LargestText_HasRoomForTheWholeName() throws {
    let model = try makeModel(chapters: [Self.longName, Self.shortName], bookmarkedChapter: 0)
    let view = hostList(model, .accessibility5)
    let picker = try XCTUnwrap(firstView(UISegmentedControl.self, in: view))

    picker.selectedSegmentIndex = 1
    deliverValueChanged(from: picker)
    wait(for: "the bookmark list") {
      self.firstView(UICollectionView.self, in: view)?.numberOfItems(inSection: 0) == 1
    }

    XCTAssertGreaterThanOrEqual(try rowHeight(0, in: view), textHeight(Self.longName, .accessibility5))
  }
}
