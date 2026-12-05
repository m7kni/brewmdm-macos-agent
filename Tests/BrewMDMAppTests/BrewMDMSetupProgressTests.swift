import AppKit
import BrewMDMXPC
import Foundation
import SwiftUI
import Testing

@testable import BrewMDMApp

@Suite("Companion setup progress")
struct BrewMDMSetupProgressTests {
  @Test("Renders the server's current steps and drops them on disconnect or a new enrolment")
  @MainActor
  func rendersCurrentSetup() async throws {
    let client = SetupStatusFixture()
    let model = BrewMDMStatusViewModel(client: client, installedAgentVersion: { nil })
    await client.setProgress(try BrewMDMSetupProgress.decodeServerResponse(Data(Self.progress.utf8)))
    await model.refresh()
    await model.refreshSetupProgress(for: model.setupProgressReadID)

    let rows = try #require(model.setupProgress).tasks.map(BrewMDMSetupProgressRow.init)
    #expect(rows.map(\.status) == ["Done", "No contact", "Failed", "Waiting"])
    #expect(rows.last?.software == "Example Editor")
    #expect(rows.last?.expectedVersion == "2.0")
    #expect(rows.last?.nextStep == "Ask your administrator to request inventory from this Mac.")
    #expect(rows.last?.evidencedAt == Date(timeIntervalSince1970: 1_767_225_600.125))
    #expect(rows[1].evidencedAt == nil)
    #expect(rows[1].nextStep != rows[2].nextStep)
    let loadedHeight = height(for: model.setupProgress)
    #expect(rows.last?.observedVersion == nil)

    let observed = Self.progress
      .replacingOccurrences(of: #""state":"waiting""#, with: #""state":"done""#)
      .replacingOccurrences(of: "software-awaiting-inventory", with: "software-observed")
      .replacingOccurrences(of: #""nextStep":"request-inventory""#, with: #""nextStep":"none""#)
      .replacingOccurrences(of: #""observedVersion":null,"required":1,"observed":0"#,
                            with: #""observedVersion":"2.0","required":1,"observed":1"#)
    await client.setProgress(try BrewMDMSetupProgress.decodeServerResponse(Data(observed.utf8)))
    let oldReadID = model.setupProgressReadID
    await model.refresh()
    await model.refreshSetupProgress(for: model.setupProgressReadID)
    let software = try #require(model.setupProgress?.tasks.last)
    let installed = BrewMDMSetupProgressRow(software)
    #expect(installed.status == "Done")
    #expect(installed.observedVersion == "2.0")

    await client.setConnected(false)
    await model.refresh()
    #expect(model.setupProgress == nil)
    #expect(height(for: model.setupProgress) < loadedHeight)

    // The server's next response represents the current generation, not a merge with old rows.
    let next = Self.progress
      .replacingOccurrences(of: "10000000-0000-4000-8000-000000000002", with: "10000000-0000-4000-8000-000000000003")
      .replacingOccurrences(of: "\"no-contact\"", with: "\"not-required\"")
      .replacingOccurrences(of: "\"check-agent\"", with: "\"none\"")
      .replacingOccurrences(of: "\"failed\"", with: "\"expired\"")
      .replacingOccurrences(of: "\"waiting\"", with: "\"unknown\"")
    await client.setProgress(try BrewMDMSetupProgress.decodeServerResponse(Data(next.utf8)))
    await client.setConnected(true)
    await model.refresh()
    await model.refreshSetupProgress(for: model.setupProgressReadID)
    #expect(model.setupProgress?.tasks.map { BrewMDMSetupProgressRow($0).status }
      == ["Done", "Not required", "Expired", "Unknown"])

    await client.setProgress(try BrewMDMSetupProgress.decodeServerResponse(Data(observed.utf8)))
    await model.refreshSetupProgress(for: oldReadID)
    #expect(model.setupProgress?.tasks.last?.state == .unknown)

    await client.setProgress(nil)
    await model.refresh()
    await model.refreshSetupProgress(for: model.setupProgressReadID)
    #expect(model.status == .enrolled)
    #expect(model.setupProgress == nil)
  }

  @Test(
    "An in-flight setup read survives a status poll but not a disconnect",
    .timeLimit(.minutes(1)), arguments: [false, true]
  )
  @MainActor
  func slowSetupRead(disconnects: Bool) async throws {
    let progress = try BrewMDMSetupProgress.decodeServerResponse(Data(Self.progress.utf8))
    let started = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let client = SlowSetupStatusFixture(
      progress: progress, started: started.continuation, release: release.stream
    )
    let model = BrewMDMStatusViewModel(client: client, installedAgentVersion: { nil })
    await model.refresh()
    let readID = model.setupProgressReadID
    let read = Task { await model.refreshSetupProgress(for: readID) }
    var starts = started.stream.makeAsyncIterator()
    _ = await starts.next()

    if disconnects {
      await client.disconnect()
      await model.refresh()
      await client.reconnect()
    }
    await model.refresh()
    #expect(model.status == .enrolled)
    if !disconnects {
      // A different ID would also cancel the actual SwiftUI task on Overview.
      #expect(model.setupProgressReadID == readID)
    }

    release.continuation.finish()
    await read.value
    #expect(model.setupProgress == (disconnects ? nil : progress))
    await model.refresh()
    #expect(model.setupProgressReadID != readID)
  }

  private static let progress = """
    {
      "enrolmentId": "10000000-0000-4000-8000-000000000001",
      "generation": "10000000-0000-4000-8000-000000000002",
      "generationStartedAt": "2026-01-01T00:00:00Z",
      "readAt": "2026-01-01T00:00:01Z",
      "lastContactAt": "2026-01-01T00:00:00Z",
      "agentLastContactAt": null,
      "agentRequired": true,
      "tasks": [
        {"task":"enrolment","state":"done","reason":"enrolled","nextStep":"none",
         "evidencedAt":"2026-01-01T00:00:00Z","source":"management","software":null},
        {"task":"agent","state":"no-contact","reason":"agent-not-in-contact","nextStep":"check-agent",
         "evidencedAt":null,"source":null,"software":null},
        {"task":"policy","state":"failed","reason":"policy-refused","nextStep":"review-configuration",
         "evidencedAt":"2026-01-01T00:00:00Z","source":"management","software":null},
        {"task":"software","state":"waiting","reason":"software-awaiting-inventory","nextStep":"request-inventory",
         "evidencedAt":"2026-01-01T00:00:00.125Z","source":"catalogue",
         "software":{"name":"Example Editor","bundleIdentifier":"invalid.example.editor",
                     "expectedVersion":"2.0","observedVersion":null,"required":1,"observed":0,"truncated":false}}
      ]
    }
    """

  @MainActor
  private func height(for progress: BrewMDMSetupProgress?) -> CGFloat {
    let host = NSHostingView(rootView: BrewMDMSetupProgressView(progress: progress))
    host.layoutSubtreeIfNeeded()
    return host.fittingSize.height
  }
}

private actor SetupStatusFixture: BrewMDMDaemonStatusRequesting, BrewMDMSetupProgressRequesting {
  private var connected = true
  private var progress: BrewMDMSetupProgress?

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard connected else { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
    return .init(state: .enrolled)
  }

  func setupProgress() async throws -> BrewMDMSetupProgress? { progress }

  func setConnected(_ value: Bool) { connected = value }

  func setProgress(_ value: BrewMDMSetupProgress?) { progress = value }
}

private actor SlowSetupStatusFixture: BrewMDMDaemonStatusRequesting, BrewMDMSetupProgressRequesting {
  let progress: BrewMDMSetupProgress
  let started: AsyncStream<Void>.Continuation
  let release: AsyncStream<Void>
  private var connected = true

  init(progress: BrewMDMSetupProgress, started: AsyncStream<Void>.Continuation, release: AsyncStream<Void>) {
    self.progress = progress
    self.started = started
    self.release = release
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    guard connected else { throw BrewMDMDaemonStatusClientError.connectionUnavailable }
    return .init(state: .enrolled)
  }

  func setupProgress() async throws -> BrewMDMSetupProgress? {
    var gate = release.makeAsyncIterator()
    started.yield(())
    _ = await gate.next()
    return progress
  }

  func disconnect() { connected = false }

  func reconnect() { connected = true }
}
