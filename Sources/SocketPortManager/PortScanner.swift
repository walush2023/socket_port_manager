import Foundation

enum PortScanner {
    /// Run `lsof` to enumerate all LISTEN sockets on the system. Safe to call from any thread;
    /// callers should NOT invoke this on the main thread (lsof can take 100ms+ on busy systems).
    static func scan() -> [ListeningPort] {
        let task = Process()
        task.launchPath = "/usr/sbin/lsof"
        // -nP: no DNS / no port-name resolution; -iTCP -sTCP:LISTEN: only listening TCP
        // -F pcnPL: field-mode output we can parse deterministically.
        task.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcnPL"]
        let pipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = pipe
        task.standardError = errPipe
        do { try task.run() } catch { return [] }
        // Drain both pipes concurrently to avoid blocking on a full kernel pipe buffer when
        // lsof produces a lot of output (many listening sockets).
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return parse(lsofF: text)
    }

    /// Parse `lsof -F` output. Records start with `p<pid>`, then `c<cmd>`, then per-fd `n<addr:port>`.
    static func parse(lsofF text: String) -> [ListeningPort] {
        var out: [ListeningPort] = []
        var pid: Int32 = 0
        var cmd: String = ""
        for line in text.split(separator: "\n") {
            guard let head = line.first else { continue }
            let val = String(line.dropFirst())
            switch head {
            case "p": pid = Int32(val) ?? 0
            case "c": cmd = val
            case "n":
                // val examples: "127.0.0.1:5173", "*:8080", "[::1]:3000", "[::]:443"
                if let parsed = parseAddr(val) {
                    out.append(ListeningPort(pid: pid, command: cmd, port: parsed.port,
                                             address: parsed.host, proto: "TCP"))
                }
            default: break
            }
        }
        return out
    }

    private static func parseAddr(_ s: String) -> (host: String, port: Int)? {
        // IPv6 form: "[host]:port"
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
            return (host, port)
        }
        guard let colon = s.lastIndex(of: ":") else { return nil }
        let host = String(s[..<colon])
        guard let port = Int(s[s.index(after: colon)...]) else { return nil }
        return (host, port)
    }
}
