import Foundation

enum TestError: Error {
  case declined
}

@main
struct OfferTests {
  @MainActor
  static func main() async throws {
    try testRecovery()
    try await testRequests()
  }

  private static func testRecovery() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let marker = root.appendingPathComponent("pending.json")
    let missing: UInt32? = try readBrowserState(marker)
    precondition(missing == nil)
    try JSONEncoder().encode(UInt32(20)).write(to: marker, options: .atomic)
    let pending: UInt32? = try readBrowserState(marker)
    precondition(BrowserConsent.isUnresolved(session: 20, pendingSession: pending))
    precondition(!BrowserConsent.isUnresolved(session: 21, pendingSession: pending))
    precondition(!BrowserConsent.isUnresolved(session: 20, pendingSession: nil))

    let firstSwitch = BrowserActivation(manifest: marker, token: UUID())
    let latestSwitch = BrowserActivation(manifest: marker, token: UUID())
    precondition(firstSwitch.needsHandling(after: nil))
    precondition(latestSwitch.needsHandling(after: firstSwitch.token))
    precondition(!latestSwitch.needsHandling(after: latestSwitch.token))

    let app = URL(fileURLWithPath: "/Applications/Browser.app")
    let first = BrowserRegistration(app: app, buildFingerprint: Data([1]))
    let updated = BrowserRegistration(app: app, buildFingerprint: Data([2]))
    precondition(
      BrowserRegistration.needsRefresh(expected: first, previous: nil, missingHandler: false))
    precondition(
      !BrowserRegistration.needsRefresh(expected: first, previous: first, missingHandler: false))
    precondition(
      BrowserRegistration.needsRefresh(expected: updated, previous: first, missingHandler: false))
    precondition(
      BrowserRegistration.needsRefresh(expected: first, previous: updated, missingHandler: false))
    precondition(
      BrowserRegistration.needsRefresh(expected: first, previous: first, missingHandler: true))

    try Data("incomplete".utf8).write(to: marker, options: .atomic)
    let malformedCache: BrowserRegistration? = try readBrowserCache(marker)
    precondition(malformedCache == nil)
    do {
      let _: UInt32? = try readBrowserState(marker)
      preconditionFailure("A malformed consent marker must prevent another offer")
    } catch is DecodingError {}
  }

  @MainActor
  private static func testRequests() async throws {
    var selected: Set<String> = ["http", "https"]
    var requests: [String] = []

    func run(_ update: (String) throws -> Void) async throws {
      requests = []
      try await requestBrowserHandlers(
        matches: { selected.contains($0) },
        set: { scheme in
          requests.append(scheme)
          try update(scheme)
        })
    }

    try await run { _ in preconditionFailure("Already configured") }
    precondition(requests.isEmpty)

    selected = ["http"]
    try await run { selected.insert($0) }
    precondition(requests == ["https"])

    selected = []
    try await run { _ in selected = ["http", "https"] }
    precondition(requests == ["http"])

    selected = []
    do {
      try await run { _ in throw TestError.declined }
      preconditionFailure("Expected refusal")
    } catch TestError.declined {
      precondition(requests == ["http"])
    }

    // A new activation rechecks both routes following a completed refusal.
    try await run { selected.insert($0) }
    precondition(requests == ["http", "https"] && selected == ["http", "https"])

    selected = []
    do {
      try await run { _ in }
      preconditionFailure("Expected unexpected handler")
    } catch BrowserOfferError.unexpectedHandler("http") {
      precondition(requests == ["http"])
    }

    do {
      try await run {
        if $0 == "https" { throw TestError.declined }
        selected.insert($0)
      }
      preconditionFailure("Expected partial success")
    } catch TestError.declined {
      precondition(requests == ["http", "https"] && selected == ["http"])
    }

    try await run { selected.insert($0) }
    precondition(requests == ["https"] && selected == ["http", "https"])
  }
}
