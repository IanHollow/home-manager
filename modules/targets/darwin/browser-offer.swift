import Foundation

let webSchemes = ["http", "https"]

struct BrowserRegistration: Codable, Equatable {
  let app: URL
  let codeIdentity: Data

  static func needsRefresh(
    expected: BrowserRegistration?, previous: BrowserRegistration?, missingHandler: Bool
  ) -> Bool {
    missingHandler || (expected != nil && expected != previous)
  }
}

enum BrowserConsent {
  static func isUnresolved(session: UInt32, pendingSession: UInt32?) -> Bool {
    pendingSession == session
  }
}

func readBrowserState<Value: Decodable>(_ marker: URL) throws -> Value? {
  do {
    return try JSONDecoder().decode(Value.self, from: Data(contentsOf: marker))
  } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
    return nil
  }
}

enum BrowserOfferError: Error {
  case unexpectedHandler(String)
}

// Re-read each scheme before requesting it. macOS may update HTTPS when
// changing HTTP, and a declined HTTP request must never trigger another offer.
@MainActor
func requestBrowserHandlers(
  matches: (String) -> Bool,
  set: (String) async throws -> Void
) async throws {
  for scheme in webSchemes where !matches(scheme) {
    try await set(scheme)
    guard matches(scheme) else {
      throw BrowserOfferError.unexpectedHandler(scheme)
    }
  }
}
