import AppKit
import Foundation
import Darwin

// MARK: - Single instance

private var lockFD: Int32 = -1

private func acquireSingleInstanceLock() -> Bool {
    let support = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/PortBar")
    try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
    let lockPath = (support as NSString).appendingPathComponent(".portbar.lock")
    lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
    if lockFD < 0 { return false }
    return flock(lockFD, LOCK_EX | LOCK_NB) == 0
}

// MARK: - Settings

private struct AppSettings: Codable, Equatable {
    var showSystemPorts: Bool = false
    var hideAirPlay: Bool = true
    var hideSSHForwards: Bool = false
    var portLabels: [String: String] = [:]
    var pinnedPorts: [Int] = []
    var confirmBeforeKill: Bool = true
    var showPortCount: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        showSystemPorts = try c.decodeIfPresent(Bool.self, forKey: .showSystemPorts) ?? false
        hideAirPlay = try c.decodeIfPresent(Bool.self, forKey: .hideAirPlay) ?? true
        hideSSHForwards = try c.decodeIfPresent(Bool.self, forKey: .hideSSHForwards) ?? false
        portLabels = try c.decodeIfPresent([String: String].self, forKey: .portLabels) ?? [:]
        pinnedPorts = try c.decodeIfPresent([Int].self, forKey: .pinnedPorts) ?? []
        confirmBeforeKill = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeKill) ?? true
        showPortCount = try c.decodeIfPresent(Bool.self, forKey: .showPortCount) ?? true
    }

    func label(for port: Int, fallback: [Int: String] = [:]) -> String {
        if let own = portLabels[String(port)]?.trimmingCharacters(in: .whitespacesAndNewlines), !own.isEmpty {
            return own
        }
        return fallback[port]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

/// Optional shared port labels from TunnelBar when installed on the same Mac.
private enum TunnelBarLabelStore {
    private struct TunnelPortsFile: Decodable {
        var portLabels: [String: String]?
    }

    static func load() -> [Int: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TunnelBar/ports.json")
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(TunnelPortsFile.self, from: data),
              let raw = parsed.portLabels else {
            return [:]
        }
        var out: [Int: String] = [:]
        for (k, v) in raw {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if let port = Int(k), !trimmed.isEmpty {
                out[port] = trimmed
            }
        }
        return out
    }
}

private enum PortBarSupport {
    static var dir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PortBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private enum SettingsStore {
    private static var baseURL: URL { PortBarSupport.dir.appendingPathComponent("settings.json") }

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: baseURL),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    static func save(_ settings: AppSettings) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: baseURL, options: .atomic)
    }
}

// MARK: - Command helper

private struct CommandResult {
    var status: Int32
    var output: String
}

private final class PipeBox {
    var data = Data()
}

private func runCommand(_ path: String, _ args: [String], timeout: TimeInterval = 8) -> CommandResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe

    let box = PipeBox()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        box.data = pipe.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }

    do {
        try proc.run()
    } catch {
        return CommandResult(status: -1, output: "")
    }

    if done.wait(timeout: .now() + timeout) == .timedOut {
        if proc.isRunning { proc.terminate() }
        if done.wait(timeout: .now() + 1.0) == .timedOut, proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 1.0)
        }
        proc.waitUntilExit()
        let out = String(data: box.data, encoding: .utf8) ?? ""
        let status = proc.terminationStatus == 0 ? Int32(-9) : proc.terminationStatus
        return CommandResult(status: status, output: out)
    }

    proc.waitUntilExit()
    return CommandResult(status: proc.terminationStatus, output: String(data: box.data, encoding: .utf8) ?? "")
}

private func truncateMenu(_ text: String, max: Int) -> String {
    guard text.count > max else { return text }
    return String(text.prefix(max - 1)) + "…"
}

// MARK: - Port model

private struct Listener: Equatable {
    var pid: Int
    var port: Int
    var command: String
    var args: String
    var user: String
    var uid: Int
    var uptime: String
    var cwd: String
    var binds: [String]
    var lanExposed: Bool
    var framework: String
    var isSystem: Bool
    var isRoot: Bool

    var canKill: Bool { pid > 1 && !isRoot }
}

private struct PortState: Equatable {
    var listeners: [Listener] = []
    var pinned: [Int] = []
    var tunnelLabels: [Int: String] = [:]
    var loginAtStart: Bool = false
    var hideSystemPorts: Bool = true
    var hideSSHForwards: Bool = false
    var confirmBeforeKill: Bool = true
    var showPortCount: Bool = true
    var hideAirPlay: Bool = true
}

