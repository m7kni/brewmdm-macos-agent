import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI

struct BrewMDMNativeRGB: Equatable, Sendable {
  let red: Int
  let green: Int
  let blue: Int
}

struct BrewMDMNativeColorPair: Equatable, Sendable {
  let lightForeground: BrewMDMNativeRGB
  let lightTint: BrewMDMNativeRGB
  let darkForeground: BrewMDMNativeRGB
  let darkTint: BrewMDMNativeRGB
}

enum BrewMDMNativeColors {
  static let accentPair = BrewMDMNativeColorPair(
    lightForeground: .init(red: 0, green: 118, blue: 77),
    lightTint: .init(red: 211, green: 240, blue: 226),
    darkForeground: .init(red: 62, green: 175, blue: 134),
    darkTint: .init(red: 10, green: 49, blue: 35)
  )
  static let successPair = BrewMDMNativeColorPair(
    lightForeground: .init(red: 0, green: 119, blue: 55),
    lightTint: .init(red: 209, green: 237, blue: 217),
    darkForeground: .init(red: 63, green: 177, blue: 113),
    darkTint: .init(red: 9, green: 41, blue: 23)
  )
  static let warningPair = BrewMDMNativeColorPair(
    lightForeground: .init(red: 144, green: 94, blue: 0),
    lightTint: .init(red: 248, green: 234, blue: 206),
    darkForeground: .init(red: 224, green: 175, blue: 59),
    darkTint: .init(red: 45, green: 31, blue: 1)
  )
  static let emberPair = BrewMDMNativeColorPair(
    lightForeground: .init(red: 194, green: 23, blue: 37),
    lightTint: .init(red: 255, green: 216, blue: 212),
    darkForeground: .init(red: 243, green: 98, blue: 93),
    darkTint: .init(red: 58, green: 20, blue: 18)
  )

  static let semanticPairs = [accentPair, successPair, warningPair, emberPair]

  static let prominentButtonFill = Color(.sRGB, red: 0, green: 96.0 / 255, blue: 62.0 / 255)

  static let accent = adaptive(
    name: "BrewMDMAccent", pair: accentPair, foreground: true)
  static let accentTint = adaptive(
    name: "BrewMDMAccentTint", pair: accentPair, foreground: false)
  static let success = adaptive(
    name: "BrewMDMSuccess", pair: successPair, foreground: true)
  static let successTint = adaptive(
    name: "BrewMDMSuccessTint", pair: successPair, foreground: false)
  static let warning = adaptive(
    name: "BrewMDMWarning", pair: warningPair, foreground: true)
  static let warningTint = adaptive(
    name: "BrewMDMWarningTint", pair: warningPair, foreground: false)
  static let ember = adaptive(
    name: "BrewMDMEmber", pair: emberPair, foreground: true)
  static let emberTint = adaptive(
    name: "BrewMDMEmberTint", pair: emberPair, foreground: false)

  private static func adaptive(
    name: String,
    pair: BrewMDMNativeColorPair,
    foreground: Bool
  ) -> Color {
    Color(
      nsColor: NSColor(name: NSColor.Name(name)) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let components =
          switch (isDark, foreground) {
          case (false, true): pair.lightForeground
          case (false, false): pair.lightTint
          case (true, true): pair.darkForeground
          case (true, false): pair.darkTint
          }
        return NSColor(
          srgbRed: CGFloat(components.red) / 255,
          green: CGFloat(components.green) / 255,
          blue: CGFloat(components.blue) / 255,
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
        Image(systemName: statePresentation.symbol)
          .font(.title3)
          .foregroundStyle(statePresentation.tone.foregroundColor)
          .frame(width: 36, height: 36)
          .background(
            statePresentation.tone.tileColor,
            in: RoundedRectangle(cornerRadius: 9)
          )
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.medium))
          if operation.state == .running {
            Text("Authorised by your administrator")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
      if operation.state == .running {
        ProgressView()
          .progressViewStyle(.linear)
          .accessibilityLabel("Running")
      } else {
        BrewMDMStatusPill(text: statePresentation.title, tone: statePresentation.tone)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("brewmdm-active-operation")
  }

  private var title: String {
    BrewMDMNativePresentation.operationTitle(operation)
  }

  private var statePresentation: BrewMDMOperationStatePresentation {
    BrewMDMNativePresentation.operationState(operation.state)
  }
}

enum BrewMDMCatalogueDisposition: Equatable {
  case installed(version: String?)
  case installing
  case installable
  case caskManaged
  case unavailable(String)

  init(
    entry: CatalogueEntryV1,
    activeOperation: BrewMDMDaemonOperationSummary?,
    installedVersion: String? = nil
  ) {
    if activeOperation?.state == .running,
      activeOperation?.operation == .install,
      activeOperation?.targetIdentity == entry.identity,
      activeOperation?.targetKind.rawValue == entry.kind.rawValue
    {
      self = .installing
    } else if let installedVersion {
      self = .installed(version: installedVersion)
    } else if entry.kind == .formula, entry.selfInstallable {
      self = .installable
    } else if entry.kind == .cask {
      self = .caskManaged
    } else {
      self = .unavailable(entry.selfInstallUnavailableReason ?? "Self-install unavailable.")
    }
  }
}

struct BrewMDMCatalogueEntryID: Hashable {
  let kind: String
  let identity: String
}

extension CatalogueEntryV1 {
  var brewMDMStableID: BrewMDMCatalogueEntryID {
    BrewMDMCatalogueEntryID(kind: kind.rawValue, identity: identity)
  }
}

struct BrewMDMCatalogueActionButton: View {
  let title: String
  let itemName: String
  let action: () -> Void

  var accessibilityName: String { "\(title) \(itemName)" }

  var body: some View {
    Button(title, action: action)
      .accessibilityLabel(accessibilityName)
  }
}

struct BrewMDMCatalogueRow: View {
  let entry: CatalogueEntryV1
  let disposition: BrewMDMCatalogueDisposition
  let install: () -> Void
  let installDisabled: Bool

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      rowContent
      if disposition == .installable {
        BrewMDMCatalogueActionButton(
          title: String(localized: "Install"), itemName: entry.displayName, action: install
        )
        .disabled(installDisabled)
      }
    }
  }

