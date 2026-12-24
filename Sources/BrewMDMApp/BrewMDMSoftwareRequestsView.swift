import BrewMDMProtocol
import SwiftUI

struct BrewMDMSoftwareRequestsView: View {
  @ObservedObject var viewModel: BrewMDMStatusViewModel

  var body: some View {
    List {
      switch viewModel.cataloguePresentation {
      case .loading:
        ProgressView("Loading authorised catalogue…")
      case .available(_, let requests, let justificationUTF8BytesMaximum):
        Section {
          requestForm(justificationUTF8BytesMaximum: justificationUTF8BytesMaximum)
        }
        .accessibilityIdentifier("brewmdm-request-form")

        Section("Your requests") {
          if requests.isEmpty {
            Text("You have not asked for anything yet.")
              .foregroundStyle(.secondary)
          } else {
            ForEach(requests, id: \.requestId) { request in
              requestOutcome(request)
            }
          }
        }
      case .unavailable(let reason):
        Text(reason)
        Text(
          "Formula installation and package requests cannot be started until the daemon supplies an authorised catalogue."
        )
        .foregroundStyle(.secondary)
      }
    }
    .listStyle(.inset)
    .accessibilityIdentifier("brewmdm-request-list")
  }

  private func requestForm(justificationUTF8BytesMaximum: UInt64) -> some View {
    VStack(alignment: .leading) {
      Text("Ask for something that is not in the catalogue")
        .font(.headline)
      Text("Your administrator decides. Nothing is installed by submitting this.")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Picker("Kind", selection: $viewModel.requestDraft.kind) {
        Text("Formula").tag(CataloguePackageKindV1.formula)
        Text("Cask").tag(CataloguePackageKindV1.cask)
      }
      .pickerStyle(.segmented)
      TextField("Package identity", text: $viewModel.requestDraft.identity)
      TextField("Why you need it", text: $viewModel.requestDraft.justification, axis: .vertical)
        .lineLimit(2...4)
      Text("Plain language is fine. Your administrator sees this.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Text("\(viewModel.requestDraft.justification.utf8.count) / \(justificationUTF8BytesMaximum) bytes")
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      Button("Submit request") {
        Task {
          let draft = viewModel.requestDraft
          await viewModel.requestCatalogueItem(
            kind: draft.kind,
            identity: draft.identity,
            justification: draft.justification
          )
        }
      }
      .disabled(
        viewModel.isCatalogueActionRunning
          || viewModel.requestDraft.identity.isEmpty
          || viewModel.requestDraft.justification.isEmpty
          || UInt64(viewModel.requestDraft.justification.utf8.count)
            > justificationUTF8BytesMaximum
      )
    }
  }

  private func requestOutcome(_ request: CatalogueRequestV1) -> some View {
    HStack(alignment: .top) {
      VStack(alignment: .leading, spacing: 4) {
        Text(request.identity)
          .font(.subheadline.monospaced())
        if let detail = requestDetail(request) {
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 12)
      BrewMDMSoftwareRequestPill(state: request.state)
    }
    .accessibilityElement(children: .contain)
  }

  private func requestDetail(_ request: CatalogueRequestV1) -> String? {
    switch request.state {
    case .pending:
      "Submitted \(relativeTime(request.createdAt))"
    case .approved:
      "Added to your catalogue. Install it from Catalogue."
    case .rejected:
      request.rejectionReason
    case .withdrawn:
      "Withdrawn before it was decided."
    }
  }

  private func relativeTime(_ timestamp: UInt64) -> String {
    let elapsed = max(0, Int(Date().timeIntervalSince1970) - Int(timestamp))
    return switch elapsed {
    case 0..<60:
      "0m ago"
    case 60..<3_600:
      "\(elapsed / 60)m ago"
    case 3_600..<86_400:
      "\(elapsed / 3_600)h ago"
    default:
      "\(elapsed / 86_400)d ago"
    }
  }
}

struct BrewMDMSoftwareRequestPill: View {
  let state: CatalogueRequestStateV1

  var body: some View {
    let presentation: (String, BrewMDMStatusTone) =
      switch state {
      case .pending: ("Pending", .warning)
      case .approved: ("Approved", .success)
      case .rejected: ("Rejected", .ember)
      case .withdrawn: ("Withdrawn", .neutral)
      }
    return BrewMDMStatusPill(text: presentation.0, tone: presentation.1)
  }
}