private final class PortRef: NSObject {
    let port: Int
    let pid: Int
    init(port: Int, pid: Int) {
        self.port = port
        self.pid = pid
    }
}

private let systemCommands: Set<String> = [
    "rapportd", "sharingd", "AirPlayXPCHelper", "mDNSResponder", "cupsd",
    "launchd", "systemd", "configd", "notifyd", "distnoted"
]

private func parseListenName(_ name: String) -> (host: String, port: Int)? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("[") {
        guard let close = trimmed.firstIndex(of: "]") else { return nil }
        let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        let rest = trimmed[trimmed.index(after: close)...]
        guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
        return (host, port)
    }
    guard let colon = trimmed.lastIndex(of: ":") else { return nil }
    let host = String(trimmed[..<colon])
    guard let port = Int(trimmed[trimmed.index(after: colon)...]) else { return nil }
    return (host, port)
}

private func isWildcardHost(_ host: String) -> Bool {
    host == "*" || host == "0.0.0.0" || host == "::" || host == "[::]"
}

private func inferFramework(command: String, args: String) -> String {
    let hay = (command + " " + args).lowercased()
    if hay.contains("next-server") || hay.contains("next dev") || hay.contains("/next/") || hay.contains(" next ") {
        return "Next.js"
    }
    if hay.contains("vite") { return "Vite" }
    if hay.contains("postgres") { return "Postgres" }
    if hay.contains("redis-server") || hay.contains("redis") { return "Redis" }
    if command == "ssh" || hay.contains("/usr/bin/ssh") { return "SSH" }
    if hay.contains("docker") || hay.contains("com.docker") { return "Docker" }
    if hay.contains("puma") || hay.contains("rails") || command == "ruby" { return "Ruby" }
    if hay.contains("python") || hay.contains("http.server") { return "Python" }
    if command == "node" || hay.contains("/node") || hay.contains("node ") { return "Node" }
    if hay.contains("cargo") || hay.contains("/target/debug") || hay.contains("/target/release") { return "Rust" }
    if command == "java" || hay.contains("java ") { return "Java" }
    if hay.contains("/go/") || command == "go" { return "Go" }
    return command.isEmpty ? "Process" : command
}

