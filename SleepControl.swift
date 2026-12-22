import AppKit
import Foundation

// MARK: - Constants

let kBundleID = "com.kgan.sleepcontrol"
let kSudoersPath = "/etc/sudoers.d/sleepcontrol"
let kUser = NSUserName()
let kPresets = [1, 2, 5, 10, 15, 30, 45, 60]
let kRepo = "gank8818-bit/SleepControl"
let kUpdateInterval: TimeInterval = 24 * 60 * 60

// MARK: - Shell

struct Result {
    let status: Int32
    let out: String
    let err: String
    var ok: Bool { status == 0 }
}

@discardableResult
func run(_ path: String, _ args: [String]) -> Result {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return Result(status: -1, out: "", err: "\(error)") }
    // Drain before waiting so a large write can never fill the pipe and deadlock.
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Result(status: p.terminationStatus,
                  out: String(data: outData, encoding: .utf8) ?? "",
                  err: String(data: errData, encoding: .utf8) ?? "")
}

// MARK: - pmset state

struct Timers {
    var ac: [String: Int] = [:]
    var batt: [String: Int] = [:]

    func value(_ key: String) -> Int { ac[key] ?? batt[key] ?? 0 }
    func split(_ key: String) -> Bool { ac[key] != nil && batt[key] != nil && ac[key] != batt[key] }
}

/// Parses `pmset -g custom`, which prints a block per power source.
func parseTimers(_ output: String) -> Timers {
    var t = Timers()
    var section = ""
    for line in output.split(separator: "\n") {
        let fields = line.split(whereSeparator: \.isWhitespace)
        if fields.last?.hasSuffix(":") == true {
            section = fields.first.map(String.init) ?? ""
            continue
        }
        guard fields.count == 2, let v = Int(fields[1]) else { continue }
        let key = String(fields[0])
        if section == "AC" { t.ac[key] = v } else if section == "Battery" { t.batt[key] = v }
    }
    return t
}

func readTimers() -> Timers {
    let r = run("/usr/bin/pmset", ["-g", "custom"])
    return r.ok ? parseTimers(r.out) : Timers()
}

/// The saved timers don't include the global sleep switch or active assertions.
/// A valid `pmset -g` may omit SleepDisabled when it has never been set.
struct LivePower {
    var sleepDisabled = false
    var displayBlockers: String?
    var systemBlockers: String?

    init?(_ output: String) {
        var sawTimer = false
        for line in output.split(separator: "\n") {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard let key = fields.first else { continue }
            if key == "SleepDisabled" {
                guard fields.count == 2, fields[1] == "0" || fields[1] == "1" else { return nil }
                sleepDisabled = fields[1] == "1"
                continue
            }
            guard key == "sleep" || key == "displaysleep", fields.count >= 2,
                  Int(fields[1]) != nil else { continue }
            sawTimer = true
            guard fields.count == 3 else { continue }
            let suffix = fields[2].trimmingCharacters(in: .whitespaces)
            let prefix = key == "sleep" ? "(sleep prevented by " : "(display sleep prevented by "
            guard suffix.hasPrefix(prefix), suffix.hasSuffix(")") else { continue }
            let names = String(suffix.dropFirst(prefix.count).dropLast())
            guard !names.isEmpty else { continue }
            if key == "sleep" { systemBlockers = names } else { displayBlockers = names }
        }
        guard sawTimer else { return nil }
    }

    static func read() -> LivePower? {
        let r = run("/usr/bin/pmset", ["-g"])
        return r.ok ? LivePower(r.out) : nil
    }

    var blockers: [String] {
        var lines: [String] = []
        if let displayBlockers { lines.append("Display held awake by \(displayBlockers)") }
        // powerd normally holds idle sleep while the display is on.
        if let systemBlockers, systemBlockers != "powerd" {
            lines.append("System held awake by \(systemBlockers)")
        }
        return lines
    }
}

struct PowerChange {
    var timers: [(String, Int)] = []
    // nil preserves the user's override, including on display-only changes.
    var disableSleep: Bool?

    var setsSystemTimer: Bool { timers.contains { $0.0 == "sleep" && $0.1 > 0 } }

    var arguments: [String] {
        var args = ["-a"]
        for (key, minutes) in timers { args += [key, String(minutes)] }
        if let disableSleep { args += ["disablesleep", disableSleep ? "1" : "0"] }
        return args
    }

