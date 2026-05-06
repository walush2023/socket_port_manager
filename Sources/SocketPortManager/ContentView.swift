import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var tab: Tab = .projects

    enum Tab: String, CaseIterable, Identifiable {
        case projects = "Projects"
        case allPorts = "All Listening Ports"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(8)

            Divider()

            switch tab {
            case .projects: ProjectsPane()
            case .allPorts: AllPortsPane()
            }
        }
        // The MenuBarExtra `.window` style mounts/unmounts ContentView when the popover is
        // shown/hidden, so onAppear/onDisappear is a reliable visibility signal.
        .onAppear { model.uiDidAppear() }
        .onDisappear { model.uiDidDisappear() }
    }
}

// MARK: - Projects pane

struct ProjectsPane: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(selection: $model.selectedProjectID) {
                    ForEach(model.projects) { p in
                        ProjectRow(project: p).tag(p.id)
                    }
                }
                Divider()
                HStack {
                    Button { addProject() } label: { Image(systemName: "plus") }
                    Button {
                        if let id = model.selectedProjectID,
                           let p = model.projects.first(where: { $0.id == id }) {
                            model.removeProject(p)
                        }
                    } label: { Image(systemName: "minus") }
                    .disabled(model.selectedProjectID == nil)
                    Spacer()
                }
                .padding(6)
            }
            .frame(minWidth: 140, idealWidth: 170, maxWidth: 220)

            if let id = model.selectedProjectID,
               let p = model.projects.first(where: { $0.id == id }) {
                ProjectDetail(project: p)
            } else {
                VStack {
                    Spacer()
                    Text("Add a project containing .claude/launch.json")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func addProject() {
        // LSUIElement (menu bar) apps don't get activated when their popover opens, so
        // NSOpenPanel comes up without focus and its sidebar / favorites column ignores clicks.
        // Force-activate before running the panel and restore afterwards.
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        panel.level = .modalPanel
        // Center on the screen that has the cursor; otherwise it anchors weirdly under the
        // menu-bar popover on multi-display setups.
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main {
            let size = NSSize(width: 720, height: 480)
            let f = screen.visibleFrame
            let origin = NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2)
            panel.setFrame(NSRect(origin: origin, size: size), display: false)
        }
        panel.makeKeyAndOrderFront(nil)

        if panel.runModal() == .OK, let url = panel.url {
            model.addProject(directory: url.path)
        }
    }
}

struct ProjectRow: View {
    @EnvironmentObject var model: AppModel
    let project: Project

    var body: some View {
        HStack {
            Circle()
                .fill(model.runner(for: project).isRunning ? .green : .gray)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(project.name).font(.system(size: 12, weight: .medium))
                    if project.hasLaunchJSON {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.blue)
                            .help("has .claude/launch.json")
                    }
                }
                Text(model.ports(for: project).map { "\($0.port)" }.joined(separator: " "))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct ProjectDetail: View {
    @EnvironmentObject var model: AppModel
    let project: Project

    var body: some View {
        let runner = model.runner(for: project)
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name).font(.headline)
                    Text(project.directory)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button {
                    model.reloadLaunch(project)
                } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload .claude/launch.json")

                if runner.isRunning {
                    Button(role: .destructive) { model.requestStop(project) } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                } else {
                    Button { model.start(project) } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                    .disabled(!canStart)
                }
            }

            // Configuration source
            if project.hasLaunchJSON {
                launchConfigEditor
            } else {
                noLaunchJSONFallback
            }

            // Port override (applies in both launch.json and fallback modes)
            portOverrideField

