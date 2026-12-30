import AppKit
import BrewMDMProtocol
import BrewMDMXPC
import SwiftUI

@MainActor
struct BrewMDMManagedCatalogueView: View {
  @ObservedObject private var model: BrewMDMManagedCatalogueModel
  @Binding private var search: String
  @State private var lookup: Task<Void, Never>?

  init(model: BrewMDMManagedCatalogueModel, search: Binding<String>) {
    self.model = model
    _search = search
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        TextField("Search packages and App Store apps", text: $search)
          .onSubmit(startSearch)
        Button("Search", action: startSearch)
        Button("Refresh", action: startRefresh)
          .disabled(!canRefresh)
      }
      .padding(.horizontal)
      List {
        switch model.presentation {
        case .idle:
          Text("Search for a package or app, or search with an empty field to browse.")
            .foregroundStyle(.secondary)
        case .loading:
          ProgressView("Loading the catalogue…")
        case .failed(let message):
          Text(message).foregroundStyle(.secondary)
        case .ready(let page):
          pageContent(page)
        }
      }
      .listStyle(.inset)
    }
    .task {
      if search.isEmpty { await model.browseOnAppearance() }
    }
    .onChange(of: search) { _, _ in model.searchTextDidChange() }
    .onDisappear { discardPage() }
    .confirmationDialog(
      "Send this request?",
      isPresented: Binding(
        get: { model.pendingConfirmation != nil },
        set: { if !$0 { model.cancelConfirmation() } }
      ),
      presenting: model.pendingConfirmation
    ) { selection in
      Button("Send request") {
        model.cancelConfirmation()
        Task { await model.request(selection) }
      }
      Button("Cancel", role: .cancel) { model.cancelConfirmation() }
    } message: { selection in
      Text(BrewMDMCatalogueRowText.confirmation(selection))
    }
  }

  @ViewBuilder
  private func pageContent(_ page: BrewMDMManagedCatalogueModel.Page) -> some View {
    if let category = page.category {
      HStack {
        Text("Category: \(category)")
        Spacer()
        Button("All categories") { browse(category: nil) }
      }
    }
    if page.rows.isEmpty, page.storeRows.isEmpty {
      Text("Nothing is available on this page.").foregroundStyle(.secondary)
    }
    switch page.action {
    case .submitting:
      ProgressView("Sending request…")
    case .retry(let selection):
      Text("The request result is unknown. Retry the same request or refresh the catalogue.")
      Button("Retry request for \(selection.title)") { Task { await model.request(selection) } }
    case .recorded:
      Text("Request recorded. Refresh the catalogue to check its status.")
    case .refused:
      Text("The request was refused. Refresh the catalogue before trying again.")
    case .idle:
      EmptyView()
    }
    if !page.rows.isEmpty {
      Section("Signed packages") {
        ForEach(page.rows, id: \.itemId) { packageRow($0, on: page) }
      }
    }
    if !page.storeRows.isEmpty {
      Section("App Store apps") {
        ForEach(page.storeRows, id: \.itemId) { storeRow($0, on: page) }
      }
    }
    if page.next != nil {
      Button("Next page") { startLookup { [model] in await model.nextPage() } }
    }
  }

  private func packageRow(_ row: ManagedCatalogueItemV2, on page: BrewMDMManagedCatalogueModel.Page) -> some View {
    let install = page.installs[row.itemId]
    return HStack(alignment: .top) {
      icon(row.iconPng)
      VStack(alignment: .leading, spacing: 4) {
        Text(row.displayName).font(.headline)
        Text("Version \(row.targetVersion) · \(row.approval == .required ? "Approval required" : "No approval required")")
          .foregroundStyle(.secondary)
        installLabel(install)
        presentation(description: row.description, category: row.category, on: page)
        if let request = row.request {
          Text("Request for version \(request.targetVersion): \(stateName(request.state))")
          stateDetail(at: request.stateAt, reason: request.reason)
        }
        if BrewMDMCatalogueRowText.showsNotAvailable(install, requestAvailable: row.requestAvailable) {
          Text("Not available to request").foregroundStyle(.secondary)
        }
      }
      Spacer()
      if let title = BrewMDMCatalogueRowText.buttonTitle(install, requestAvailable: row.requestAvailable) {
        BrewMDMCatalogueActionButton(title: title, itemName: row.displayName) {
          model.beginConfirmation(for: row)
        }
        .disabled(!model.canSelect(row))
      }
    }
  }

  private func storeRow(_ row: ManagedCatalogueStoreItemV3, on page: BrewMDMManagedCatalogueModel.Page) -> some View {
    let install = page.installs[row.itemId]
    return HStack(alignment: .top) {
      icon(row.iconPng)
      VStack(alignment: .leading, spacing: 4) {
        Text(row.displayName).font(.headline)
        Text("App Store · Licensed by your organisation").foregroundStyle(.secondary)
        installLabel(install)
        presentation(description: row.description, category: row.category, on: page)
        if let request = row.request {
          Text(BrewMDMStoreRequestText.state(request.state, besideInstallState: install != nil))
          stateDetail(at: request.stateAt, reason: request.reason.map(BrewMDMStoreRequestText.reason))
        } else if row.requestAvailable {
          Text("Available").foregroundStyle(.secondary)
        } else if BrewMDMCatalogueRowText.showsNotAvailable(install, requestAvailable: false) {
          Text("Not available to request").foregroundStyle(.secondary)
        }
      }
      Spacer()
      if let title = BrewMDMCatalogueRowText.buttonTitle(install, requestAvailable: row.requestAvailable) {
        BrewMDMCatalogueActionButton(title: title, itemName: row.displayName) {
          model.beginConfirmation(for: row)
        }
        .disabled(!model.canSelect(row))
      }
    }
  }

  @ViewBuilder
  private func presentation(
    description: String?, category: String?, on page: BrewMDMManagedCatalogueModel.Page
  ) -> some View {
    if let description {
      Text(description)
    }
    if let category {
      if page.category == nil {
        Button(category) { browse(category: category) }
          .buttonStyle(.link)
          .help("Show only \(category)")
      } else {
        Text(category).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func installLabel(_ install: BrewMDMManagedInstall?) -> some View {
    if let label = BrewMDMCatalogueRowText.installLabel(install) {
      Text(label)
    }
  }

  @ViewBuilder
  private func stateDetail(at time: String, reason: String?) -> some View {
    Text("State reported at \(time)")
      .font(.caption)
      .foregroundStyle(.secondary)
    if let reason {
      Text(reason).foregroundStyle(.secondary)
    }
  }

  private var canRefresh: Bool {
    switch model.presentation {
    case .ready, .failed:
      true
    case .idle, .loading:
      false
    }
  }

  private func startSearch() {
    browse(category: nil)
  }

  private func startRefresh() {
    startLookup { [model] in await model.refresh() }
  }

  private func browse(category: String?) {
    let text = search
    startLookup { [model] in await model.browse(text, category: category) }
  }

  // The page decoder has already checked the icon is a canonical, bounded PNG.
  @ViewBuilder
  private func icon(_ iconPng: String?) -> some View {
    if let image = iconPng.flatMap({ Data(base64Encoded: $0) }).flatMap(NSImage.init(data:)) {
      Image(nsImage: image)
        .resizable()
        .interpolation(.high)
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }
  }

  private func startLookup(_ read: @escaping @MainActor () async -> Void) {
    model.cancelConfirmation()
    lookup?.cancel()
    lookup = Task { await read() }
  }

  private func discardPage() {
    model.cancelConfirmation()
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
