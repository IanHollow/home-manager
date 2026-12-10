import AppKit
import CoreServices
import Foundation

@main
struct BrowserRegistrationSmoke {
  @MainActor
  static func main() {
    let app = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
    guard let probe = URL(string: "\(CommandLine.arguments[2])://example.invalid/") else {
      fatalError("Invalid test URL")
    }
    let status = LSRegisterURL(app as CFURL, true)
    precondition(status == 0, "LSRegisterURL returned \(status)")
    let candidates = NSWorkspace.shared.urlsForApplications(toOpen: probe)
    precondition(candidates.contains { $0.resolvingSymlinksInPath().path == app.path })
    print("Launch Services discovered the expected bundle for \(probe.scheme ?? "unknown")")
  }
}