            // Ports
            let ps = model.ports(for: project)
            if !ps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ports").font(.caption).foregroundStyle(.secondary)
                    ForEach(ps) { p in
                        HStack {
                            Text(verbatim: String(p.port)).font(.system(.body, design: .monospaced).bold())
                            Text(p.address).foregroundStyle(.secondary).font(.caption)
                            Spacer()
                            if p.address == "127.0.0.1" || p.address == "*" || p.address == "0.0.0.0" {
                                Link("open", destination: URL(string: "http://localhost:\(p.port)")!)
                                    .font(.caption)
                            }
                        }
                    }
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
            }

            // Log
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(runner.logLines.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(idx)
                        }
                    }
                    .padding(6)
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.85)))
                .foregroundStyle(.green)
                .onChange(of: runner.logLines.count) { _, n in
                    proxy.scrollTo(n - 1, anchor: .bottom)
                }
            }
            .frame(minHeight: 160)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var canStart: Bool {
        if project.hasLaunchJSON { return project.selectedConfigName != nil }
        return !project.fallbackCommand.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder
    private var launchConfigEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(".claude/launch.json").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("Configuration", selection: Binding(
                    get: { project.selectedConfigName ?? "" },
                    set: { newName in
                        var p = project
                        p.selectedConfigName = newName
                        model.updateProject(p)
                    })) {
                    ForEach(project.configurations) { c in
                        Text(c.name).tag(c.name)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            if let cfg = project.configurations.first(where: { $0.name == project.selectedConfigName }) {
                ConfigSummary(cfg: cfg)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }

    @ViewBuilder
    private var portOverrideField: some View {
        let runner = model.runner(for: project)
        let configPort: String = {
            guard let cfg = project.configurations.first(where: { $0.name == project.selectedConfigName }) else { return "—" }
            if cfg.autoPort == true { return "auto" }
            if let p = cfg.port { return "\(p)" }
            return "—"
        }()
        let placeholder = project.hasLaunchJSON ? "from launch.json: \(configPort)" : "blank = let process choose"

        HStack(spacing: 8) {
            Text("Port").font(.caption).foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)

            TextField(placeholder, text: Binding(
                get: { project.portOverride.map(String.init) ?? "" },
                set: { v in
                    var p = project
                    let trimmed = v.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        p.portOverride = nil
                    } else if let n = Int(trimmed), (1...65535).contains(n) {
                        p.portOverride = n
                    }
                    model.updateProject(p)
                }))
            .textFieldStyle(.roundedBorder)
            .frame(width: 110)
            .disabled(runner.isRunning)

            if project.portOverride != nil {
                Button {
                    var p = project; p.portOverride = nil; model.updateProject(p)
                } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.borderless)
                    .help("Clear override")
                    .disabled(runner.isRunning)
            }

            Text("injected as $PORT")
                .font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Toggle("auto-open", isOn: Binding(
                get: { project.autoOpenInBrowser },
                set: { v in
                    var p = project; p.autoOpenInBrowser = v; model.updateProject(p)
                }))
            .toggleStyle(.checkbox)
            .help("Open http://localhost:<port> in the browser when the server starts listening")
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }

    @ViewBuilder
    private var noLaunchJSONFallback: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No .claude/launch.json found — using freeform command")
                .font(.caption).foregroundStyle(.orange)
            TextField("e.g. npm run dev", text: Binding(
                get: { project.fallbackCommand },
                set: { v in
                    var p = project; p.fallbackCommand = v; model.updateProject(p)
                }))
            .textFieldStyle(.roundedBorder)
            .disabled(model.runner(for: project).isRunning)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }
}

struct ConfigSummary: View {
    let cfg: LaunchConfig
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row("exec", value: previewArgv)
            if let cwd = cfg.cwd { row("cwd", value: cwd) }
            row("port", value: portText)
            if let env = cfg.env, !env.isEmpty {
                row("env", value: env.map { "\($0)=\($1)" }.sorted().joined(separator: " "))
            }
        }
        .font(.system(size: 11, design: .monospaced))
    }

    private var previewArgv: String {
        var bits: [String] = []
        if let exe = cfg.runtimeExecutable { bits.append(exe) }
        bits.append(contentsOf: cfg.runtimeArgs ?? [])
        if let prog = cfg.program { bits.append(prog) }
        bits.append(contentsOf: cfg.args ?? [])
        return bits.joined(separator: " ")
    }

    private var portText: String {
        if cfg.autoPort == true { return "auto" }
        if let p = cfg.port { return "\(p)" }
        return "—"
    }

    @ViewBuilder
    private func row(_ k: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(k).foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
            Text(value).textSelection(.enabled)
        }
    }
}

// MARK: - All ports pane

struct AllPortsPane: View {
    @EnvironmentObject var model: AppModel
    @State private var filter: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("filter (port, command, pid)", text: $filter)
                    .textFieldStyle(.roundedBorder)
                Button { model.kickScan() } label: { Image(systemName: "arrow.clockwise") }
            }
            .padding(8)

            Table(filtered) {
                // Owner badge — checkmark + project name if this port belongs to a project we launched.
                TableColumn("Owner") { p in
                    if let proj = model.project(forPid: p.pid) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.tint)
                            Text(proj.name)
                                .font(.caption.bold())
                                .foregroundStyle(.tint)
                                .lineLimit(1)
                        }
                        .help("launched by this app — project \"\(proj.name)\"")
                    } else {
                        Text("").foregroundStyle(.secondary)
                    }
                }
                .width(min: 90, ideal: 120)

                TableColumn("Port") { p in
                    Text(verbatim: String(p.port))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(model.project(forPid: p.pid) != nil ? AnyShapeStyle(.tint)
                                                                              : AnyShapeStyle(.primary))
                }
                .width(min: 60, ideal: 70)

                TableColumn("Address") { p in
                    Text(p.address).font(.caption)
                }
                .width(min: 100, ideal: 130)

                TableColumn("Command") { p in
                    Text(p.command)
                        .foregroundStyle(model.project(forPid: p.pid) != nil ? AnyShapeStyle(.tint)
                                                                              : AnyShapeStyle(.primary))
                }

                TableColumn("PID") { p in
                    Text(verbatim: String(p.pid))
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(model.project(forPid: p.pid) != nil ? AnyShapeStyle(.tint)
                                                                              : AnyShapeStyle(.primary))
                }
                .width(min: 60, ideal: 70)

                TableColumn("") { p in
                    Button(role: .destructive) { model.killPort(p) } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("kill PID \(p.pid)")
                }
                .width(40)
            }
        }
    }

    private var filtered: [ListeningPort] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return model.ports }
        return model.ports.filter {
            String($0.port).contains(q) ||
            $0.command.lowercased().contains(q) ||
            String($0.pid).contains(q) ||
            $0.address.lowercased().contains(q)
        }
    }
}
