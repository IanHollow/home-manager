enum TestError: Error {
    case declined
}

@main
struct OfferTests {
    @MainActor
    static func main() async throws {
        let browser = BrowserSelection(path: "/Applications/Test.app", identifier: "org.example.test")
        let another = BrowserSelection(path: "/Applications/Other.app", identifier: "org.example.other")
        let offered = BrowserOfferState(selection: browser, outcome: .offered)
        let settled = BrowserOfferState(selection: browser, outcome: .settled)
        precondition(BrowserOfferState.decide(selection: browser, matches: false, previous: nil) == .offer)
        precondition(BrowserOfferState.decide(selection: browser, matches: true, previous: nil) == .settled)
        // Decline, dismissal and interruption all leave one offer outstanding.
        precondition(BrowserOfferState.decide(selection: browser, matches: false, previous: offered) == .suppressed)
        precondition(BrowserOfferState.decide(selection: browser, matches: true, previous: offered) == .settled)
        // Once both routes match again, a subsequent drift can be offered once.
        precondition(BrowserOfferState.decide(selection: browser, matches: false, previous: settled) == .offer)
        precondition(BrowserOfferState.decide(selection: another, matches: false, previous: offered) == .offer)
        var selected: Set<String> = ["http", "https"]
        var requests: [String] = []

        func run(_ update: (String) throws -> Void) async throws {
            requests = []
            try await requestBrowserHandlers(matches: { selected.contains($0) }, set: { scheme in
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