private func isAirPlayListener(command: String, port: Int) -> Bool {
    let airPlayPorts: Set<Int> = [5000, 7000]
    guard airPlayPorts.contains(port) else { return false }
    let name = command.lowercased()
    return name.contains("controlcenter") || name.contains("airplay") || name == "rapportd"
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private let queue = DispatchQueue(label: "com.user.portbar.poll", qos: .utility)

    private let uid = getuid()
    private var launchctlDomain: String { "gui/\(uid)" }
    private let barLoginLabel = "com.user.portbar"
    private let barLoginPlistPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/LaunchAgents/com.user.portbar.plist")
    private let appPath = "/Applications/PortBar.app"

    private var currentState = PortState()
    private var menuIsOpen = false
    private var appSettings = AppSettings()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        appSettings = SettingsStore.load()
        SettingsStore.save(appSettings)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateIcon(for: currentState)

        refreshStatus()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuildMenu(state: currentState)
        refreshStatus()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    private func refreshStatus() {
        let settings = appSettings
        queue.async { [weak self] in
            guard let self = self else { return }
            let state = self.probeState(settings: settings)
            DispatchQueue.main.async {
                guard state != self.currentState else { return }
                self.currentState = state
                self.updateIcon(for: state)
                if self.menuIsOpen {
                    self.rebuildMenu(state: state)
                }
            }
        }
    }

    private func probeState(settings: AppSettings) -> PortState {
        var state = PortState()
        state.pinned = settings.pinnedPorts.sorted()
        state.tunnelLabels = TunnelBarLabelStore.load()
        state.loginAtStart = loginItemEnabled()
        state.hideSystemPorts = !settings.showSystemPorts
        state.hideSSHForwards = settings.hideSSHForwards
        state.confirmBeforeKill = settings.confirmBeforeKill
        state.showPortCount = settings.showPortCount
        state.hideAirPlay = settings.hideAirPlay

        let raw = discoverListeners()
        state.listeners = raw.filter { listener in
            if settings.hideSSHForwards && listener.command == "ssh" {
                return false
            }
            if settings.showSystemPorts { return true }
            if settings.hideAirPlay && isAirPlayListener(command: listener.command, port: listener.port) {
                return false
            }
            return !listener.isSystem
        }.sorted {
            if $0.port != $1.port { return $0.port < $1.port }
            return $0.pid < $1.pid
        }
        return state
    }

    private func discoverListeners() -> [Listener] {
        let lsof = runCommand("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcPn"], timeout: 8)
        var pid = 0
        var command = ""
        var grouped: [String: (pid: Int, port: Int, command: String, binds: Set<String>)] = [:]

        for rawLine in lsof.output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                pid = Int(value) ?? 0
            case "c":
                command = value
            case "n":
                guard pid > 0, let parsed = parseListenName(value) else { continue }
                let key = "\(pid):\(parsed.port)"
                var entry = grouped[key] ?? (pid, parsed.port, command, [])
                entry.binds.insert(parsed.host)
                if entry.command.isEmpty { entry.command = command }
                grouped[key] = entry
            default:
                break
            }
        }

        let pids = Array(Set(grouped.values.map(\.pid))).sorted()
        let procInfo = processInfo(for: pids)
        let cwdInfo = workingDirectories(for: pids)

        return grouped.values.map { entry in
            let info = procInfo[entry.pid]
            let binds = entry.binds.sorted()
            let lan = binds.contains(where: isWildcardHost)
            let uidValue = info?.uid ?? -1
            let cmd = info?.comm.isEmpty == false ? info!.comm : entry.command
            let args = info?.args ?? ""
            let system = uidValue == 0
                || systemCommands.contains(entry.command)
                || systemCommands.contains((cmd as NSString).lastPathComponent)
            return Listener(
                pid: entry.pid,
                port: entry.port,
                command: entry.command,
                args: args,
                user: info?.user ?? "",
                uid: uidValue,
                uptime: info?.etime ?? "",
                cwd: cwdInfo[entry.pid] ?? "",
                binds: binds,
                lanExposed: lan,
                framework: inferFramework(command: entry.command, args: args),
                isSystem: system,
                isRoot: uidValue == 0
            )
        }
    }

    private struct ProcInfo {
        var user: String
        var uid: Int
        var comm: String
        var etime: String
        var args: String
    }

    private func processInfo(for pids: [Int]) -> [Int: ProcInfo] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map(String.init).joined(separator: ",")
        let ps = runCommand("/bin/ps", ["-p", list, "-o", "pid=,user=,uid=,comm=,etime=,args="], timeout: 6)
        var map: [Int: ProcInfo] = [:]
        for raw in ps.output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = line.split(maxSplits: 5, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 5, let pid = Int(parts[0]), let uid = Int(parts[2]) else { continue }
            let args = parts.count >= 6 ? parts[5] : ""
            map[pid] = ProcInfo(user: parts[1], uid: uid, comm: parts[3], etime: parts[4], args: args)
        }
        return map
    }

    private func workingDirectories(for pids: [Int]) -> [Int: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map(String.init).joined(separator: ",")
        let lsof = runCommand("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", list, "-F", "pn"], timeout: 6)
        var map: [Int: String] = [:]
        var pid = 0
        for raw in lsof.output.split(separator: "\n") {
            let line = String(raw)
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            if tag == "p" { pid = Int(value) ?? 0 }
            if tag == "n", pid > 0 { map[pid] = value }
        }
        return map
    }

    private func updateIcon(for state: PortState) {
        guard let button = statusItem.button else { return }
        let ports = Array(Set(state.listeners.map(\.port))).sorted()
        let count = ports.count
        let tint: NSColor = count == 0 ? .secondaryLabelColor : .labelColor
        var tooltip = count == 0
            ? "PortBar — No dev ports listening"
            : "PortBar — \(count) active dev port\(count == 1 ? "" : "s") (\(ports.map { ":\($0)" }.joined(separator: ", ")))"
        if ports.contains(where: { port in state.listeners.contains(where: { $0.port == port && $0.lanExposed }) }) {
            tooltip += " · LAN-exposed listeners present"
        }

        button.title = ""
        if let img = makeStatusBarImage(tint: tint) {
            button.image = img
            button.imagePosition = state.showPortCount ? .imageLeading : .imageOnly
        } else {
            button.image = nil
        }
        if state.showPortCount {
            button.title = count == 0 ? " 0" : " \(count)"
        }
        button.toolTip = tooltip
    }

    private func makeStatusBarImage(tint: NSColor) -> NSImage? {
        var symConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        symConfig = symConfig.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint))
        guard let symbol = NSImage(
            systemSymbolName: "point.3.connected.trianglepath.dotted",
            accessibilityDescription: "PortBar"
        )?.withSymbolConfiguration(symConfig) else {
            return nil
        }
        let canvas = NSSize(width: 18, height: 18)
        let image = NSImage(size: canvas)
        image.lockFocus()
        defer { image.unlockFocus() }
        let symSize = symbol.size
        let origin = NSPoint(
            x: (canvas.width - symSize.width) / 2,
            y: (canvas.height - symSize.height) / 2
        )
        symbol.draw(in: NSRect(origin: origin, size: symSize))
        image.isTemplate = false
        return image
    }

    private func rebuildMenu(state: PortState) {
        menu.removeAllItems()

        let header = disabledItem("PortBar")
        menu.addItem(header)
        let count = Set(state.listeners.map(\.port)).count
        let summary = count == 0
            ? "No dev ports listening"
            : "Dev Ports — \(count) listening"
        menu.addItem(disabledItem(summary))
        menu.addItem(.separator())

        if !state.pinned.isEmpty {
            menu.addItem(disabledItem("Pinned"))
            for port in state.pinned {
                let live = state.listeners.contains(where: { $0.port == port })
                let label = appSettings.label(for: port, fallback: state.tunnelLabels)
                let name = label.isEmpty ? ":\(port)" : "\(label) (:\(port))"
                let mark = live ? "●" : "○"
                let item = disabledItem("\(mark)  \(name)")
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        if state.listeners.isEmpty {
            menu.addItem(disabledItem("No matching listeners"))
        } else {
            menu.addItem(disabledItem("Active Ports"))
            for listener in state.listeners {
                let item = NSMenuItem(title: rowTitle(listener, state: state), action: nil, keyEquivalent: "")
                item.submenu = submenu(for: listener, state: state)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let killByPort = NSMenuItem(title: "Kill Port by Number…", action: #selector(killPortByNumber), keyEquivalent: "")
        killByPort.target = self
        menu.addItem(killByPort)

        let options = NSMenuItem(title: "Options", action: nil, keyEquivalent: "")
        let optionsMenu = NSMenu()
        optionsMenu.addItem(toggleItem(
            title: state.hideSystemPorts ? "✓ Hide macOS System Ports" : "Hide macOS System Ports",
            action: #selector(toggleHideSystemPorts)
        ))
        optionsMenu.addItem(toggleItem(
            title: state.hideAirPlay ? "✓ Hide AirPlay Ports" : "Hide AirPlay Ports",
            action: #selector(toggleHideAirPlay)
        ))
        optionsMenu.addItem(toggleItem(
            title: state.hideSSHForwards ? "✓ Hide SSH Forward Ports" : "Hide SSH Forward Ports",
            action: #selector(toggleHideSSHForwards)
        ))
        optionsMenu.addItem(toggleItem(
            title: state.confirmBeforeKill ? "✓ Confirm Before Killing" : "Confirm Before Killing",
            action: #selector(toggleConfirmKill)
        ))
        optionsMenu.addItem(toggleItem(
            title: state.showPortCount ? "✓ Show Port Count in Menu Bar" : "Show Port Count in Menu Bar",
            action: #selector(toggleShowPortCount)
        ))
        let refresh = NSMenuItem(title: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r")
        refresh.target = self
        optionsMenu.addItem(refresh)
        options.submenu = optionsMenu
        menu.addItem(options)

        let loginTitle = state.loginAtStart ? "✓ Launch PortBar at login" : "Launch PortBar at login"
        let login = NSMenuItem(title: loginTitle, action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit PortBar", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func rowTitle(_ listener: Listener, state: PortState) -> String {
        let label = appSettings.label(for: listener.port, fallback: state.tunnelLabels)
        let framework = listener.framework
        let proc = listener.command
        let named: String
        if !label.isEmpty {
            named = "\(label)  :\(listener.port)"
        } else if framework.caseInsensitiveCompare(proc) == .orderedSame {
            named = ":\(listener.port)  \(framework)"
        } else {
            named = ":\(listener.port)  \(framework) (\(proc))"
        }
        var title = "●  \(named) · PID \(listener.pid)"
        if listener.lanExposed { title += "  [LAN]" }
        if listener.isRoot { title += "  · root" }
        return truncateMenu(title, max: 72)
    }

    private func submenu(for listener: Listener, state: PortState) -> NSMenu {
        let sub = NSMenu()
        let ref = PortRef(port: listener.port, pid: listener.pid)
        sub.addItem(actionItem("Open http://localhost:\(listener.port)", #selector(openPort(_:)), ref))
        sub.addItem(actionItem("Copy URL", #selector(copyURL(_:)), ref))
        sub.addItem(actionItem("Copy Kill Command", #selector(copyKillCommand(_:)), ref))
        sub.addItem(actionItem("Show Command & Path…", #selector(showCommand(_:)), ref))
        let pinned = state.pinned.contains(listener.port)
        sub.addItem(actionItem(pinned ? "Unpin Port" : "Pin Port", #selector(togglePin(_:)), ref))
        sub.addItem(actionItem("Rename Port…", #selector(renamePort(_:)), ref))
        sub.addItem(.separator())
        let term = actionItem("Kill Process (SIGTERM)", #selector(killTerm(_:)), ref)
        let force = actionItem("Force Kill (SIGKILL)", #selector(killForce(_:)), ref)
        term.isEnabled = listener.canKill
        force.isEnabled = listener.canKill
        if !listener.canKill {
            term.title = listener.isRoot ? "Kill Process (owned by root)" : "Kill Process (protected PID)"
            force.isEnabled = false
        }
        sub.addItem(term)
        sub.addItem(force)
        return sub
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func toggleItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func actionItem(_ title: String, _ action: Selector, _ ref: PortRef) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = ref
        return item
    }

    private func listener(from sender: NSMenuItem) -> Listener? {
        guard let ref = sender.representedObject as? PortRef else { return nil }
        return currentState.listeners.first(where: { $0.port == ref.port && $0.pid == ref.pid })
    }

    @objc private func openPort(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? PortRef,
              let url = URL(string: "http://localhost:\(ref.port)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyURL(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? PortRef else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("http://localhost:\(ref.port)", forType: .string)
    }

    @objc private func copyKillCommand(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? PortRef else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("kill -9 \(ref.pid)", forType: .string)
    }

    @objc private func showCommand(_ sender: NSMenuItem) {
        guard let listener = listener(from: sender) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let binds = listener.binds.joined(separator: ", ")
        let body = """
        PID: \(listener.pid)
        User: \(listener.user) (uid \(listener.uid))
        Uptime: \(listener.uptime)
        Bind: \(binds)\(listener.lanExposed ? "  [LAN]" : "")
        cwd: \(listener.cwd.isEmpty ? "(unknown)" : listener.cwd)
        Command: \(listener.args.isEmpty ? listener.command : listener.args)
        """
        alert("Port :\(listener.port)", body)
    }

    @objc private func togglePin(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? PortRef else { return }
        if let idx = appSettings.pinnedPorts.firstIndex(of: ref.port) {
            appSettings.pinnedPorts.remove(at: idx)
        } else {
            appSettings.pinnedPorts.append(ref.port)
            appSettings.pinnedPorts.sort()
        }
        SettingsStore.save(appSettings)
        refreshStatus()
        if menuIsOpen { rebuildMenu(state: currentState) }
    }

    @objc private func renamePort(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? PortRef else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSAlert()
        panel.messageText = "Rename port :\(ref.port)"
        panel.informativeText = "Custom label shown in the menu. Leave blank to clear."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = appSettings.label(for: ref.port)
        panel.accessoryView = field
        panel.addButton(withTitle: "Save")
        panel.addButton(withTitle: "Cancel")
        panel.window.initialFirstResponder = field
        guard panel.runModal() == .alertFirstButtonReturn else { return }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            appSettings.portLabels.removeValue(forKey: String(ref.port))
        } else {
            appSettings.portLabels[String(ref.port)] = trimmed
        }
        SettingsStore.save(appSettings)
        if menuIsOpen { rebuildMenu(state: currentState) }
    }

    @objc private func killTerm(_ sender: NSMenuItem) {
        guard let listener = listener(from: sender) else { return }
        killListener(listener, signal: SIGTERM, force: false)
    }

    @objc private func killForce(_ sender: NSMenuItem) {
        guard let listener = listener(from: sender) else { return }
        killListener(listener, signal: SIGKILL, force: true)
    }

    @objc private func killPortByNumber() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSAlert()
        panel.messageText = "Kill port by number"
        panel.informativeText = "Stops the user process listening on this TCP port."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.placeholderString = "e.g. 3000"
        panel.accessoryView = field
        panel.addButton(withTitle: "Kill")
        panel.addButton(withTitle: "Cancel")
        panel.window.initialFirstResponder = field
        guard panel.runModal() == .alertFirstButtonReturn else { return }
        guard let port = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              port > 0, port < 65536 else {
            alert("Invalid port", "Enter a number between 1 and 65535.")
            return
        }
        let matches = currentState.listeners.filter { $0.port == port }
        guard !matches.isEmpty else {
            alert("Port not found", "Nothing visible is listening on :\(port).")
            return
        }
        for listener in matches {
            killListener(listener, signal: SIGTERM, force: false)
        }
    }

    private func killListener(_ listener: Listener, signal: Int32, force: Bool) {
        guard listener.pid > 1 else {
            alert("Protected process", "PID \(listener.pid) cannot be killed.")
            return
        }
        guard !listener.isRoot else {
            alert("Owned by root", "Port :\(listener.port) is owned by root (PID \(listener.pid)).")
            return
        }
        if appSettings.confirmBeforeKill {
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSAlert()
            panel.messageText = force ? "Force kill PID \(listener.pid)?" : "Stop PID \(listener.pid)?"
            panel.informativeText = "Port :\(listener.port) · \(listener.framework) (\(listener.command))"
            panel.addButton(withTitle: force ? "Force Kill" : "Kill")
            panel.addButton(withTitle: "Cancel")
            guard panel.runModal() == .alertFirstButtonReturn else { return }
        }
        let pid = listener.pid
        queue.async { [weak self] in
            _ = kill(pid_t(pid), signal)
            Thread.sleep(forTimeInterval: 0.35)
            self?.refreshStatus()
        }
    }

    @objc private func toggleHideSystemPorts() {
        appSettings.showSystemPorts.toggle()
        SettingsStore.save(appSettings)
        refreshStatus()
    }

    @objc private func toggleHideAirPlay() {
        appSettings.hideAirPlay.toggle()
        SettingsStore.save(appSettings)
        refreshStatus()
    }

    @objc private func toggleHideSSHForwards() {
        appSettings.hideSSHForwards.toggle()
        SettingsStore.save(appSettings)
        refreshStatus()
    }

    @objc private func toggleConfirmKill() {
        appSettings.confirmBeforeKill.toggle()
        SettingsStore.save(appSettings)
        currentState.confirmBeforeKill = appSettings.confirmBeforeKill
        if menuIsOpen { rebuildMenu(state: currentState) }
        refreshStatus()
    }

    @objc private func toggleShowPortCount() {
        appSettings.showPortCount.toggle()
        SettingsStore.save(appSettings)
        currentState.showPortCount = appSettings.showPortCount
        updateIcon(for: currentState)
        if menuIsOpen { rebuildMenu(state: currentState) }
        refreshStatus()
    }

    @objc private func refreshNow() {
        refreshStatus()
    }

    @objc private func toggleLoginItem() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.setLoginItem(enabled: !self.loginItemEnabled())
            self.refreshStatus()
        }
    }

    private func loginItemEnabled() -> Bool {
        if FileManager.default.fileExists(atPath: barLoginPlistPath) { return true }
        return runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"], timeout: 5).status == 0
    }

    private func setLoginItem(enabled: Bool) {
        if enabled {
            guard FileManager.default.fileExists(atPath: appPath) else {
                DispatchQueue.main.async {
                    self.alert("Launch at login", "Install PortBar to /Applications first.")
                }
                return
            }
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(barLoginLabel)</string>
              <key>ProgramArguments</key>
              <array>
                <string>/usr/bin/open</string>
                <string>-g</string>
                <string>-a</string>
                <string>\(appPath)</string>
              </array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            try? FileManager.default.createDirectory(
                atPath: (barLoginPlistPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try? plist.write(toFile: barLoginPlistPath, atomically: true, encoding: .utf8)
            if runCommand("/bin/launchctl", ["print", "\(launchctlDomain)/\(barLoginLabel)"], timeout: 5).status != 0 {
                _ = runCommand("/bin/launchctl", ["bootstrap", launchctlDomain, barLoginPlistPath], timeout: 5)
            }
        } else {
            _ = runCommand("/bin/launchctl", ["bootout", "\(launchctlDomain)/\(barLoginLabel)"], timeout: 5)
            try? FileManager.default.removeItem(atPath: barLoginPlistPath)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func alert(_ title: String, _ message: String) {
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = message
        panel.runModal()
    }
}

// MARK: - Entry

if !acquireSingleInstanceLock() {
    let panel = NSAlert()
    panel.messageText = "PortBar"
    panel.informativeText = "Another instance is already running."
    panel.runModal()
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
