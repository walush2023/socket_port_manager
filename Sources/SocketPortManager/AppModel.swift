import Foundation
import SwiftUI
import AppKit
import Combine

@MainActor
final class AppModel: ObservableObject {
    @Published var projects: [Project] = []
    @Published var ports: [ListeningPort] = []
    @Published var selectedProjectID: Project.ID?
    @Published var lastError: String?

    @Published var runners: [Project.ID: ProcessRunner] = [:]
    /// Independent runner per project for the user-defined "custom command" (separate log).
    @Published var customRunners: [Project.ID: ProcessRunner] = [:]

    @Published var devices: [VirtualDevice] = []
    @Published var devicesLoading: Bool = false

    /// Live snapshot of each project's `.claude/launch.json`. NOT persisted — we re-read
    /// from disk on demand (UI refresh, popup open, every Start) so external edits to the
    /// file are picked up without manual sync.
    @Published private(set) var launchFiles: [Project.ID: LaunchFile] = [:]

    /// Whether the menubar popup is currently visible. We pause periodic port scanning when
    /// hidden — except for a short post-Start window where we keep scanning so auto-open fires.
    @Published private(set) var isUIVisible: Bool = false

    /// Per-process pid trees, recomputed on each scan to avoid spawning `ps` once per project.
    private var lastPidTrees: [Project.ID: Set<Int32>] = [:]

    /// Projects whose URL has already been auto-opened for the current run.
    private var autoOpened: Set<Project.ID> = []
    /// Projects in their post-start window (we keep scanning even if UI is hidden, so the
    /// browser can open). Auto-cleared after `postStartScanWindow` seconds.
    private var postStartUntil: [Project.ID: Date] = [:]
    private let postStartScanWindow: TimeInterval = 60

    private var scanTimer: Timer?
    private let scanQueue = DispatchQueue(label: "spm.scan", qos: .utility)