  private var rowContent: some View {
    HStack(alignment: .center, spacing: 10) {
      Text(entry.kind == .formula ? "f" : "c")
        .font(.caption.monospaced().weight(.medium))
        .frame(width: 30, height: 30)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(entry.displayName)
          .font(.subheadline.weight(.medium))
        Text(entry.description ?? entry.identity)
          .font(entry.description == nil ? .caption.monospaced() : .caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      if disposition != .installable {
        trailing
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(rowAccessibilityLabel)
  }

  @ViewBuilder
  private var trailing: some View {
    switch disposition {
    case .installed(let version):
      BrewMDMStatusPill(
        text: version.map { "Installed \($0)" } ?? "Installed",
        tone: .success
      )
    case .installing:
      ProgressView()
        .accessibilityLabel("Installing")
    case .installable:
      EmptyView()
    case .caskManaged:
      Text("Casks are installed by your administrator")
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.trailing)
        .fixedSize(horizontal: false, vertical: true)
    case .unavailable(let reason):
      Text(reason)
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.trailing)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var rowAccessibilityLabel: String {
    let description = entry.description ?? entry.identity
    let dispositionText =
      switch disposition {
      case .installed(let version):
        version.map { "Installed \($0)" } ?? "Installed"
      case .installing:
        "Installing"
      case .installable:
        "Available to install"
      case .caskManaged:
        "Casks are installed by your administrator"
      case .unavailable(let reason):
        reason
      }
    return "\(entry.displayName), \(description), \(dispositionText)"
  }
}

struct BrewMDMCatalogueSectionHeader: View {
  let title: String
  let count: Int
  let note: String?

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text("\(title) · \(count)")
        .font(.caption.weight(.semibold))
        .textCase(.uppercase)
      Spacer()
      if let note {
        Text(note)
          .font(.caption2)
          .foregroundStyle(Color(nsColor: .labelColor))
      }
    }
  }
}

enum BrewMDMSoftwareTab: String, CaseIterable, Identifiable {
  case catalogue
  case requests

  var id: Self { self }

  var title: String {
    switch self {
    case .catalogue: "Catalogue"
    case .requests: "Requests"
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

struct BrewMDMUpgradeDeferralCard: View {
  let deferral: BrewMDMDaemonUpgradeDeferralSummary

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { context in
      let presentation = BrewMDMNativePresentation.upgradeDeferral(
        deferral,
        now: context.date
      )
      BrewMDMInsetPanel(
        fill: presentation.tone == .ember || presentation.tone == .warning
          ? presentation.tone.tintColor
          : Color(nsColor: .controlBackgroundColor)
      ) {
        HStack(alignment: .top, spacing: 10) {
          Image(systemName: presentation.symbol)
            .font(.title3)
            .foregroundStyle(presentation.tone.foregroundColor)
            .frame(width: 32, height: 32)
            .background(
              presentation.tone.tileColor,
              in: RoundedRectangle(cornerRadius: 8)
            )
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
              Text(presentation.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .help(presentation.title)
              Spacer(minLength: 4)
              BrewMDMStatusPill(text: presentation.stateTitle, tone: presentation.tone)
            }
            Text(presentation.detail)
              .font(.caption)
              .foregroundStyle(Color(nsColor: .labelColor))
              .fixedSize(horizontal: false, vertical: true)
            if let deadlineText = presentation.deadlineText {
              Text(deadlineText)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(presentation.tone.foregroundColor)
            }
          }
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("brewmdm-upgrade-deferral-\(deferral.targetIdentity)")
    }
  }
}

/// Keep the instructions and copy action on the same clock as the code.
struct BrewMDMApprovalTimeline<Content: View>: View {
  let presentation: BrewMDMEnrollmentPresentation
  let model: BrewMDMStatusViewModel
  @ViewBuilder let content: (String, Date) -> Content

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let _ = model.postEnrollmentExpiryAnnouncement(
        expiresAt: presentation.expiresAt, now: context.date)
      if let code = presentation.currentCode(at: context.date) {
        content(code, context.date)
      } else {
        Text("This code has expired. Wait for a new code before sending it to your administrator.")
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}
