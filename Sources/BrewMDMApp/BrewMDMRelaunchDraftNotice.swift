import SwiftUI

struct BrewMDMRelaunchDraftNotice: View {
  let discard: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("Update ready to finish", systemImage: "arrow.clockwise.circle")
        .font(.headline)
      Text("BrewMDM will restart once you submit or clear your request draft and clear any search text.")
        .fixedSize(horizontal: false, vertical: true)
      Button("Discard draft and searches", role: .destructive) { discard() }
    }
    .accessibilityElement(children: .contain)
  }
}
