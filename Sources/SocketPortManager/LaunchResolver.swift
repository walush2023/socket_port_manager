import Foundation
import Darwin

enum LaunchResolver {
    /// Read `<project>/.claude/launch.json`. Returns nil if missing or unparseable.
    static func read(projectDir: String) -> LaunchFile? {
        let url = URL(fileURLWithPath: projectDir)
            .appendingPathComponent(".claude/launch.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LaunchFile.self, from: data)
    }

    /// Build the argv + env + cwd needed to start a config, mirroring Claude Code's behavior:
    ///  - cwd = projectDir + (config.cwd ?? ".")
    ///  - argv = [runtimeExecutable] + runtimeArgs + (program ? [program] : []) + args
    ///  - env merges process env with config.env, plus PORT (autoPort → free port, else config.port)
    static func resolve(_ cfg: LaunchConfig, projectDir: String) -> ResolvedLaunch? {
        // cwd
        let cwd = URL(fileURLWithPath: cfg.cwd ?? ".",
                      relativeTo: URL(fileURLWithPath: projectDir, isDirectory: true))
            .standardizedFileURL.path

        // argv
        var argv: [String] = []
        if let exe = cfg.runtimeExecutable, !exe.isEmpty {
            argv.append(exe)
            argv.append(contentsOf: cfg.runtimeArgs ?? [])
            if let prog = cfg.program, !prog.isEmpty { argv.append(prog) }
            argv.append(contentsOf: cfg.args ?? [])
        } else if let prog = cfg.program, !prog.isEmpty {
            argv.append(prog)
            argv.append(contentsOf: cfg.args ?? [])
        } else {
            return nil
        }

        // env baseline (inherit current process env so PATH / nvm / brew shims are visible).
        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (env["PATH"].map { "\($0):\(extraPath)" }) ?? extraPath
        env["FORCE_COLOR"] = "0"

        // user-supplied env overrides
        for (k, v) in (cfg.env ?? [:]) { env[k] = v }

        // Port assignment
        var assignedPort: Int? = nil
        if cfg.autoPort == true {
            if let p = findFreePort() {
                assignedPort = p
                env["PORT"] = String(p)
            }
        } else if let p = cfg.port {
            assignedPort = p
            // Set PORT env so frameworks like Next/Vite respect it without needing CLI args.
            env["PORT"] = String(p)
        }

        let display = argv.map(shellQuote).joined(separator: " ")
        return ResolvedLaunch(cwd: cwd, argv: argv, env: env,
                              assignedPort: assignedPort,
                              displayCommand: display)
    }

    /// Build a ResolvedLaunch from a freeform shell command (fallback path).
    static func resolveFallback(command: String, projectDir: String) -> ResolvedLaunch {
        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (env["PATH"].map { "\($0):\(extraPath)" }) ?? extraPath
        env["FORCE_COLOR"] = "0"
        // For fallback, we run via zsh -ic so users can put any shell expression.
        return ResolvedLaunch(cwd: projectDir,
                              argv: ["/bin/zsh", "-i", "-l", "-c", command],
                              env: env,
                              assignedPort: nil,
                              displayCommand: command)
    }

    private static func shellQuote(_ s: String) -> String {
        if s.range(of: "[^A-Za-z0-9_./:@%+=-]", options: .regularExpression) == nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Bind a TCP socket to port 0 and let the kernel assign a free port; close and return it.
    /// (Race window between this returning and the child process binding is small but real.)
    static func findFreePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = in_addr_t(0)  // INADDR_ANY
        let bindOK = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0 else { return nil }
        var got = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOK = withUnsafeMutablePointer(to: &got) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard nameOK == 0 else { return nil }
        return Int(UInt16(bigEndian: got.sin_port))
    }
}
