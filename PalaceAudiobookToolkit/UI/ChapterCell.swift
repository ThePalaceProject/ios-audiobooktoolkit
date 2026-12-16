//
//  ChapterCell.swift
//  PalaceAudiobookToolkit
//
//  Created by Maurice Carrier on 4/7/24.
//  Copyright © 2024 The Palace Project. All rights reserved.
//

import Combine
import SwiftUI

struct ChapterCell: View {
  var chapter: Chapter
  var isCurrentChapter: Bool = false
  var action: () -> Void

  var body: some View {
    Button {
      action()
    } label: {
      NameAndTimeRow {
        Text(chapter.title)
          .palaceFont(.body)
          .foregroundColor(isCurrentChapter ? .accentColor : .primary)
          .fontWeight(isCurrentChapter ? .semibold : .regular)
      } time: {
        Text(HumanReadableTimestamp(timeInterval: chapter.duration ?? chapter.position.track.duration).timecode)
          .accessibility(label: Text(HumanReadableTimestamp(timeInterval: chapter.duration ?? 0.0)
              .accessibleDescription
          ))
          .palaceFont(.body)
          .foregroundColor(isCurrentChapter ? .accentColor : .secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 8)
      .padding(.horizontal, 12)
      .contentShape(RoundedRectangle(cornerRadius: 6))
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(isCurrentChapter ? Color.accentColor.opacity(0.1) : Color.clear)
      )
    }
    .buttonStyle(.plain)
  }
}

// MARK: - NameAndTimeRow

/// A name with its time at the right. The time goes under the name at the
/// accessibility text sizes, where the two do not fit side by side on a phone.
struct NameAndTimeRow<Name: View, Time: View>: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ViewBuilder var name: Name
  @ViewBuilder var time: Time

  var body: some View {
    let layout = dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading))
      : AnyLayout(HStackLayout())
    layout {
      name
        // A button centers the lines of a wrapped text unless told otherwise.
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
      time
        .fixedSize()
    }
  }
}