    func matches(_ saved: Timers, _ live: LivePower?) -> Bool {
        if let disableSleep, live?.sleepDisabled != disableSleep { return false }
        let sources = [saved.ac, saved.batt].filter { !$0.isEmpty }
        return timers.allSatisfy { key, value in
            !sources.isEmpty && sources.allSatisfy { $0[key] == value }
        }
    }
}

func isAuthorized() -> Bool {
    run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-g"]).ok
}

/// One admin prompt writes a NOPASSWD rule scoped to this user and /usr/bin/pmset only.
/// visudo validates the drop-in before it can take effect; a malformed file is removed
/// rather than left to break sudo entirely.
func installSudoers() -> Result {
    let rule = "\(kUser) ALL=(root) NOPASSWD: /usr/bin/pmset"
    let sh = "/bin/echo '\(rule)' > \(kSudoersPath)"
        + " && /bin/chmod 440 \(kSudoersPath)"
        + " && /usr/sbin/visudo -cf \(kSudoersPath)"
        + " || (/bin/rm -f \(kSudoersPath); exit 1)"
    return run("/usr/bin/osascript", ["-e", "do shell script \"\(sh)\" with administrator privileges"])
}

func removeSudoers() -> Result {
    let sh = "/bin/rm -f \(kSudoersPath)"
    return run("/usr/bin/osascript", ["-e", "do shell script \"\(sh)\" with administrator privileges"])
}

// MARK: - Login item

var launchAgentPath: String {
    (NSHomeDirectory() as NSString).appendingPathComponent("Library/LaunchAgents/\(kBundleID).plist")
}

func loginItemEnabled() -> Bool { FileManager.default.fileExists(atPath: launchAgentPath) }

func setLoginItem(_ enabled: Bool) {
    let fm = FileManager.default
    if !enabled {
        try? fm.removeItem(atPath: launchAgentPath)
        return
    }
    guard let exe = Bundle.main.executablePath else { return }
    let plist: [String: Any] = [
        "Label": kBundleID,
        "ProgramArguments": [exe],
        "RunAtLoad": true,
    ]
    try? fm.createDirectory(atPath: (launchAgentPath as NSString).deletingLastPathComponent,
                            withIntermediateDirectories: true)
    if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
        try? data.write(to: URL(fileURLWithPath: launchAgentPath))
    }
}

// MARK: - Updates

struct Release {
    let version: String
    let notes: String
    let dmg: URL
    let page: URL
}

var currentVersion: String {
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
}

/// Compares numerically per component, so 1.10 correctly beats 1.9 and a "v" prefix is fine.
func isNewer(_ remote: String, than local: String) -> Bool {
    func parts(_ v: String) -> [Int] {
        v.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            .split(separator: ".")
            .map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    }
    let a = parts(remote), b = parts(local)
    for i in 0 ..< max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}

/// Reads the newest published release from the public GitHub API. Deliberately
/// unauthenticated: the repo is public, so no token has to ship inside a shared app.
func fetchLatestRelease(_ completion: @escaping (Release?, String?) -> Void) {
    guard let url = URL(string: "https://api.github.com/repos/\(kRepo)/releases/latest") else {
        completion(nil, "Bad repository URL."); return
    }
    var request = URLRequest(url: url)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("SleepControl/\(currentVersion)", forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = 20

    URLSession.shared.dataTask(with: request) { data, response, error in
        if let error { completion(nil, error.localizedDescription); return }
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            completion(nil, "No published releases yet."); return
        }
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            completion(nil, "Unexpected response from GitHub."); return
        }
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        guard let name = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".dmg") == true }),
              let link = name["browser_download_url"] as? String,
              let dmg = URL(string: link) else {
            completion(nil, "Release \(tag) has no .dmg attached."); return
        }
        let page = URL(string: (json["html_url"] as? String) ?? "") ?? dmg
        completion(Release(version: tag,
                           notes: (json["body"] as? String) ?? "",
                           dmg: dmg,
                           page: page), nil)
    }.resume()
}

