import AppKit
import Darwin
import Foundation
import Security
import SystemConfiguration

private struct Request: Codable {
    let source: String?
    let destination: String
}

private struct BrowserError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private struct Browser: Equatable {
    let url: URL
    let identifier: String
    let version: String
    let executable: URL
    let schemes: Set<String>

    init(_ url: URL) throws {
        self.url = canonical(url)
        let contents = self.url.appendingPathComponent("Contents")
        let data = try Data(contentsOf: contents.appendingPathComponent("Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(
            from: data, format: nil
        ) as? [String: Any],
            plist["CFBundlePackageType"] as? String == "APPL",
            let identifier = plist["CFBundleIdentifier"] as? String, !identifier.isEmpty,
            let version = plist["CFBundleVersion"] as? String, !version.isEmpty,
            let executableName = plist["CFBundleExecutable"] as? String,
            !executableName.isEmpty, !executableName.contains("/")
        else {
            throw BrowserError("Invalid app bundle at \(self.url.path)")
        }

        executable = contents.appendingPathComponent("MacOS").appendingPathComponent(executableName)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw BrowserError("App executable unavailable at \(executable.path)")
        }
        self.identifier = identifier
        self.version = version
        let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] ?? []
        schemes = Set(urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() } })
    }

    func codeIdentity(verify: Bool) throws -> Data {
        var code: SecStaticCode?
        let defaultFlags = SecCSFlags()
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, defaultFlags, &code)
        guard createStatus == errSecSuccess, let code else {
            throw BrowserError("Cannot inspect signing identity at \(url.path): \(createStatus)")
        }
        if verify {
            let verifyFlags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
            let verifyStatus = SecStaticCodeCheckValidity(code, verifyFlags, nil)
            guard verifyStatus == errSecSuccess else {
                throw BrowserError("App signature did not verify at \(url.path): \(verifyStatus)")
            }
        }
        var result: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        let infoStatus = SecCodeCopySigningInformation(code, infoFlags, &result)
        guard infoStatus == errSecSuccess,
            let info = result as? [String: Any],
            let hash = info[kSecCodeInfoUnique as String] as? Data
        else {
            throw BrowserError("Cannot read signed code identity at \(url.path): \(infoStatus)")
        }
        return hash
    }
}

private func canonical(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
}

private func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
    let left = canonical(lhs)
    let right = canonical(rhs)
    if left.path == right.path { return true }
    var a = stat()
    var b = stat()
    return stat(left.path, &a) == 0 && stat(right.path, &b) == 0
        && a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

private func log(_ message: String) {
    FileHandle.standardError.write(Data(("home-manager-default-browser: " + message + "\n").utf8))
}

private func graphicalConsoleSession() -> Bool {
    guard getuid() != 0, getuid() == geteuid() else { return false }
    var consoleUID: uid_t = 0
    guard SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) != nil, consoleUID == getuid() else {
        return false
    }
    var attributes = SessionAttributeBits()
    return SessionGetInfo(callerSecuritySession, nil, &attributes) == errSecSuccess
        && attributes.contains(.sessionHasGraphicAccess)
        && !attributes.contains(.sessionIsRemote)
}

private func stateLock(_ state: URL) throws -> Int32 {
    var info = stat()
    guard lstat(state.path, &info) == 0, info.st_uid == getuid(),
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o077 == 0
    else {
        throw BrowserError("State directory must be private and owned by the current user")
    }

    let descriptor = open(state.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw BrowserError("Cannot open state lock") }
    if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        let busy = errno == EWOULDBLOCK
        close(descriptor)
        if busy { return -1 }
        throw BrowserError("Cannot acquire state lock")
    }
    return descriptor
}

