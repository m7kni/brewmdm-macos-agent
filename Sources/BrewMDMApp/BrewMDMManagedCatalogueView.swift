import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI

@MainActor
struct BrewMDMManagedCatalogueView: View {
  @ObservedObject private var model: BrewMDMManagedCatalogueModel
  @State private var search = ""
  @State private var pending: BrewMDMManagedCatalogueModel.Selection?
  @State private var lookup: Task<Void, Never>?

  init(model: BrewMDMManagedCatalogueModel) {
    self.model = model
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        TextField("Search signed packages", text: $search)
          .onSubmit(startSearch)
        Button("Search", action: startSearch)
      }
      .padding(.horizontal)
      List {
        switch model.presentation {
        case .idle:
          Text("Search for a signed package, or search with an empty field to browse.")
            .foregroundStyle(.secondary)
        case .loading:
          ProgressView("Loading signed packages…")
        case .failed(let message):
          Text(message).foregroundStyle(.secondary)
        case .ready(let page):
          pageContent(page)
        }
      }
      .listStyle(.inset)
    }
    .task { await model.browseOnAppearance() }
    .onChange(of: search) { _, _ in discardPage() }
    .onDisappear { discardPage() }
    .confirmationDialog(
      "Request this signed package?",
      isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
      presenting: pending
    ) { selection in
      Button("Send request") {
        pending = nil
        Task { await model.request(selection) }
      }
      Button("Cancel", role: .cancel) { pending = nil }
    } message: { selection in
      Text("Request \(selection.title), version \(selection.package.targetVersion). The app sends a request only; it does not install the package.")
    }
  }

  @ViewBuilder
  private func pageContent(_ page: BrewMDMManagedCatalogueModel.Page) -> some View {
    if page.rows.isEmpty {
      Text("No signed packages are available on this page.").foregroundStyle(.secondary)
    }
    switch page.action {
    case .submitting:
      ProgressView("Sending request…")
    case .retry(let selection):
      Text("The request result is unknown. Retry the same request or refresh the catalogue.")
      Button("Retry request for \(selection.title)") { Task { await model.request(selection) } }
    case .recorded:
      Text("Request recorded. Refresh the catalogue for its current state.")
    case .refused:
      Text("The request was refused. Refresh the catalogue before trying again.")
    case .idle:
      EmptyView()
    }
    ForEach(page.rows, id: \.itemId) { row in
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          Text(row.displayName).font(.headline)
          Text("Version \(row.targetVersion) · \(row.approval == .required ? "Approval required" : "No approval required")")
            .foregroundStyle(.secondary)
          if let request = row.request {
            Text("Request for version \(request.targetVersion): \(stateName(request.state))")
            Text("State reported at \(request.stateAt)")
              .font(.caption)
              .foregroundStyle(.secondary)
            if let reason = request.reason {
              Text(reason).foregroundStyle(.secondary)
            }
          }
          if !row.requestAvailable {
            Text("Not available to request").foregroundStyle(.secondary)
          }
        }
        Spacer()
        if row.requestAvailable {
          Button("Request") { pending = model.selection(for: row) }
            .disabled(!model.canSelect(row))
        }
      }
    }
    if page.next != nil {
      Button("Next page") { startLookup { [model] in await model.nextPage() } }
    }
  }

  private func startSearch() {
    let text = search
    startLookup { [model] in await model.browse(text) }
  }

  private func startLookup(_ read: @escaping @MainActor () async -> Void) {
    pending = nil
    lookup?.cancel()
    lookup = Task { await read() }
  }

  private func discardPage() {
    pending = nil
    lookup?.cancel()
    lookup = nil
    model.invalidatePage()
  }

  private func stateName(_ state: ManagedCatalogueStateV1) -> String {
    switch state {
    case .awaitingApproval: "Awaiting approval"
    case .awaitingInventory: "Awaiting inventory"
    case .queued: "Queued"
    case .awaitingConfirmation: "Awaiting confirmation"
    case .confirmed: "Confirmed by management"
    case .failed: "Failed"
    case .rejected: "Rejected"
    }
  }
}
