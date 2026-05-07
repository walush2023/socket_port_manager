import Foundation

/// One entry under `.claude/launch.json` → `configurations[]`.
/// Schema mirrors Claude Code Desktop's preview launch config.
struct LaunchConfig: Codable, Hashable, Identifiable {
    var name: String
    var runtimeExecutable: String?
    var runtimeArgs: [String]?
    var program: String?
    var args: [String]?
    var port: Int?
    var cwd: String?
    var env: [String: String]?
    var autoPort: Bool?

    var id: String { name }
}

/// Top-level `.claude/launch.json`.
struct LaunchFile: Codable {
    var version: String?
    var autoVerify: Bool?
    var configurations: [LaunchConfig]
}

struct Project: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var directory: String
    /// Used when the project has no launch.json (manual command).
    var fallbackCommand: String = ""
    /// Which named config the user picked. Only the *name* is persisted — the actual
    /// configuration is read live from `.claude/launch.json` on every Start and on UI refresh.
    var selectedConfigName: String?
    /// User-supplied port override. When set, takes precedence over launch.json port / autoPort
    /// and is injected as the PORT env var at start time.
    var portOverride: Int?
    /// Open http://localhost:<port> in the default browser the first time a port is detected
    /// after Start. Defaults to true.
    var autoOpenInBrowser: Bool = true
    /// Persisted "user wants this running" intent. Set true when user clicks Start, cleared
    /// only when user explicitly Stops. Used to auto-resume running servers on next launch.
    var shouldBeRunning: Bool = false
    /// A second freeform shell command (e.g. tests, watcher, lint, db). Persisted per project.
    /// Run via its own ProcessRunner with its own log buffer; independent of the main launch.
    var customCommand: String = ""

    // Codable: only the fields above are encoded. Older snapshots that contain extra keys
    // (e.g. "configurations" / "hasLaunchJSON" from previous versions) decode fine —
    // unknown keys are silently ignored.
    enum CodingKeys: String, CodingKey {
        case id, name, directory, fallbackCommand, selectedConfigName,
             portOverride, autoOpenInBrowser, shouldBeRunning, customCommand
    }
}

// MARK: - Virtual devices (iOS Simulator / Android emulator)

enum DeviceKind: String, Codable, Hashable {
    case ios = "iOS"
    case android = "Android"
}

enum DeviceState: String, Codable, Hashable {
    case booted        // running
    case shutdown      // stopped
    case unknown
}

struct VirtualDevice: Identifiable, Hashable {
    /// iOS = UDID; Android = AVD name.
    let id: String
    let kind: DeviceKind
    let name: String
    /// "iOS 17.0" / "Android API 34" / etc.
    let runtime: String
    var state: DeviceState
    /// adb serial for a running Android emulator (e.g. "emulator-5554"). nil otherwise.
    var androidSerial: String?
}

struct ListeningPort: Identifiable, Hashable {
    var id: String { "\(pid)-\(port)-\(address)" }
    let pid: Int32
    let command: String
    let port: Int
    let address: String
    let proto: String
}

enum RunState: Equatable {
    case stopped
    case running(pid: Int32)
    case exited(code: Int32)
}

/// Fully-resolved launch ready to hand to ProcessRunner.
struct ResolvedLaunch {
    var cwd: String
    var argv: [String]
    var env: [String: String]
    var assignedPort: Int?      // for UI display when autoPort or explicit port present
    var displayCommand: String  // shell-style preview, for log header
}
