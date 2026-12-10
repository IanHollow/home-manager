import Darwin
import Foundation
import Security
import SystemConfiguration

struct BrowserError: LocalizedError {
  let message: String

  init(_ message: String) {
    self.message = message
  }

  var errorDescription: String? { message }
}

func canonical(_ url: URL) -> URL {
  url.standardizedFileURL.resolvingSymlinksInPath()
}

func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
  let left = canonical(lhs)
  let right = canonical(rhs)
  if left.path == right.path { return true }
  var leftInfo = stat()
  var rightInfo = stat()
  return stat(left.path, &leftInfo) == 0 && stat(right.path, &rightInfo) == 0
    && leftInfo.st_dev == rightInfo.st_dev && leftInfo.st_ino == rightInfo.st_ino
}

func logBrowser(_ message: String) {
  FileHandle.standardError.write(Data(("home-manager-default-browser: " + message + "\n").utf8))
}

private func ownsConsole() -> Bool {
  guard getuid() != 0, getuid() == geteuid() else { return false }
  var consoleUID: uid_t = 0
  return SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) != nil && consoleUID == getuid()
}

func graphicalConsoleSession() -> SecuritySessionId? {
  guard ownsConsole() else { return nil }
  var session: SecuritySessionId = 0
  var attributes = SessionAttributeBits()
  guard SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess,
    attributes.contains(.sessionHasGraphicAccess), !attributes.contains(.sessionIsRemote)
  else { return nil }
  return session
}

private func stateLock(_ state: URL, name: String, wait: Bool = false) throws -> Int32 {
  var info = stat()
  guard lstat(state.path, &info) == 0, info.st_uid == getuid(),
    info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o077 == 0
  else {
    throw BrowserError("State directory must be private and owned by the current user")
  }

  let descriptor = open(
    state.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
  guard descriptor >= 0 else { throw BrowserError("Cannot open state lock") }
  if flock(descriptor, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
    let busy = !wait && errno == EWOULDBLOCK
    close(descriptor)
    if busy { return -1 }
    throw BrowserError("Cannot acquire state lock")
  }
  return descriptor
}

struct BrowserHandoff {
  let active: URL
  let state: URL

  private var ready: URL { state.appendingPathComponent("activation.json") }
  private var handled: URL { state.appendingPathComponent("handled.json") }

  func current() throws -> BrowserActivation? {
    guard let activation: BrowserActivation = try readBrowserState(ready),
      sameFile(active, activation.manifest)
    else { return nil }
    return activation
  }

  func dispatch(app: String, manifest: URL) throws {
    guard ownsConsole() else {
      logBrowser("No active desktop for this user. The next graphical switch will check again.")
      return
    }
    guard try publish(manifest) else { return }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    let logFile = state.appendingPathComponent("browser.log").path
    process.arguments =
      ["-g", "-n", "--stderr", logFile] + [app, "--args", active.path, state.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw BrowserError("Could not open the default browser helper in the graphical session")
    }
  }

  private func publish(_ manifest: URL) throws -> Bool {
    // Serialize the readiness check and replacement without taking the consent lock.
    let publisher = try stateLock(state, name: "publish.lock", wait: true)
    defer { close(publisher) }
    guard sameFile(active, manifest) else { return false }
    let activation = BrowserActivation(manifest: manifest, token: UUID())
    try JSONEncoder().encode(activation).write(to: ready, options: .atomic)
    return true
  }

  @available(macOS 12.0, *)
  @MainActor
  func processLatest() async throws {
    guard graphicalConsoleSession() != nil else { return }
    let worker = try acquireWorker()
    guard worker >= 0 else { return }
    defer { close(worker) }

    guard let activation = try current() else { return }
    let previous: UUID? = try readBrowserCache(handled)
    guard activation.needsHandling(after: previous) else { return }
    try JSONEncoder().encode(activation.token).write(to: handled, options: .atomic)
    try await applyBrowserRequest(handoff: self, activation: activation)
  }

  private func acquireWorker() throws -> Int32 {
    let worker = try stateLock(state, name: "lock")
    if worker >= 0 { return worker }

    // At most one helper waits while the current helper receives AppKit's reply.
    let waiter = try stateLock(state, name: "waiter.lock")
    guard waiter >= 0 else { return -1 }
    defer { close(waiter) }
    logBrowser("A browser check is running. The latest switch will be checked when it finishes.")
    return try stateLock(state, name: "lock", wait: true)
  }
}

@main
private struct DefaultBrowser {
  @MainActor
  static func main() async {
    let args = CommandLine.arguments
    do {
      if args.count == 6, args[1] == "--dispatch" {
        let handoff = BrowserHandoff(
          active: URL(fileURLWithPath: args[3]), state: URL(fileURLWithPath: args[4]))
        try handoff.dispatch(app: args[2], manifest: URL(fileURLWithPath: args[5]))
      } else if args.count == 3 {
        guard #available(macOS 12.0, *) else {
          throw BrowserError("macOS 12 or newer is required")
        }
        let handoff = BrowserHandoff(
          active: URL(fileURLWithPath: args[1]), state: URL(fileURLWithPath: args[2]))
        try await handoff.processLatest()
      } else {
        logBrowser("usage: home-manager-default-browser ACTIVE STATE")
        exit(2)
      }
    } catch {
      logBrowser(error.localizedDescription)
      exit(1)
    }
  }
}
