import Foundation

/// Manages a single child process for a project. Captures stdout+stderr into a ring buffer.
@MainActor
final class ProcessRunner: ObservableObject {
    @Published private(set) var state: RunState = .stopped
    @Published private(set) var logLines: [String] = []
    @Published private(set) var assignedPort: Int?
    private var task: Process?
    private var outPipe: Pipe?
    private var errPipe: Pipe?
    private let maxLines = 500

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    func start(_ launch: ResolvedLaunch) {
        guard !isRunning else { return }
        guard !launch.argv.isEmpty else { return }
        logLines.removeAll()
        assignedPort = launch.assignedPort
        append("$ \(launch.displayCommand)")
        append("  cwd: \(launch.cwd)")
        if let p = launch.assignedPort { append("  PORT=\(p)") }

        let proc = Process()

        // We invoke the argv directly (no shell). To resolve commands like "npm" or "yarn"
        // through PATH, use /usr/bin/env as the launcher.
        proc.launchPath = "/usr/bin/env"
        proc.arguments = launch.argv
        proc.currentDirectoryURL = URL(fileURLWithPath: launch.cwd)
        proc.environment = launch.env

        let oPipe = Pipe(); let ePipe = Pipe()
        proc.standardOutput = oPipe
        proc.standardError = ePipe
        attach(handle: oPipe.fileHandleForReading)
        attach(handle: ePipe.fileHandleForReading)

        proc.terminationHandler = { [weak self] p in
            // terminationHandler runs on a private background queue; bounce to MainActor.
            let code = p.terminationStatus
            Task { @MainActor [weak self] in
                self?.state = .exited(code: code)
                self?.append("— process exited (code \(code))")
                self?.cleanupPipes()
            }
        }

        do {
            try proc.run()
            self.task = proc
            self.outPipe = oPipe
            self.errPipe = ePipe
            self.state = .running(pid: proc.processIdentifier)
        } catch {
            append("failed to launch: \(error.localizedDescription)")
            self.state = .stopped
            // Close the unused pipes so we don't leak file descriptors.
            try? oPipe.fileHandleForReading.close()
            try? ePipe.fileHandleForReading.close()
            try? oPipe.fileHandleForWriting.close()
            try? ePipe.fileHandleForWriting.close()
        }
    }

    /// After the child exits, detach handlers and close pipe handles so we don't leak FDs
    /// across many start/stop cycles.
    private func cleanupPipes() {
        if let p = outPipe {
            p.fileHandleForReading.readabilityHandler = nil
            try? p.fileHandleForReading.close()
        }
        if let p = errPipe {
            p.fileHandleForReading.readabilityHandler = nil
            try? p.fileHandleForReading.close()
        }
        outPipe = nil
        errPipe = nil
        task = nil
    }

    /// Send SIGTERM to the process group, escalate to SIGKILL after 3s if still alive.
    func stop() {
        guard let proc = task, proc.isRunning else { return }
        let pid = proc.processIdentifier
        kill(-pid, SIGTERM); kill(pid, SIGTERM)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                if let p = self?.task, p.isRunning {
                    self?.append("— SIGTERM ignored, sending SIGKILL")
                    kill(-pid, SIGKILL); kill(pid, SIGKILL)
                }
            }
        }
    }

    private func attach(handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                for line in chunk.split(separator: "\n", omittingEmptySubsequences: false) {
                    self?.append(String(line))
                }
            }
        }
    }

    private func append(_ line: String) {
        logLines.append(line)
        if logLines.count > maxLines {
            logLines.removeFirst(logLines.count - maxLines)
        }
    }
}