/// Downloads and mounts the release image, then hands the swap to a detached script,
/// because a running app cannot replace its own bundle. Calls back with nil once the
/// script is running (the caller should quit) or a message if anything failed.
func installUpdate(_ release: Release, completion: @escaping (String?) -> Void) {
    var request = URLRequest(url: release.dmg)
    request.setValue("SleepControl/\(currentVersion)", forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = 180

    URLSession.shared.downloadTask(with: request) { tmp, _, error in
        func fail(_ message: String) { DispatchQueue.main.async { completion(message) } }
        if let error { fail(error.localizedDescription); return }
        guard let tmp else { fail("Download failed."); return }

        let fm = FileManager.default
        let dmg = fm.temporaryDirectory.appendingPathComponent("SleepControl-\(release.version).dmg")
        try? fm.removeItem(at: dmg)
        do { try fm.moveItem(at: tmp, to: dmg) } catch {
            fail("Could not save the download: \(error.localizedDescription)"); return
        }

        let mount = fm.temporaryDirectory.appendingPathComponent("SleepControlUpdate-\(UUID().uuidString)")
        let attach = run("/usr/bin/hdiutil",
                         ["attach", dmg.path, "-nobrowse", "-readonly", "-mountpoint", mount.path])
        guard attach.ok else { fail("Could not mount the downloaded disk image."); return }

        let newApp = mount.appendingPathComponent("SleepControl.app")
        // Refuse anything that is not actually this app, rather than overwriting blindly.
        guard Bundle(url: newApp)?.bundleIdentifier == kBundleID else {
            _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"])
            fail("That disk image does not contain SleepControl."); return
        }

        DispatchQueue.main.async { completion(swapInUpdate(newApp: newApp, mount: mount, dmg: dmg)) }
    }.resume()
}

private func swapInUpdate(newApp: URL, mount: URL, dmg: URL) -> String? {
    let dest = Bundle.main.bundleURL
    let fm = FileManager.default
    let script = fm.temporaryDirectory.appendingPathComponent("sleepcontrol-update-\(UUID().uuidString).sh")

    // Staged through .new/.old so a failure at any step leaves a working app behind.
    let body = """
    #!/bin/bash
    pid=\(ProcessInfo.processInfo.processIdentifier)
    while /bin/kill -0 "$pid" 2>/dev/null; do /bin/sleep 0.2; done
    /usr/bin/ditto "\(newApp.path)" "\(dest.path).new" || exit 1
    /bin/rm -rf "\(dest.path).old"
    /bin/mv "\(dest.path)" "\(dest.path).old" || exit 1
    /bin/mv "\(dest.path).new" "\(dest.path)" || { /bin/mv "\(dest.path).old" "\(dest.path)"; exit 1; }
    /bin/rm -rf "\(dest.path).old"
    /usr/bin/hdiutil detach "\(mount.path)" -quiet
    /bin/rm -f "\(dmg.path)"
    /usr/bin/open "\(dest.path)"
    /bin/rm -f "$0"
    """

    do {
        try body.write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    } catch {
        return "Could not stage the updater: \(error.localizedDescription)"
    }

    // ~/Applications and /Applications are both group-writable for admins, so this is the
    // usual path; only an unusual install location needs the authorisation prompt.
    if fm.isWritableFile(atPath: dest.deletingLastPathComponent().path) {
        let launched = run("/bin/bash", ["-c", "nohup \(script.path) >/dev/null 2>&1 &"])
        return launched.ok ? nil : "Could not start the updater."
    }

    let admin = run("/usr/bin/osascript",
                    ["-e", "do shell script \"nohup \(script.path) >/dev/null 2>&1 &\" with administrator privileges"])
    if admin.ok { return nil }
    if admin.err.contains("User canceled") || admin.err.contains("(-128)") { return nil }
    return "Could not start the updater with administrator rights."
}

// MARK: - Menu payload

final class Payload: NSObject {
    let key: String
    let value: Int   // -1 means "prompt for a custom value"
    init(_ key: String, _ value: Int) { self.key = key; self.value = value }
}

func fmt(_ v: Int) -> String { v == 0 ? "Never" : "\(v) min" }

func describe(_ key: String) -> String {
    key == "displaysleep" ? "display sleep" : "system sleep"
}

// MARK: - Controller

final class Controller: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var timers = Timers()
    private var authorized = false
    private var live: LivePower?
    private var updateTimer: Timer?
    private var updating = false

    override init() {
        super.init()
        menu.delegate = self
        statusItem.menu = menu
        refresh()
        startUpdateChecks()
    }

    // MARK: State

    private func refresh() {
        timers = readTimers()
        authorized = isAuthorized()
        live = LivePower.read()
        guard let live else {
            statusItem.button?.image = NSImage(systemSymbolName: "questionmark.circle",
                                               accessibilityDescription: "Sleep status unavailable")
            statusItem.button?.toolTip = "Could not read sleep status. Reopen the menu to retry."
            return
        }
        let image = Controller.menuBarIcon(live.sleepDisabled ? "MenuBarZ" : "MenuBarZSlash")
        let state = live.sleepDisabled ? "Stay Awake is on: system sleep paused" : "Stay Awake is off"
        image?.accessibilityDescription = state
        statusItem.button?.image = image
        statusItem.button?.toolTip = ([state, header("Display Sleep", "displaysleep"),
                                       header("System Sleep", "sleep")] + live.blockers).joined(separator: "\n")
    }

    private static var iconCache: [String: NSImage] = [:]

    /// Bundled template art, scaled to menu bar height. The source PNGs are 34px tall, so an
    /// exact (unrounded) 17pt height lands 1:1 on a 2x display. Falls back to an SF Symbol if
    /// the resource is missing, so a stripped bundle still shows something clickable.
    private static func menuBarIcon(_ name: String) -> NSImage? {
        if let cached = iconCache[name] { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url), image.size.height > 0 else {
            let fallback = NSImage(systemSymbolName: name == "MenuBarZ" ? "moon.zzz.fill" : "cup.and.saucer.fill",
                                   accessibilityDescription: nil)
            fallback?.isTemplate = true
            return fallback
        }
        let height: CGFloat = 17
        image.size = NSSize(width: image.size.width / image.size.height * height, height: height)
        image.isTemplate = true
        iconCache[name] = image
        return image
    }

    private func header(_ label: String, _ key: String) -> String {
        guard let value = timers.ac[key] ?? timers.batt[key] else { return "\(label): Unavailable" }
        let paused = key == "sleep" && live?.sleepDisabled == true ? " (paused)" : ""
        guard timers.split(key) else { return "\(label): \(fmt(value))\(paused)" }
        return "\(label): \(fmt(value)) (AC) / \(fmt(timers.batt[key] ?? 0)) (Batt)\(paused)"
    }

    // MARK: Menu construction

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()

        if let live {
            if authorized {
                let toggle = add(menu, "Stay Awake (Idle & Lid Closed)", #selector(toggleStayAwake))
                toggle.state = live.sleepDisabled ? .on : .off
            } else if live.sleepDisabled {
                addDisabled(menu, "Stay Awake is on: system sleep paused")
            }
            for line in live.blockers { addDisabled(menu, line) }
        } else {
            addDisabled(menu, "Sleep status unavailable — reopen to retry")
        }

        guard authorized else {
            add(menu, "Set Up Permissions…", #selector(setupPermissions))
            menu.addItem(.separator())
            addDisabled(menu, "Changing sleep settings needs root.")
            addDisabled(menu, "This grants passwordless pmset once.")
            menu.addItem(.separator())
            addFooter(menu)
            return
        }

        menu.addItem(.separator())

        addDisabled(menu, header("Display Sleep", "displaysleep"))
        addControls(menu, key: "displaysleep")

        menu.addItem(.separator())

        let system = NSMenuItem(title: header("System Sleep", "sleep"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        addControls(submenu, key: "sleep")
        system.submenu = submenu
        menu.addItem(system)

        menu.addItem(.separator())
        addFooter(menu)
    }

    private func addControls(_ menu: NSMenu, key: String) {
        let current = timers.value(key)

        for preset in kPresets {
            let item = NSMenuItem(title: fmt(preset), action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.state = current == preset ? .on : .off
            item.indentationLevel = 1
            item.representedObject = Payload(key, preset)
            menu.addItem(item)
        }

        let never = NSMenuItem(title: "Never", action: #selector(choose(_:)), keyEquivalent: "")
        never.target = self
        never.state = current == 0 ? .on : .off
        never.indentationLevel = 1
        never.representedObject = Payload(key, 0)
        menu.addItem(never)

        let custom = NSMenuItem(title: "Custom…", action: #selector(choose(_:)), keyEquivalent: "")
        custom.target = self
        custom.indentationLevel = 1
        // A value outside the preset list is still the active setting; show that it is.
        custom.state = (current != 0 && !kPresets.contains(current)) ? .on : .off
        custom.representedObject = Payload(key, -1)
        menu.addItem(custom)
    }

    private func addFooter(_ menu: NSMenu) {
        let login = add(menu, "Launch at Login", #selector(toggleLoginItem))
        login.state = loginItemEnabled() ? .on : .off

        let check = add(menu, updating ? "Updating…" : "Check for Updates…", #selector(checkForUpdatesFromMenu))
        check.isEnabled = !updating

        if authorized {
            add(menu, "Revoke Permissions…", #selector(revokePermissions))
        }

        menu.addItem(.separator())
        let quit = add(menu, "Quit SleepControl", #selector(quit))
        quit.keyEquivalent = "q"
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func addDisabled(_ menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    // MARK: Actions

    @objc private func toggleStayAwake() {
        guard let live else { return }
        save(PowerChange(disableSleep: !live.sleepDisabled))
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? Payload else { return }
        if p.value < 0 {
            guard let custom = promptForCustom(p.key) else { return }
            apply(p.key, custom)
        } else {
            apply(p.key, p.value)
        }
    }

    @objc private func setupPermissions() {
        let r = installSudoers()
        refresh()
        if authorized { return }
        // osascript exits 1 when the user cancels the auth dialog; that is not a failure worth an alert.
        if r.err.contains("User canceled") || r.err.contains("(-128)") { return }
        alert("Could not set up permissions",
              r.err.isEmpty ? "The sudoers rule was not installed." : r.err,
              style: .warning)
    }

    @objc private func revokePermissions() {
        let confirm = NSAlert()
        confirm.messageText = "Revoke passwordless pmset?"
        confirm.informativeText = "Removes \(kSudoersPath). Sleep settings you already applied stay as they are — you just won't be able to change them from this menu until you set permissions up again."
        confirm.addButton(withTitle: "Revoke")
        confirm.addButton(withTitle: "Cancel")
        guard present(confirm) == .alertFirstButtonReturn else { return }
        _ = removeSudoers()
        refresh()
    }

    @objc private func toggleLoginItem() {
        let enabling = !loginItemEnabled()
        setLoginItem(enabling)
        if enabling {
            alert("Launch at Login enabled",
                  "SleepControl will start automatically at your next login. macOS may ask you to approve it under System Settings → General → Login Items.",
                  style: .informational)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    /// Runs a modal so that it is actually visible.
    ///
    /// An accessory app that is not frontmost cannot raise one: macOS 14 restricted
    /// activation, so the modal call returns immediately without ever drawing a window.
    /// That bites any alert raised from an async callback such as an update check, though
    /// not one raised straight from a menu click, which is briefly active. Becoming a
    /// regular app for the duration restores activation rights, and dropping back to
    /// accessory afterwards keeps a Dock icon from lingering.
    @discardableResult
    private func present(_ a: NSAlert) -> NSApplication.ModalResponse {
        let wasAccessory = NSApp.activationPolicy() == .accessory
        if wasAccessory { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        defer { if wasAccessory { NSApp.setActivationPolicy(.accessory) } }
        return a.runModal()
    }

    // MARK: Updates

    private func startUpdateChecks() {
        // A short delay keeps launch snappy and gives the network a moment after login.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkForUpdates(userInitiated: false)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: kUpdateInterval, repeats: true) { [weak self] _ in
            self?.checkForUpdates(userInitiated: false)
        }
    }

    @objc private func checkForUpdatesFromMenu() { checkForUpdates(userInitiated: true) }

    private func checkForUpdates(userInitiated: Bool) {
        guard !updating else { return }
        fetchLatestRelease { [weak self] release, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let release else {
                    // Background checks stay silent; only an explicit check reports problems.
                    if userInitiated {
                        self.alert("Could not check for updates", error ?? "Unknown error.", style: .warning)
                    }
                    return
                }
                guard isNewer(release.version, than: currentVersion) else {
                    if userInitiated {
                        self.alert("You're up to date",
                                   "SleepControl \(currentVersion) is the latest version.",
                                   style: .informational)
                    }
                    return
                }
                self.offerUpdate(release)
            }
        }
    }

    private func offerUpdate(_ release: Release) {
        let a = NSAlert()
        a.messageText = "SleepControl \(release.version) is available"
        a.informativeText = release.notes.isEmpty
            ? "You have \(currentVersion). Update now?"
            : String(release.notes.prefix(600))
        a.addButton(withTitle: "Update Now")
        a.addButton(withTitle: "Release Notes")
        a.addButton(withTitle: "Later")

        switch present(a) {
        case .alertFirstButtonReturn:
            updating = true
            statusItem.button?.appearsDisabled = true
            installUpdate(release) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.updating = false
                    self.statusItem.button?.appearsDisabled = false
                    self.alert("Update failed", error, style: .warning)
                } else {
                    // The detached helper waits for this process to exit, then relaunches.
                    NSApp.terminate(nil)
                }
            }
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(release.page)
        default:
            break
        }
    }

    // MARK: Writing

    private func inverted(display: Int, system: Int) -> Bool {
        // 0 means "never", i.e. infinitely far away, so it can never be the shorter timer.
        display != 0 && system != 0 && system < display
    }

    /// pmset expects idle system sleep to be at or above display sleep (0 = never = infinite).
    /// Rather than write a pair macOS will complain about, offer to move the other timer too.
    private func apply(_ key: String, _ value: Int) {
        var change = PowerChange(timers: [(key, value)])

        let display = key == "displaysleep" ? value : timers.value("displaysleep")
        let system = key == "sleep" ? value : timers.value("sleep")

        // Apple ships this Mac with sleep=1 below displaysleep=30, so the pair is often already
        // inverted before the app touches anything. Only speak up when *this* change causes it.
        let wasInverted = inverted(display: timers.value("displaysleep"), system: timers.value("sleep"))
        let willBeInverted = inverted(display: display, system: system)

        if willBeInverted, !wasInverted {
            let a = NSAlert()
            a.messageText = "Sleep timers conflict"
            a.informativeText = "System sleep (\(fmt(system))) is shorter than display sleep (\(fmt(display))). macOS expects system sleep to be at or above display sleep, and will warn about this combination."
            a.addButton(withTitle: "Adjust Both to \(fmt(value))")
            a.addButton(withTitle: "Set Anyway")
            a.addButton(withTitle: "Cancel")
            switch present(a) {
            case .alertFirstButtonReturn:
                change.timers.append((key == "displaysleep" ? "sleep" : "displaysleep", value))
            case .alertSecondButtonReturn:
                break
            default:
                return
            }
        }

        // Check the final pair, including Adjust Both, before making any writes.
        if change.setsSystemTimer {
            guard let current = LivePower.read() else {
                alert("Could not check Stay Awake", "No settings were changed. Reopen the menu and try again.", style: .warning)
                return
            }
            if current.sleepDisabled {
                let a = NSAlert()
                a.messageText = "Turn off Stay Awake?"
                a.informativeText = "Stay Awake blocks system sleep even with the lid open. Turn it off to use the \(fmt(value)) timer and allow sleep when the lid closes."
                a.addButton(withTitle: "Turn Off & Set Timer")
                a.addButton(withTitle: "Save Timer Paused")
                a.addButton(withTitle: "Cancel")
                switch present(a) {
                case .alertFirstButtonReturn: change.disableSleep = false
                case .alertSecondButtonReturn: break
                default: return
                }
            }
        }
        save(change)
    }

    private func save(_ change: PowerChange) {
        let r = run("/usr/bin/sudo", ["-n", "/usr/bin/pmset"] + change.arguments)
        refresh()
        guard r.ok else {
            alert("Could not change sleep settings",
                  r.err.isEmpty ? "pmset exited with status \(r.status)." : r.err, style: .warning)
            return
        }
        guard change.matches(timers, live) else {
            alert("Could not verify sleep settings",
                  "macOS did not report the requested settings. Reopen the menu to check the current values.", style: .warning)
            return
        }
        if let app = live?.displayBlockers,
           change.disableSleep == false || change.timers.contains(where: { $0.1 > 0 }) {
            alert("\(app) is keeping the display awake",
                  "Your settings were saved, but this can also delay system sleep. Try leaving full screen, stopping playback, or quitting the app. Reopen the menu to check again.", style: .informational)
        }
    }

    private func promptForCustom(_ key: String) -> Int? {
        let a = NSAlert()
        a.messageText = "Custom \(describe(key)) interval"
        a.informativeText = "Minutes of idle time before \(describe(key)). Use 0 for never."
        a.addButton(withTitle: "Set")
        a.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = "\(timers.value(key))"
        a.accessoryView = field

        a.window.initialFirstResponder = field

        guard present(a) == .alertFirstButtonReturn else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let v = Int(text), v >= 0, v <= 1440 else {
            alert("Not a valid interval", "Enter a whole number of minutes between 0 and 1440.", style: .warning)
            return nil
        }
        return v
    }

    private func alert(_ title: String, _ body: String, style: NSAlert.Style) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.alertStyle = style
        a.addButton(withTitle: "OK")
        present(a)
    }
}

// MARK: - Entry point

#if !TESTING
@main
enum SleepControlApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = Controller()
        withExtendedLifetime(controller) {
            app.run()
        }
    }
}
#endif
