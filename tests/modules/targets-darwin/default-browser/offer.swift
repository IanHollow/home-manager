enum TestError: Error {
  case declined
}

@main
struct OfferTests {
  @MainActor
  static func main() async throws {
    try await testRequests()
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
