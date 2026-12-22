import BrewMDMProtocol
import Foundation
import PDFKit
import SwiftUI
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMPendingNativeUpdatesPresentationTests {
  @Test("the Overview section draws the mounted title, target and persisted UTC deadline")
  func rendersMountedPacket() throws {
    let packet = try PendingNativeUpdatesProtocolV1.decodeResponse(Self.mountedBytes())
    let text = try Self.renderedText(packet)
    #expect(text.contains("target version: 1.2.3"))
    #expect(text.contains("deadline:"))
    #expect(text.filter(\.isNumber).contains("20261217055412"))
    #expect(text.contains("utc"))
    #expect(text.contains("observed running"))
    for action in [
      "install", "update now", "open app", "quit app", "acknowledge", "dismiss", "refresh",
    ] {
      #expect(!text.contains(action), "The pending updates section must not offer \(action)")
    }
    try #require(text.contains("example tool"), "The mounted managed title must be drawn")
  }

  @Test("the read-only section distinguishes closed, stale, unknown, incomplete and unavailable")
  func rendersProcessAndAvailabilityControls() throws {
    let mounted = try #require(String(data: Self.mountedBytes(), encoding: .utf8))
    let originalProcess =
      #""result":"observed","observedAt":"2026-12-15T05:54:12Z","runningState":"running""#
    try #require(mounted.contains(originalProcess))
    let samples = [
      (
        #""result":"observed","observedAt":"2026-12-15T05:54:12Z","runningState":"not-running""#,
        "observed closed"
      ),
      (#""result":"stale","observedAt":"2026-12-15T05:54:12Z""#, "old process observation"),
      (#""result":"unknown""#, "process state unknown"),
    ]
    for (process, label) in samples {
      let variant = mounted.replacingOccurrences(of: originalProcess, with: process)
      let packet = try PendingNativeUpdatesProtocolV1.decodeResponse(Data(variant.utf8))
      let text = try Self.renderedText(packet)
      #expect(text.contains(label))
      #expect(!text.contains("observed running"))
      if process == #""result":"unknown""# {
        // The server suppresses samples from obsolete assignments entirely.
        #expect(!text.filter(\.isNumber).contains("20261215"))
      }
    }
    for state in ["incomplete", "known"] {
      let empty =
        #"{"schemaId":"brewmdm.pending-native-updates/v1","state":"\#(state)","updates":[]}"#
      let packet = try PendingNativeUpdatesProtocolV1.decodeResponse(Data(empty.utf8))
      let text = try Self.renderedText(packet)
      #expect(text.contains("could not establish all") == (state == "incomplete"))
      #expect(text.contains("updates were reported") == (state == "known"))
      #expect(!text.contains("example tool"))
    }
    let unavailable = try Self.renderedText(nil)
    #expect(unavailable.contains("unavailable"))
    #expect(!unavailable.contains("were reported"))
    #expect(!unavailable.contains("example tool"))
  }

  private static func mountedBytes() throws -> Data {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent()
    return try Data(
      contentsOf: tests.appendingPathComponent("Fixtures/PendingNativeUpdates/pending-v1.json"))
  }

  /// The text SwiftUI draws, read back from a PDF of the section. This stays exact on every Mac.
  /// Recognising it from pixels does not: Vision's accurate model does not run on GitHub's
  /// virtual xcode-27 Mac, and its fast model misreads letters and digits.
  private static func renderedText(_ packet: PendingNativeUpdatesResponseV1?) throws -> String {
    let renderer = ImageRenderer(
      content: BrewMDMPendingNativeUpdatesSection(packet: packet)
        .groupBoxStyle(DrawnGroupBoxStyle())
        .font(.title3)
        .padding(20)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 720)
        .environment(\.colorScheme, .light))
    let output = NSMutableData()
    renderer.render { size, draw in
      var page = CGRect(origin: .zero, size: size)
      guard page.width > 0, page.height > 0, let consumer = CGDataConsumer(data: output as CFMutableData),
        let context = CGContext(consumer: consumer, mediaBox: &page, nil)
      else { return }
      context.beginPDFPage(nil)
      draw(context)
      context.endPDFPage()
      context.closePDF()
    }
    let document = try #require(
      PDFDocument(data: output as Data), "SwiftUI did not draw the section into a PDF")
    let text = try #require(document.string, "The drawn section carries no text")
    try #require(!text.isEmpty, "The drawn section carries no text")
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }
}

/// ImageRenderer leaves out views that AppKit draws. Lay out the label and content in SwiftUI alone,
/// so that no system box can hide the text under test.
private struct DrawnGroupBoxStyle: GroupBoxStyle {
  func makeBody(configuration: Configuration) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      configuration.label
      configuration.content
    }
  }
}
