import AppKit
import CoreServices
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
    guard
      let plist = try PropertyListSerialization.propertyList(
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
    let executableFile = canonical(executable)
    guard try executableFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
      FileManager.default.isExecutableFile(atPath: executableFile.path),
      Bundle(url: self.url)?.executableArchitectures?.isEmpty == false
    else {
      throw BrowserError("App executable is missing or is not runnable code at \(executable.path)")
    }
    self.identifier = identifier
    self.version = version
    let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] ?? []
    schemes = Set(
      urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() } })
  }

  func codeIdentity(verify: Bool) throws -> Data {
    var code: SecStaticCode?
    let defaultFlags = SecCSFlags()
    let createStatus = SecStaticCodeCreateWithPath(url as CFURL, defaultFlags, &code)
    guard createStatus == errSecSuccess, let code else {
      throw BrowserError("Cannot inspect signing identity at \(url.path): \(createStatus)")
    }
    if verify {
      let verifyFlags = SecCSFlags(
        rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
      )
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
  var leftInfo = stat()
  var rightInfo = stat()
  return stat(left.path, &leftInfo) == 0 && stat(right.path, &rightInfo) == 0
    && leftInfo.st_dev == rightInfo.st_dev && leftInfo.st_ino == rightInfo.st_ino
}

private func log(_ message: String) {
  FileHandle.standardError.write(Data(("home-manager-default-browser: " + message + "\n").utf8))
}

private func ownsConsole() -> Bool {
  guard getuid() != 0, getuid() == geteuid() else { return false }
  var consoleUID: uid_t = 0
  return SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) != nil && consoleUID == getuid()
}

private func graphicalConsoleSession() -> SecuritySessionId? {
  guard ownsConsole() else { return nil }
  var session: SecuritySessionId = 0
  var attributes = SessionAttributeBits()
  guard SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess,
    attributes.contains(.sessionHasGraphicAccess), !attributes.contains(.sessionIsRemote)
  else { return nil }
  return session
}

private func stateLock(_ state: URL) throws -> Int32 {
  var info = stat()
  guard lstat(state.path, &info) == 0, info.st_uid == getuid(),
    info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o077 == 0
  else {
    throw BrowserError("State directory must be private and owned by the current user")
  }

  let descriptor = open(
    state.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
  guard descriptor >= 0 else { throw BrowserError("Cannot open state lock") }
  if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
    let busy = errno == EWOULDBLOCK
    close(descriptor)
    if busy { return -1 }
    throw BrowserError("Cannot acquire state lock")
  }
  return descriptor
}

@MainActor
private struct BrowserRoutes {
  let target: URL
  private let workspace = NSWorkspace.shared

  init(browser: Browser) throws {
    guard Set(webSchemes).isSubset(of: browser.schemes) else {
      throw BrowserError("Selected app does not declare both HTTP and HTTPS")
    }
    target = browser.url
  }

  private func handler(_ scheme: String) -> URL? {
    guard let url = URL(string: "\(scheme)://example.invalid/") else { return nil }
    return workspace.urlForApplication(toOpen: url)
  }

  private func matches(_ url: URL?) -> Bool {
    url.map { sameFile($0, target) } ?? false
  }

  func matchesScheme(_ scheme: String) -> Bool {
    matches(handler(scheme))
  }

  func report() -> Bool {
    var allMatch = true
    for scheme in webSchemes {
      let selected = handler(scheme)
      if !matches(selected) {
        allMatch = false
        log("\(scheme) selects \(selected?.path ?? "no app"); expected \(target.path)")
      }
    }
    return allMatch
  }

  private func missingRegistration() -> String? {
    webSchemes.first { scheme in
      guard let url = URL(string: "\(scheme)://example.invalid/") else { return true }
      return !workspace.urlsForApplications(toOpen: url).contains(where: { matches($0) })
    }
  }

  func prepareRegistration(
    expectedSignature: Data?,
    state: URL,
    verifyTarget: () throws -> Void
  ) throws {
    let cached = state.appendingPathComponent("registration.json")
    let expected = expectedSignature.map { BrowserRegistration(app: target, codeIdentity: $0) }
    let previous: BrowserRegistration? = try readBrowserState(cached)
    guard
      BrowserRegistration.needsRefresh(
        expected: expected, previous: previous, missingHandler: missingRegistration() != nil
      )
    else { return }

    // The stock installers materialize the bundle. Refresh only the selected
    // app if discovery lagged or the managed build changed.
    try verifyTarget()
    let status = LSRegisterURL(target as CFURL, true)
    guard status == 0 else {
      throw BrowserError(
        "Could not refresh Launch Services registration at \(target.path): \(status)")
    }
    if let scheme = missingRegistration() {
      throw BrowserError("Installed browser is not registered for \(scheme) at \(target.path)")
    }
    if let expected {
      try JSONEncoder().encode(expected).write(to: cached, options: .atomic)
    }
  }