@available(macOS 12.0, *)
@MainActor
private func apply(active: URL, state: URL, manifest: URL) async throws {
    guard graphicalConsoleSession() else { return }
    let ready = state.appendingPathComponent("ready.json")
    func isCurrent() -> Bool {
        sameFile(active, manifest) && sameFile(ready, manifest)
    }
    guard isCurrent() else { return }
    let lock = try stateLock(state)
    guard lock >= 0 else { return }
    defer { close(lock) }

    let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: manifest))
    let installed = URL(fileURLWithPath: request.destination, isDirectory: true)
    let initial = try Browser(installed)
    let workspace = NSWorkspace.shared
    let schemes = ["http", "https"]

    func handler(_ scheme: String) -> URL? {
        guard let url = URL(string: "\(scheme)://example.invalid/") else { return nil }
        return workspace.urlForApplication(toOpen: url)
    }

    func matches(_ url: URL?) -> Bool {
        url.map { sameFile($0, initial.url) } ?? false
    }

    func report() -> Bool {
        var allMatch = true
        for scheme in schemes {
            let selected = handler(scheme)
            if !matches(selected) {
                allMatch = false
                log("\(scheme) selects \(selected?.path ?? "no app"); expected \(initial.url.path)")
            }
        }
        return allMatch
    }

    guard Set(schemes).isSubset(of: initial.schemes) else {
        throw BrowserError("Selected app does not declare both HTTP and HTTPS")
    }

    // The package, when supplied, is an independent reference for the copied build.
    let expectedSignature: Data?
    if let sourcePath = request.source {
        let source = try Browser(URL(fileURLWithPath: sourcePath, isDirectory: true))
        guard initial.identifier == source.identifier, initial.version == source.version else {
            throw BrowserError("Installed browser does not match the package's identity and version")
        }
        expectedSignature = try source.codeIdentity(verify: false)
    } else {
        expectedSignature = nil
    }

    func checkTarget(verify: Bool = false) throws {
        guard isCurrent(), graphicalConsoleSession(), try Browser(installed) == initial else {
            throw BrowserError("Active declaration, session, or installed browser changed")
        }
        if let expectedSignature, try initial.codeIdentity(verify: verify) != expectedSignature {
            throw BrowserError("Installed browser does not match the package's signed build")
        }
    }

    try checkTarget()
    let selection = BrowserSelection(
        path: URL(fileURLWithPath: request.destination).standardizedFileURL.path,
        identifier: initial.identifier
    )
    let receipt = state.appendingPathComponent("offer.json")
    let previous: BrowserOfferState?
    do {
        previous = try JSONDecoder().decode(BrowserOfferState.self, from: Data(contentsOf: receipt))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        previous = nil
    }

    func record(_ outcome: BrowserOfferState.Outcome) throws {
        let entry = BrowserOfferState(selection: selection, outcome: outcome)
        try JSONEncoder().encode(entry).write(to: receipt, options: .atomic)
    }

    switch BrowserOfferState.decide(
        selection: selection,
        matches: schemes.allSatisfy { matches(handler($0)) },
        previous: previous
    ) {
    case .settled:
        if previous != BrowserOfferState(selection: selection, outcome: .settled) {
            try record(.settled)
        }
        return
    case .suppressed:
        _ = report()
        return
    case .offer:
        break
    }

    for scheme in schemes where !matches(handler(scheme)) {
        guard let url = URL(string: "\(scheme)://example.invalid/"),
            workspace.urlsForApplications(toOpen: url).contains(where: { matches($0) })
        else {
            throw BrowserError("Installed browser is not registered for \(scheme) at \(initial.url.path)")
        }
    }

    // Record an uncertain offer before submitting, so a killed worker never reoffers it.
    try checkTarget(verify: true)
    try record(.offered)
    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(300)) {
        log("Timed out awaiting macOS. Check the current choice in System Settings.")
        exit(1)
    }

    do {
        try await requestBrowserHandlers(
            matches: { matches(handler($0)) },
            set: { scheme in
                try checkTarget()
                // The SDK's imported async overload is not main-actor isolated.
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                    workspace.setDefaultApplication(at: initial.url, toOpenURLsWithScheme: scheme) { error in
                        if let error {
                            completion.resume(throwing: error)
                        } else {
                            completion.resume()
                        }
                    }
                }
                try checkTarget()
            }
        )
    } catch {
        if report() { try record(.settled) }
        if case BrowserOfferError.unexpectedHandler(let scheme) = error {
            throw BrowserError("macOS selected another handler for \(scheme)")
        }
        throw error
    }
    let matched = report()
    if matched { try record(.settled) }
    if !matched { throw BrowserError("Both routes did not converge") }
}

@main
private struct DefaultBrowser {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4 else {
            log("usage: home-manager-default-browser ACTIVE STATE MANIFEST")
            exit(2)
        }
        guard #available(macOS 12.0, *) else {
            log("macOS 12 or newer is required")
            exit(1)
        }
        do {
            try await apply(
                active: URL(fileURLWithPath: args[1]),
                state: URL(fileURLWithPath: args[2], isDirectory: true),
                manifest: URL(fileURLWithPath: args[3])
            )
        } catch {
            log(error.localizedDescription)
            exit(1)
        }
    }
}
