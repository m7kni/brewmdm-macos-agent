import AppKit
import BrewMDMProtocol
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
    activeOperation: BrewMDMDaemonOperationSummary?
  ) {
    if activeOperation?.state == .running,
      activeOperation?.operation == .install,
      activeOperation?.targetIdentity == entry.identity,
      activeOperation?.targetKind.rawValue == entry.kind.rawValue
    {
      self = .installing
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

struct BrewMDMCatalogueRow: View {
  let entry: CatalogueEntryV1
  let disposition: BrewMDMCatalogueDisposition
  let install: () -> Void
  let installDisabled: Bool

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      rowContent
      if disposition == .installable {
        Button("Install", action: install)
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
          .foregroundStyle(.tertiary)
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
