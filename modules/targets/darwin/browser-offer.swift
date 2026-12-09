struct BrowserSelection: Codable, Equatable {
    let path: String
    let identifier: String
}

struct BrowserOfferState: Codable, Equatable {
    enum Outcome: String, Codable {
        case settled
        case offered
    }

    enum Decision: Equatable {
        case settled
        case suppressed
        case offer
    }

    let selection: BrowserSelection
    let outcome: Outcome

    static func decide(
        selection: BrowserSelection,
        matches: Bool,
        previous: BrowserOfferState?
    ) -> Decision {
        if matches { return .settled }
        if previous == BrowserOfferState(selection: selection, outcome: .offered) {
            return .suppressed
        }
        return .offer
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
    for scheme in ["http", "https"] where !matches(scheme) {
        try await set(scheme)
        guard matches(scheme) else {
            throw BrowserOfferError.unexpectedHandler(scheme)
        }
    }
}
