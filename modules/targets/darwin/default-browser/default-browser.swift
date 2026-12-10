import AppKit
import CoreServices
import CryptoKit
import Darwin
import Foundation
import Security

private struct Request: Codable {
  let source: String?
  let destination: String
}

private struct Browser {
  let url: URL
  let executable: URL
  let schemes: Set<String>
  let plistDigest: Data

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
      let architectures = Bundle(url: self.url)?.executableArchitectures
    else {
      throw BrowserError("App executable is missing or is not runnable code at \(executable.path)")
    }
    if !supportsHostArchitecture(architectures) {
      throw BrowserError("App executable is incompatible with this Mac at \(executable.path)")
    }
    plistDigest = Data(SHA256.hash(data: data))
    let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] ?? []
    schemes = Set(
      urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() } })
  }

  func buildFingerprint() throws -> Data {
    // Hash the whole executable, including every architecture of a universal binary.
    let executableData = try Data(contentsOf: executable, options: .mappedIfSafe)
    var digest = SHA256()
    digest.update(data: plistDigest)
    digest.update(data: executableData)
    return Data(digest.finalize())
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

private func supportsHostArchitecture(_ architectures: [NSNumber]) -> Bool {
  let available = Set(architectures.map { $0.int32Value })
  #if arch(arm64)
    // Intel apps may be runnable with Rosetta. Let macOS decide that case.
    return available.contains(CPU_TYPE_ARM64) || available.contains(CPU_TYPE_X86_64)
  #else
    return available.contains(CPU_TYPE_X86_64)
  #endif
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
        logBrowser("\(scheme) selects \(selected?.path ?? "no app"); expected \(target.path)")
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
    fingerprint: Data,
    state: URL,
    verifyTarget: () throws -> Void
  ) throws {
    let cached = state.appendingPathComponent("registration.json")
    let expected = BrowserRegistration(app: target, buildFingerprint: fingerprint)
    let previous: BrowserRegistration? = try readBrowserCache(cached)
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
    try JSONEncoder().encode(expected).write(to: cached, options: .atomic)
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

private func expectedIdentity(sourcePath: String?, fingerprint: Data) throws -> Data? {
  guard let sourcePath else { return nil }
  let source = try Browser(URL(fileURLWithPath: sourcePath, isDirectory: true))
  guard try source.buildFingerprint() == fingerprint else {
    throw BrowserError("Installed browser does not match the package's identity and version")
  }
  return try source.codeIdentity(verify: false)
}

@available(macOS 12.0, *)
@MainActor
func applyBrowserRequest(handoff: BrowserHandoff, activation: BrowserActivation) async throws {
  guard let session = graphicalConsoleSession() else { return }
  let state = handoff.state
  let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: activation.manifest))
  let installed = URL(fileURLWithPath: request.destination, isDirectory: true)
  let initial = try Browser(installed)
  let routes = try BrowserRoutes(browser: initial)
  let fingerprint = try initial.buildFingerprint()
  let expectedSignature = try expectedIdentity(sourcePath: request.source, fingerprint: fingerprint)

  func checkTarget(verify: Bool = false) throws {
    guard try handoff.current() == activation, graphicalConsoleSession() == session else {
      throw BrowserError("Active declaration or graphical session changed")
    }
    let current = try Browser(installed)
    guard current.url == initial.url, try current.buildFingerprint() == fingerprint else {
      throw BrowserError("Installed browser changed")
    }
    if let expectedSignature, try current.codeIdentity(verify: verify) != expectedSignature {
      throw BrowserError("Installed browser does not match the package's signed build")
    }
  }

  try checkTarget()
  try routes.prepareRegistration(fingerprint: fingerprint, state: state) {
    try checkTarget(verify: true)
  }
  if webSchemes.allSatisfy(routes.matchesScheme) { return }

  let marker = state.appendingPathComponent("pending.json")
  let pending: SecuritySessionId? = try readBrowserState(marker)
  if BrowserConsent.isUnresolved(session: session, pendingSession: pending) {
    logBrowser(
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
