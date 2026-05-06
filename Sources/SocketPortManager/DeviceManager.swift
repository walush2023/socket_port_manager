import Foundation

/// Queries and toggles iOS Simulators and Android emulators on the local machine.
/// All shell-outs run on a background queue; the AppModel handles publishing to the main thread.
enum DeviceManager {

    /// Snapshot of every iOS sim and Android AVD currently known to the system.
    static func listAll() -> [VirtualDevice] {
        return listIOS() + listAndroid()
    }

    // MARK: - iOS Simulators

    /// `xcrun simctl list devices --json` is the source of truth.
    static func listIOS() -> [VirtualDevice] {
        guard let data = run("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"]) else { return [] }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = obj["devices"] as? [String: Any] else { return [] }

        var out: [VirtualDevice] = []
        for (runtimeKey, val) in devices {
            // runtimeKey looks like "com.apple.CoreSimulator.SimRuntime.iOS-17-0".
            let runtime = prettyIOSRuntime(runtimeKey)
            guard let arr = val as? [[String: Any]] else { continue }
            for d in arr {
                guard let udid = d["udid"] as? String,
                      let name = d["name"] as? String else { continue }
                if (d["isAvailable"] as? Bool) == false { continue }
                let stateRaw = (d["state"] as? String ?? "").lowercased()
                let state: DeviceState =
                    stateRaw == "booted" ? .booted :
                    stateRaw == "shutdown" ? .shutdown : .unknown
                out.append(VirtualDevice(id: udid, kind: .ios, name: name,
                                         runtime: runtime, state: state, androidSerial: nil))
            }
        }
        return out.sorted { ($0.runtime, $0.name) < ($1.runtime, $1.name) }
    }

    static func bootIOS(_ d: VirtualDevice) -> String? {
        // simctl boot is idempotent but errors if already booted; ignore that case.
        _ = run("/usr/bin/xcrun", ["simctl", "boot", d.id])
        // Open the Simulator.app so the user actually sees the device window.
        _ = run("/usr/bin/open", ["-a", "Simulator"])
        return nil
    }

    static func shutdownIOS(_ d: VirtualDevice) -> String? {
        _ = run("/usr/bin/xcrun", ["simctl", "shutdown", d.id])
        return nil
    }

    private static func prettyIOSRuntime(_ key: String) -> String {
        // "com.apple.CoreSimulator.SimRuntime.iOS-17-0" → "iOS 17.0"
        if let last = key.split(separator: ".").last {
            let s = String(last).replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "iOS ", with: "iOS ")
            // Convert trailing "17 0" → "17.0"
            let parts = s.split(separator: " ")
            if parts.count == 3, let _ = Int(parts[1]), let _ = Int(parts[2]) {
                return "\(parts[0]) \(parts[1]).\(parts[2])"
            }
            return s
        }
        return key
    }

    // MARK: - Android emulators

    /// Locate the Android SDK tools by checking ANDROID_HOME / ANDROID_SDK_ROOT and the
    /// standard macOS install path. Returns (emulatorPath, adbPath) or nil if not found.
    private static func androidToolPaths() -> (emulator: String, adb: String)? {
        let env = ProcessInfo.processInfo.environment
        let candidates: [String] = [
            env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"],
            (env["HOME"] ?? "/Users/\(NSUserName())") + "/Library/Android/sdk"
        ].compactMap { $0 }

        for root in candidates {
            let emu = "\(root)/emulator/emulator"
            let adb = "\(root)/platform-tools/adb"
            if FileManager.default.isExecutableFile(atPath: emu),
               FileManager.default.isExecutableFile(atPath: adb) {
                return (emu, adb)
            }
        }
        return nil
    }

    /// AVDs (= Android virtual device definitions) + adb-known running emulators.
    static func listAndroid() -> [VirtualDevice] {
        guard let (emu, adb) = androidToolPaths() else { return [] }

        // List defined AVDs.
        let avdsRaw = run(emu, ["-list-avds"])
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let avdNames = avdsRaw
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("INFO") && !$0.hasPrefix("WARNING") }

        // Map running emulator serials → AVD name via `adb -s <serial> emu avd name`.
        let adbDevices = run(adb, ["devices"])
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var serialByAvd: [String: String] = [:]
        for line in adbDevices.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: true)
            guard parts.count >= 2,
                  parts[1].trimmingCharacters(in: .whitespaces) == "device",
                  parts[0].hasPrefix("emulator-") else { continue }
            let serial = String(parts[0])
            // `emu avd name` prints two lines: <name> and "OK". Take the first non-empty.
            if let data = run(adb, ["-s", serial, "emu", "avd", "name"]),
               let s = String(data: data, encoding: .utf8) {
                let name = s.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first(where: { !$0.isEmpty && $0 != "OK" }) ?? ""
                if !name.isEmpty { serialByAvd[name] = serial }
            }
        }

        return avdNames.map { name in
            let serial = serialByAvd[name]
            return VirtualDevice(
                id: name, kind: .android, name: name,
                runtime: "Android",
                state: serial != nil ? .booted : .shutdown,
                androidSerial: serial)
        }.sorted { $0.name < $1.name }
    }

    /// Spawn `emulator -avd <name>` detached so the GUI window persists after we return.
    /// We don't capture stdout/stderr — the emulator process logs to its own console.
    static func bootAndroid(_ d: VirtualDevice) -> String? {
        guard let (emu, _) = androidToolPaths() else {
            return "Android SDK not found (set ANDROID_HOME or install at ~/Library/Android/sdk)"
        }
        let task = Process()
        task.launchPath = emu
        task.arguments = ["-avd", d.name]
        // Detach: discard stdio so the child becomes independent.
        task.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        task.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do { try task.run() } catch { return "failed to launch emulator: \(error.localizedDescription)" }
        return nil
    }

    static func shutdownAndroid(_ d: VirtualDevice) -> String? {
        guard let (_, adb) = androidToolPaths() else { return "Android SDK not found" }
        guard let serial = d.androidSerial else { return "AVD \"\(d.name)\" is not currently running" }
        _ = run(adb, ["-s", serial, "emu", "kill"])
        return nil
    }

    // MARK: - shell helper

    /// Run a command synchronously; return stdout bytes (or nil on failure). Stderr drained too.
    private static func run(_ launchPath: String, _ args: [String]) -> Data? {
        let task = Process()
        task.launchPath = launchPath
        task.arguments = args
        let out = Pipe(); let err = Pipe()
        task.standardOutput = out
        task.standardError = err
        do { try task.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        _ = err.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return data
    }
}