  @available(macOS 12.0, *)
  func request(_ scheme: String, marker: URL, session: SecuritySessionId) async throws {
    // A completion, even a refusal, permits a fresh check on the next activation.
    try JSONEncoder().encode(session).write(to: marker, options: .atomic)
    do {
      try await requestConsent(scheme)
    } catch {
      try FileManager.default.removeItem(at: marker)
      throw error
    }
    try FileManager.default.removeItem(at: marker)
  }

  @available(macOS 12.0, *)
  private func requestConsent(_ scheme: String) async throws {
    // The SDK's imported async overload is not main-actor isolated.
    try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
      workspace.setDefaultApplication(at: target, toOpenURLsWithScheme: scheme) { error in
        if let error {
          completion.resume(throwing: error)
        } else {
          completion.resume()
        }
      }
    }
  }
}

private func expectedIdentity(sourcePath: String?, installed: Browser) throws -> Data? {
  guard let sourcePath else { return nil }
  let source = try Browser(URL(fileURLWithPath: sourcePath, isDirectory: true))
  guard installed.identifier == source.identifier, installed.version == source.version else {
    throw BrowserError("Installed browser does not match the package's identity and version")
  }
  return try source.codeIdentity(verify: false)
}

private func dispatch(app: String, active: String, state: String, manifest: String) throws {
  guard ownsConsole() else {
    log("No active desktop for this user. The next graphical switch will check again.")
    return
  }
  let stateURL = URL(fileURLWithPath: state, isDirectory: true)
  let lock = try stateLock(stateURL)
  guard lock >= 0 else {
    log("A default browser request is still waiting for macOS. Check the confirmation dialog.")
    return
  }
  close(lock)

  if let session = graphicalConsoleSession() {
    let pending: SecuritySessionId? = try readBrowserState(
      stateURL.appendingPathComponent("pending.json"))
    if BrowserConsent.isUnresolved(session: session, pendingSession: pending) {
      log("An earlier request exited without recording its result. Checking the current handlers.")
    }
  }

  let launcher = Process()
  launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
  // open waits for launch submission, without waiting for AppKit consent.
  let output = stateURL.appendingPathComponent("browser.log").path
  launcher.arguments = ["-g", "-n", "--stderr", output] + [app, "--args", active, state, manifest]
  try launcher.run()
  launcher.waitUntilExit()
  guard launcher.terminationStatus == 0 else {
    throw BrowserError("Could not open the default browser helper in the graphical session")
  }
}

@available(macOS 12.0, *)
@MainActor
private func apply(active: URL, state: URL, manifest: URL) async throws {
  guard let session = graphicalConsoleSession() else { return }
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
  let routes = try BrowserRoutes(browser: initial)
  let expectedSignature = try expectedIdentity(sourcePath: request.source, installed: initial)

  func checkTarget(verify: Bool = false) throws {
    guard isCurrent(), graphicalConsoleSession() == session, try Browser(installed) == initial
    else {
      throw BrowserError("Active declaration, session, or installed browser changed")
    }
    if let expectedSignature, try initial.codeIdentity(verify: verify) != expectedSignature {
      throw BrowserError("Installed browser does not match the package's signed build")
    }
  }

  try checkTarget()
  try routes.prepareRegistration(expectedSignature: expectedSignature, state: state) {
    try checkTarget(verify: true)
  }
  if webSchemes.allSatisfy(routes.matchesScheme) { return }

  let marker = state.appendingPathComponent("pending.json")
  let pending: SecuritySessionId? = try readBrowserState(marker)
  if BrowserConsent.isUnresolved(session: session, pendingSession: pending) {
    log(
      "An earlier request did not complete. Resolve the macOS dialog or sign out before retrying.")
    return
  }

  try await submitOffer(routes: routes, marker: marker, session: session, checkTarget: checkTarget)
}

@available(macOS 12.0, *)
@MainActor
private func submitOffer(
  routes: BrowserRoutes,
  marker: URL,
  session: SecuritySessionId,
  checkTarget: (Bool) throws -> Void
) async throws {
  try checkTarget(true)
  do {
    try await requestBrowserHandlers(
      matches: routes.matchesScheme,
      set: { scheme in
        try checkTarget(false)
        try await routes.request(scheme, marker: marker, session: session)
        try checkTarget(false)
      }
    )
  } catch {
    _ = routes.report()
    if case BrowserOfferError.unexpectedHandler(let scheme) = error {
      throw BrowserError("macOS selected another handler for \(scheme)")
    }
    throw error
  }
  guard routes.report() else { throw BrowserError("Both routes did not converge") }
}

@main
private struct DefaultBrowser {
  @MainActor
  static func main() async {
    let args = CommandLine.arguments
    if args.count == 6, args[1] == "--dispatch" {
      do {
        try dispatch(app: args[2], active: args[3], state: args[4], manifest: args[5])
        return
      } catch {
        log(error.localizedDescription)
        exit(1)
      }
    }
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
