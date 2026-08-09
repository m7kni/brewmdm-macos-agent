import AppKit
import BrewMDMXPC
import SwiftUI

enum BrewMDMNativeColors {
  static let accent = adaptive(
    name: "BrewMDMAccent",
    light: (0, 118, 77),
    dark: (62, 175, 134)
  )
  static let accentTint = adaptive(
    name: "BrewMDMAccentTint",
    light: (211, 240, 226),
    dark: (10, 49, 35)
  )
  static let success = adaptive(
    name: "BrewMDMSuccess",
    light: (0, 119, 55),
    dark: (63, 177, 113)
  )
  static let successTint = adaptive(
    name: "BrewMDMSuccessTint",
    light: (209, 237, 217),
    dark: (9, 41, 23)
  )
  static let warning = adaptive(
    name: "BrewMDMWarning",
    light: (144, 94, 0),
    dark: (224, 175, 59)
  )
  static let warningTint = adaptive(
    name: "BrewMDMWarningTint",
    light: (248, 234, 206),
    dark: (45, 31, 1)
  )
  static let ember = adaptive(
    name: "BrewMDMEmber",
    light: (194, 23, 37),
    dark: (243, 98, 93)
  )
  static let emberTint = adaptive(
    name: "BrewMDMEmberTint",
    light: (255, 216, 212),
    dark: (58, 20, 18)
  )

  private static func adaptive(
    name: String,
    light: (Int, Int, Int),
    dark: (Int, Int, Int)
  ) -> Color {
    Color(
      nsColor: NSColor(name: NSColor.Name(name)) { appearance in
        let components =
          appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
          ? dark
          : light
        return NSColor(
          srgbRed: CGFloat(components.0) / 255,
          green: CGFloat(components.1) / 255,
          blue: CGFloat(components.2) / 255,
          alpha: 1
        )
      })
  }
}

extension BrewMDMStatusTone {
  var foregroundColor: Color {
    switch self {
    case .accent: BrewMDMNativeColors.accent
    case .success: BrewMDMNativeColors.success
    case .warning: BrewMDMNativeColors.warning
    case .ember: BrewMDMNativeColors.ember
    case .neutral: Color.secondary
    }
  }

  var tintColor: Color {
    switch self {
    case .accent: BrewMDMNativeColors.accentTint
    case .success: BrewMDMNativeColors.successTint
    case .warning: BrewMDMNativeColors.warningTint
    case .ember: BrewMDMNativeColors.emberTint
    case .neutral: Color.secondary.opacity(0.1)
    }
  }

  var tileColor: Color { foregroundColor.opacity(0.12) }
}

struct BrewMDMStatusHero: View {
  enum Size {
    case window
    case popover
  }

  let presentation: BrewMDMStatusHeroPresentation
  var size: Size = .window

  var body: some View {
    HStack(alignment: .top, spacing: size == .window ? 14 : 11) {
      Image(systemName: presentation.symbol)
        .font(size == .window ? .title2 : .title3)
        .foregroundStyle(presentation.tone.foregroundColor)
        .frame(
          width: size == .window ? 46 : 40,
          height: size == .window ? 46 : 40
        )
        .background(
          presentation.tone.tileColor,
          in: RoundedRectangle(cornerRadius: size == .window ? 12 : 10)
        )
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: size == .window ? 4 : 2) {
        Text(presentation.title)
          .font(size == .window ? .title3.weight(.semibold) : .headline)
          .fixedSize(horizontal: false, vertical: true)
        if !presentation.detail.isEmpty {
          Text(presentation.detail)
            .font(size == .window ? .body : .caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("brewmdm-status-hero")
  }
}

struct BrewMDMStatusPill: View {
  let text: String
  let tone: BrewMDMStatusTone

  var body: some View {
    Text(text)
      .font(.caption2.weight(.medium))
      .foregroundStyle(tone.foregroundColor)
      .padding(.vertical, 2)
      .padding(.horizontal, 8)
      .background(tone.tintColor, in: Capsule())
      .accessibilityLabel(text)
  }
}

struct BrewMDMFigure: View {
  let value: String
  let label: String
  var compact = false

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(value)
        .font(compact ? .headline : .title3.weight(.semibold))
        .monospacedDigit()
      Text(label)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

struct BrewMDMInsetPanel<Content: View>: View {
  let fill: Color
  @ViewBuilder let content: Content

  init(
    fill: Color = Color(nsColor: .controlBackgroundColor),
    @ViewBuilder content: () -> Content
  ) {
    self.fill = fill
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      content
    }
    .padding(.vertical, 14)
    .padding(.horizontal, 16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(fill)
    .overlay {
      RoundedRectangle(cornerRadius: 8)
        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
    }
    .clipShape(RoundedRectangle(cornerRadius: 8))
  }
}

struct BrewMDMOperationCard: View {
  let operation: BrewMDMDaemonOperationSummary

  var body: some View {
    BrewMDMInsetPanel {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: "arrow.down.circle")
          .font(.title3)
          .foregroundStyle(BrewMDMNativeColors.accent)
          .frame(width: 36, height: 36)
          .background(
            BrewMDMNativeColors.accent.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 9)
          )
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.medium))
        }
      }
      if operation.state == .running {
        ProgressView()
          .progressViewStyle(.linear)
          .accessibilityLabel("Running")
      } else {
        BrewMDMStatusPill(text: "Preparing", tone: .neutral)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-active-operation")
  }

  private var title: String {
    switch operation.operation {
    case .install: "Installing \(operation.targetIdentity)"
    case .upgrade: "Upgrading \(operation.targetIdentity)"
    case .uninstall: "Removing \(operation.targetIdentity)"
    }
  }
}

struct BrewMDMSidebarStatusLine: View {
  let text: String
  let tone: BrewMDMStatusTone

  var body: some View {
    HStack(spacing: 7) {
      Circle()
        .fill(tone.foregroundColor)
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
      Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("brewmdm-sidebar-status")
  }
}