    private let storeURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SocketPortManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("projects.json")
    }()

    init() {
        load()
        // Initial read of every project's launch.json on boot, so the UI can render configs
        // immediately. Cache is refreshed on every reload button / popup open / Start.
        for p in projects {
            launchFiles[p.id] = LaunchResolver.read(projectDir: p.directory)
        }
        // Pre-create runners for all loaded projects so auto-restore works even before UI.
        for p in projects where runners[p.id] == nil {
            runners[p.id] = ProcessRunner()
        }
        startTimer()
        kickScan()

        // Auto-resume any project the user previously had running. Stagger by 800ms each so
        // we don't blast the system with simultaneous npm/node spawns at boot.
        let toResume = projects.filter { $0.shouldBeRunning }
        for (i, p) in toResume.enumerated() {
            let delay = Double(i) * 0.8
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self else { return }
                // Re-fetch in case anything changed.
                guard let cur = self.projects.first(where: { $0.id == p.id }),
                      cur.shouldBeRunning,
                      !self.runner(for: cur).isRunning else { return }
                self.start(cur, persistIntent: false)  // already persisted as true
            }
        }
    }

    // MARK: - UI visibility

    func uiDidAppear() {
        isUIVisible = true
        // Re-read every project's launch.json each time the popup opens so external edits
        // by the user (or by Claude Code itself) appear without needing a manual refresh.
        for p in projects {
            launchFiles[p.id] = LaunchResolver.read(projectDir: p.directory)
        }
        validateSelectedConfigs()
        kickScan()
    }
    func uiDidDisappear() {
        isUIVisible = false
        // Drop the cached pid trees so we don't grow stale; they'll be rebuilt on next scan.
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([Project].self, from: data) else { return }
        self.projects = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(projects) else { return }
        try? data.write(to: storeURL)
    }

    // MARK: - Projects

    func addProject(directory: String) {
        let url = URL(fileURLWithPath: directory)
        var p = Project(name: url.lastPathComponent, directory: url.path)
        // Read the live launch.json once so we can pick a sensible default selectedConfigName.
        let file = LaunchResolver.read(projectDir: p.directory)
        launchFiles[p.id] = file
        p.selectedConfigName = file?.configurations.first?.name
        projects.append(p)
        runners[p.id] = ProcessRunner()
        selectedProjectID = p.id
        save()
    }

    /// Public refresh — re-read launch.json from disk for one project. Triggered by the
    /// reload button in the UI or by an explicit user action.
    func reloadLaunch(_ project: Project) {
        launchFiles[project.id] = LaunchResolver.read(projectDir: project.directory)
        validateSelectedConfigs()
    }

    /// If a previously-selected config no longer exists in the live launch.json, fall back
    /// to the first available one (or nil if there are none).
    private func validateSelectedConfigs() {
        for (idx, p) in projects.enumerated() {
            let configs = launchFiles[p.id]?.configurations ?? []
            let stillValid = p.selectedConfigName.flatMap { name in
                configs.first(where: { $0.name == name })
            } != nil
            if !stillValid {
                var copy = p
                copy.selectedConfigName = configs.first?.name
                projects[idx] = copy
            }
        }
        save()
    }

    /// Live launch.json view for a project (or nil if the file is missing / unparseable).
    func launchFile(for project: Project) -> LaunchFile? {
        launchFiles[project.id]
    }

    /// Convenience: was a `.claude/launch.json` found for this project?
    func hasLaunchJSON(_ project: Project) -> Bool {
        launchFiles[project.id] != nil
    }

    func updateProject(_ p: Project) {
        guard let idx = projects.firstIndex(where: { $0.id == p.id }) else { return }
        projects[idx] = p
        save()
    }

    func removeProject(_ p: Project) {
        runner(for: p).stop()
        customRunner(for: p).stop()
        projects.removeAll { $0.id == p.id }
        runners.removeValue(forKey: p.id)
        customRunners.removeValue(forKey: p.id)
        autoOpened.remove(p.id)
        postStartUntil.removeValue(forKey: p.id)
        lastPidTrees.removeValue(forKey: p.id)
        launchFiles.removeValue(forKey: p.id)
        if selectedProjectID == p.id { selectedProjectID = projects.first?.id }
        save()
    }

    func runner(for p: Project) -> ProcessRunner {
        if let r = runners[p.id] { return r }
        let r = ProcessRunner()
        runners[p.id] = r
        return r
    }

    /// Custom-command runner per project (separate from the main launch).
    func customRunner(for p: Project) -> ProcessRunner {
        if let r = customRunners[p.id] { return r }
        let r = ProcessRunner()
        customRunners[p.id] = r
        return r
    }

    /// Run the user-defined custom command via `zsh -i -l -c`. The command is persisted
    /// on Project.customCommand whenever the textfield changes, so we just read it here.
    func startCustom(_ project: Project) {
        let cmd = project.customCommand.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        let resolved = LaunchResolver.resolveFallback(command: cmd, projectDir: project.directory)
        customRunner(for: project).start(resolved)
    }

    func stopCustom(_ project: Project) {
        customRunner(for: project).stop()
    }

    // MARK: - Start

    func start(_ project: Project) {
        start(project, persistIntent: true)
    }

    /// Internal start that optionally records the user's intent ("should be running") to disk.
    /// During boot-time auto-resume we skip persistence since the flag is already true.
    func start(_ project: Project, persistIntent: Bool) {
        let r = runner(for: project)
        if persistIntent {
            var p = project
            p.shouldBeRunning = true
            updateProject(p)
        }
        autoOpened.remove(project.id)
        // Keep scanning regardless of UI visibility for the next minute so auto-open works
        // even if the user clicks away from the popup right after Start.
        postStartUntil[project.id] = Date().addingTimeInterval(postStartScanWindow)

        // Always read .claude/launch.json fresh from disk at Start time — this way any edit
        // since the popup opened (manual or by Claude Code) takes effect on the *next* run
        // without a separate refresh step. Update the cached snapshot as a side effect.
        let liveFile = LaunchResolver.read(projectDir: project.directory)
        launchFiles[project.id] = liveFile
        let liveConfigs = liveFile?.configurations ?? []

        if !liveConfigs.isEmpty,
           let name = project.selectedConfigName,
           let cfg = liveConfigs.first(where: { $0.name == name }) {
            guard var resolved = LaunchResolver.resolve(cfg, projectDir: project.directory) else {
                lastError = "Config \"\(name)\" has neither runtimeExecutable nor program."
                return
            }
            applyPortOverride(&resolved, project: project)
            r.start(resolved)
            kickScan()
            return
        }
        let cmd = project.fallbackCommand.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        var resolved = LaunchResolver.resolveFallback(command: cmd, projectDir: project.directory)
        applyPortOverride(&resolved, project: project)
        r.start(resolved)
        kickScan()
    }

    /// User-initiated stop. Clears `shouldBeRunning` so the project won't auto-resume next launch.
    func requestStop(_ project: Project) {
        var p = project
        p.shouldBeRunning = false
        updateProject(p)
        runner(for: project).stop()
        postStartUntil.removeValue(forKey: project.id)
    }

    private func applyPortOverride(_ resolved: inout ResolvedLaunch, project: Project) {
        guard let port = project.portOverride else { return }
        resolved.env["PORT"] = String(port)
        resolved.assignedPort = port
    }

    // MARK: - Port scanning

    private func startTimer() {
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func tick() {
        let now = Date()
        let needsPostStart = postStartUntil.contains { _, until in until > now }
        postStartUntil = postStartUntil.filter { $0.value > now }

        // Keep scanning whenever any project we manage is running. Otherwise the pid tree
        // becomes stale — child processes that fork later (e.g. node spawned by `npm run dev`
        // a few seconds in) won't be associated with the project and the owner badge in the
        // All Ports tab will silently show nothing for auto-resumed servers.
        let anyRunning = runners.values.contains { $0.isRunning }

        if !isUIVisible && !needsPostStart && !anyRunning {
            return
        }
        kickScan()
    }

    /// Force a scan now (used after Start, after killing a port, on UI appear, etc.).
    func kickScan() {
        // Read the running-project PIDs on the main actor before going off-thread.
        let runningPids: [(Project.ID, Int32)] = runners.compactMap { (id, r) in
            if case .running(let pid) = r.state { return (id, pid) }
            return nil
        }
        scanQueue.async { [weak self] in
            let snapshot = PortScanner.scan().sorted { $0.port < $1.port }
            let trees = AppModel.computePidTrees(roots: runningPids)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ports = snapshot
                self.lastPidTrees = trees
                self.checkAutoOpen()
            }
        }
    }

    /// Build pid-tree-per-project off the main thread. One `ps` call covers all projects.
    nonisolated private static func computePidTrees(roots: [(Project.ID, Int32)]) -> [Project.ID: Set<Int32>] {
        guard !roots.isEmpty else { return [:] }

        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""

        var children: [Int32: [Int32]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2,
                  let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            children[ppid, default: []].append(pid)
        }

        var out: [Project.ID: Set<Int32>] = [:]
        for (id, root) in roots {
            var visited: Set<Int32> = [root]
            var queue: [Int32] = [root]
            while let head = queue.first {
                queue.removeFirst()
                for c in children[head] ?? [] where !visited.contains(c) {
                    visited.insert(c); queue.append(c)
                }
            }
            out[id] = visited
        }
        return out
    }

    private func checkAutoOpen() {
        for project in projects where project.autoOpenInBrowser {
            guard !autoOpened.contains(project.id) else { continue }
            guard runner(for: project).isRunning else { continue }
            let owned = ports(for: project)
            let preferred = owned.first(where: {
                ["127.0.0.1", "*", "0.0.0.0", "::1", "::"].contains($0.address)
            }) ?? owned.first
            guard let p = preferred,
                  let url = URL(string: "http://localhost:\(p.port)") else { continue }
            autoOpened.insert(project.id)
            // Successfully detected; we can stop forcing post-start scans for this project.
            postStartUntil.removeValue(forKey: project.id)
            NSWorkspace.shared.open(url)
        }
    }

    /// Ports owned by a project's running process tree (uses cached tree from last scan).
    func ports(for project: Project) -> [ListeningPort] {
        guard let tree = lastPidTrees[project.id] else { return [] }
        return ports.filter { tree.contains($0.pid) }
    }

    /// Reverse lookup: which project (if any) does this PID belong to? Uses the cached pid
    /// trees from the most recent scan. Returns nil for processes we didn't launch.
    func project(forPid pid: Int32) -> Project? {
        for (id, tree) in lastPidTrees where tree.contains(pid) {
            return projects.first { $0.id == id }
        }
        return nil
    }

    // MARK: - Devices

    private let deviceQueue = DispatchQueue(label: "spm.devices", qos: .utility)

    func refreshDevices() {
        devicesLoading = true
        deviceQueue.async { [weak self] in
            let list = DeviceManager.listAll()
            DispatchQueue.main.async {
                guard let self else { return }
                self.devices = list
                self.devicesLoading = false
            }
        }
    }

    /// Boot or shutdown a device based on its current state. Refreshes the list after.
    func toggleDevice(_ d: VirtualDevice) {
        deviceQueue.async { [weak self] in
            switch (d.kind, d.state) {
            case (.ios, .booted):     _ = DeviceManager.shutdownIOS(d)
            case (.ios, _):           _ = DeviceManager.bootIOS(d)
            case (.android, .booted): _ = DeviceManager.shutdownAndroid(d)
            case (.android, _):       _ = DeviceManager.bootAndroid(d)
            }
            // Booting/shutting takes a moment; give the OS a beat before re-querying.
            Thread.sleep(forTimeInterval: 1.0)
            let list = DeviceManager.listAll()
            DispatchQueue.main.async {
                self?.devices = list
                self?.devicesLoading = false
            }
        }
    }

    func killPort(_ p: ListeningPort) {
        kill(p.pid, SIGTERM)
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if kill(p.pid, 0) == 0 { kill(p.pid, SIGKILL) }
            await MainActor.run { self.kickScan() }
        }
    }
}
