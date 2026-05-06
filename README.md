# SocketPortManager

A native macOS menu-bar app for running and managing multiple local dev servers — built as
a control panel that mirrors **Claude Code Desktop**'s `.claude/launch.json` preview format.

Status: 0.7.0 — usable, single-author hobby tool.

## What it does

- Lists every project that has a `.claude/launch.json`, so each project can be started with
  the same launch parameters Claude Code would use for its preview.
- Shows every TCP port currently `LISTEN`-ing on the system (`lsof -iTCP -sTCP:LISTEN`),
  refreshed every 2 seconds while the popover is visible.
- Highlights ports owned by processes the app launched (with the project name), so it's
  obvious which servers came from this app vs. other things on the machine.
- One-click **Start / Stop** per project. Stop sends `SIGTERM` to the whole process group,
  escalates to `SIGKILL` after 3 seconds.
- One-click **kill** for any arbitrary listening port in the system table.
- Auto-opens `http://localhost:<port>` in the default browser the first time a port appears
  after Start (toggleable per project).
- Persists project list, port overrides, browser-open preference, and **running state**
  to `~/Library/Application Support/SocketPortManager/projects.json`. On next launch the
  app re-spawns whatever was running before.

## Why this exists

`mcp__Claude_Preview__preview_*` is internal to a Claude Code session — there is no public
IPC, CLI, or MCP endpoint for an external app to control its previews. This app does not
control Claude Code; it reads the same `.claude/launch.json` files and runs them with the
same launch rules independently. If Claude Code is also running a preview for the same
project they will fight over the port, so use one or the other.

## Requirements

- macOS 14+
- Xcode 15+ / Swift 5.9+ command-line tools
- `lsof` and `ps` (preinstalled)

## Build & run

```bash
./build_app.sh        # builds .build/release/ + assembles SocketPortManager.app
open SocketPortManager.app
```

The app is ad-hoc signed (`codesign --sign -`). It works on the build machine; for sharing
you'd need a Developer ID and notarization.

## `.claude/launch.json` schema

The app understands the same fields Claude Code Desktop's preview uses:

```json
{
  "version": "0.0.1",
  "configurations": [
    {
      "name": "web",
      "runtimeExecutable": "npm",
      "runtimeArgs": ["run", "dev"],
      "port": 3000,
      "cwd": ".",
      "env": { "NODE_ENV": "development" },
      "autoPort": true
    }
  ]
}
```

Resolution rules:

- `cwd` = `<project>/<cfg.cwd ?? ".">`, normalized.
- argv = `[runtimeExecutable] + runtimeArgs + (program ? [program] : []) + args`.
- env = process env + `cfg.env` overrides.
- Port: `autoPort: true` → app binds a free port and injects `PORT=<n>`.
  Otherwise `cfg.port` (also injected as `PORT`).
- The user-side **Port override** field on each project (when set) wins over both — it's
  injected as `PORT` and bypasses `autoPort`.

If a project has no `.claude/launch.json`, a freeform shell command field is shown as
fallback (run via `zsh -i -l -c`).

## Architecture sketch

```
Sources/SocketPortManager/
├── App.swift              — MenuBarExtra entry point
├── ContentView.swift      — UI: Projects + All Listening Ports panes
├── AppModel.swift         — central state, scan timer, persistence, auto-resume
├── ProcessRunner.swift    — per-project Process lifecycle + log buffer
├── PortScanner.swift      — wraps `lsof -F`, parses field-mode output
├── LaunchResolver.swift   — reads `.claude/launch.json`, builds ResolvedLaunch
└── Models.swift           — Project / LaunchConfig / ListeningPort / etc.
```

Stability notes:

- Port scan and pid-tree resolution run on a background `DispatchQueue`; results are
  hopped to `MainActor` for `@Published` updates.
- Scanning pauses while the menu-bar popover is hidden, except for a 60-second post-Start
  window so auto-open can still trigger if the user clicks away.
- Each child uses its own `Pipe` pair; pipes are explicitly closed on process exit to avoid
  FD leaks across many start/stop cycles.
- Auto-resume on launch staggers child spawns by 800 ms each, so a half-dozen npm/node
  starts don't blast the system at once.

## Known limitations

- ad-hoc code signing only — distributing the binary to other Macs requires a Developer ID
  and notarization.
- The PID-tree heuristic for owning ports relies on `ps` parent/child relationships. If a
  child daemonizes away from its parent, it'll show up as "unmanaged" in the All Ports tab.
- No log persistence — process output is kept in a 500-line in-memory ring buffer per
  project and lost when the runner is recreated.
- macOS sandboxing is **off** (no `.entitlements`). The app needs to spawn arbitrary user
  shell commands and read other processes' socket info, which the sandbox would block.

## Data stored on disk

Only one file:

```
~/Library/Application Support/SocketPortManager/projects.json
```

Contains: project name, absolute project directory, the selected launch config name, port
override (if any), browser auto-open flag, and the persisted running-state flag. Nothing
is sent off-device — this app makes no network calls of its own.

## License

MIT.
