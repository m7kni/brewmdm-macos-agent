import BrewMDMProtocol
import Foundation
import SwiftUI
import Testing
import Vision

@testable import BrewMDMApp

@MainActor
struct BrewMDMPendingNativeUpdatesPresentationTests {
  @Test("the Overview section draws the mounted title, target and persisted UTC deadline")
  func rendersMountedPacket() throws {
    let packet = try PendingNativeUpdatesProtocolV1.decodeResponse(Self.mountedBytes())
    let text = try Self.renderedText(packet)
    try #require(text.contains("example tool"), "The mounted managed title must be drawn")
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

  private static func renderedText(_ packet: PendingNativeUpdatesResponseV1?) throws -> String {
    // Render the actual SwiftUI section offscreen. No window, focus, notifications or user data.
    let renderer = ImageRenderer(
      content: BrewMDMPendingNativeUpdatesSection(packet: packet)
        .font(.title3)
        .padding(20)
        .frame(width: 720)
        .background(.white)
        .environment(\.colorScheme, .light))
    renderer.scale = 3
    let image = try #require(renderer.cgImage)
    let recognition = VNRecognizeTextRequest()
    recognition.recognitionLanguages = ["en-US"]
    recognition.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image).perform([recognition])
    return (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }
      .joined(separator: " ").lowercased()
  }
}
