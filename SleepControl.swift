import AppKit
import Foundation
import IOKit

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

func readTimers() -> Timers? {
    let r = run("/usr/bin/pmset", ["-g", "custom"])
    return r.ok ? parseTimers(r.out) : nil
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

private let profileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("SleepControl/Timers.json")

func writePower(_ arguments: [String]) throws {
    let r = run("/usr/bin/sudo", ["-n", "/usr/bin/pmset"] + arguments)
    guard r.ok else {
        throw ProfileError.command(r.err.isEmpty ? "pmset exited with status \(r.status)." : r.err)
    }
}

private let profileIO = ProfileIO(read: readTimers, sleepDisabled: { LivePower.read()?.sleepDisabled },
                                  write: writePower, persist: { try $0.save(to: profileURL) })

/// Read the elapsed time only, not keystrokes or mouse events.
func idleSeconds() -> TimeInterval? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }
    let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)
    guard let nanoseconds = value?.takeRetainedValue() as? NSNumber else { return nil }
    return nanoseconds.doubleValue / 1_000_000_000
}

func lidClosed() -> Bool? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }
    let state = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return (state?.takeRetainedValue() as? NSNumber)?.boolValue
}

/// The pmset override outlives the app. Start a separate reader BEFORE enabling
/// it. EOF (including a parent crash) clears the override. No user input or
/// executable paths are interpolated into the command.
final class LidWatchdog {
    private let pipe = Pipe()
    private let child = Process()
    var running: Bool { child.isRunning }

    init(cleanup: [String] = ["/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]) throws {
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "read -r unused || exec \"$@\"", "SleepControl-lid"] + cleanup
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
    }

    @discardableResult
    func release() -> Int32 {
        try? pipe.fileHandleForWriting.close()
        child.waitUntilExit()
        return child.terminationStatus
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
    private var profile = TimerProfile()
    private var profileError: String?
    private var timers: Timers?
    private var lidPolicy = LidPolicy()
    private var lidError: String?
    private var lidWatchdog: LidWatchdog?
    private var holdingLid = false
    private var deadlineTimer: Timer?
    private var deadlines = IdleDeadlines(now: ProcessInfo.processInfo.systemUptime)
    private var sessionActive = true
    private var authorized = false
    private var live: LivePower?
    private var updateTimer: Timer?
    private var updating = false

    override init() {
        super.init()
        menu.delegate = self
        statusItem.menu = menu
        do { profile = try TimerProfile.load(from: profileURL) }
        catch { profileError = error.localizedDescription }
        NotificationCenter.default.addObserver(self, selector: #selector(cleanUpLid),
                                               name: NSApplication.willTerminateNotification, object: nil)
        let notifications = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidResignActiveNotification,
                      NSWorkspace.sessionDidBecomeActiveNotification] {
            notifications.addObserver(self, selector: #selector(sessionChanged(_:)), name: event, object: nil)
        }
        refresh()
        resetDeadlines()
        startUpdateChecks()
    }

    // MARK: State

    private func refresh() {
        timers = readTimers()
        authorized = isAuthorized()
        live = LivePower.read()
        let on = profile.enabled
        let mismatch = on && !profile.matches(timers, sleepDisabled: live?.sleepDisabled, lidHeld: holdingLid)
        let state = profileError != nil ? "?" : mismatch ? "On !" : on ? "On" : "Off"
        let image = Controller.menuBarIcon(on ? "MenuBarZ" : "MenuBarZSlash")
        image?.accessibilityDescription = "SleepControl"
        statusItem.button?.image = image
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.title = " \(state)"
        var summary = ["SleepControl \(state)"]
        if let profileError { summary.append(profileError) }
        else if mismatch { summary.append("Settings changed — choose On to reapply") }
        else if on { summary.append(timerSummary(profile.custom)) }
        else { summary.append("Using macOS settings") }
        if profile.wantsLidHold { summary.append("Stay Awake When Lid Closed: On") }
        if let lidError { summary.append(lidError) }
        summary += live?.blockers ?? []
        statusItem.button?.toolTip = summary.joined(separator: "\n")
    }

    private func timerSummary(_ pair: Intervals) -> String {
        "Display: \(fmt(pair.display))  •  System: \(fmt(pair.system))"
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

    // MARK: Menu construction

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        if let profileError {
            addDisabled(menu, "Could not load saved timers")
            addDisabled(menu, profileError)
            menu.addItem(.separator())
            addFooter(menu)
            return
        }
        let on = add(menu, "On — Use SleepControl Timers", #selector(turnOn))
        let off = add(menu, "Off — Use macOS Settings", #selector(turnOff))
        on.state = profile.enabled ? .on : .off
        off.state = profile.enabled ? .off : .on
        if profile.enabled {
            if !profile.matches(timers, sleepDisabled: live?.sleepDisabled, lidHeld: holdingLid) {
                addDisabled(menu, "Settings changed — choose On to reapply")
            }
        } else if let timers {
            for source in PowerSource.allCases {
                guard let pair = timers[source] else { continue }
                addDisabled(menu, "\(source.label) · \(timerSummary(pair))")
            }
        }
        menu.addItem(.separator())
        if profile.wantsLidHold || holdingLid || lidClosed() != nil {
            if profile.enabled {
                let lid = add(menu, "Stay Awake When Lid Closed", #selector(toggleLid))
                lid.state = profile.wantsLidHold ? .on : .off
            } else {
                addDisabled(menu, "Stay Awake When Lid Closed · requires On")
            }
            if let lidError {
                addDisabled(menu, lidError)
            } else if profile.wantsLidHold {
                addDisabled(menu, profile.custom.system == 0 ? "Every lid close · no idle limit" :
                            "Every lid close · sleep after \(fmt(profile.custom.system)) idle")
            }
            menu.addItem(.separator())
        }
        if !profile.enabled { addDisabled(menu, "Saved timers · apply when On") }
        addTimerMenu(menu, title: "Display Off", key: "displaysleep", value: profile.custom.display)
        addTimerMenu(menu, title: "System Sleep", key: "sleep", value: profile.custom.system)

        if let live {
            if live.sleepDisabled && !holdingLid { addDisabled(menu, "System sleep disabled — choose On or Off to clear") }
            for line in live.blockers { addDisabled(menu, line) }
        } else {
            addDisabled(menu, "Sleep status unavailable — reopen to retry")
        }
        if profile.enabled {
            let enforce = add(menu, "Ignore App Sleep Delays", #selector(toggleEnforcement))
            enforce.state = profile.overrideRequests ? .on : .off
        }
        menu.addItem(.separator())
        if !authorized { add(menu, "Set Up Permissions…", #selector(setupPermissions)) }
        addFooter(menu)
    }

    private func addTimerMenu(_ parent: NSMenu, title: String, key: String, value current: Int) {
        let item = NSMenuItem(title: "\(title): \(fmt(current))", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        item.submenu = menu
        parent.addItem(item)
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

    private func ensurePermission() -> Bool {
        if !isAuthorized() { setupPermissions() }
        return isAuthorized()
    }

    @objc private func toggleLid() {
        if profile.wantsLidHold {
            performChange {
                try endLidHold()
                try profile.setLidPreference(false, io: profileIO)
            }
            return
        }
        guard profile.enabled, ensurePermission() else { return }
        guard let live = LivePower.read(), profile.matches(readTimers(), sleepDisabled: live.sleepDisabled) else {
            alert("Choose On first", "Reapply your timers before enabling closed-lid operation.", style: .warning)
            return
        }
        let a = NSAlert()
        a.messageText = "Stay awake every time you close the lid?"
        let limit = profile.custom.system == 0 ? "System Sleep is set to Never." :
                    "Your \(fmt(profile.custom.system)) System Sleep timer still applies."
        a.informativeText = "This stays checked until you turn it off. \(limit) Keep the Mac ventilated and select Off before putting it in a bag."
        a.addButton(withTitle: "Stay Awake")
        a.addButton(withTitle: "Cancel")
        guard present(a) == .alertFirstButtonReturn else { return }
        performChange { try profile.setLidPreference(true, io: profileIO) }
    }

    private func beginLidHold() throws {
        guard !holdingLid, lidClosed() == false,
              try TimerProfile.load(from: profileURL) == profile,
              profile.matches(readTimers(), sleepDisabled: profileIO.sleepDisabled()) else {
            throw ProfileError.mismatch
        }
        let watchdog = try LidWatchdog()
        lidWatchdog = watchdog
        holdingLid = true
        do {
            try profileIO.setLidHold(true)
            guard watchdog.running else { throw ProfileError.recovery }
        } catch {
            try endLidHold()
            throw error
        }
    }

    private func endLidHold() throws {
        guard holdingLid else { return }
        let watchdog = lidWatchdog
        lidWatchdog = nil
        watchdog?.release()
        // Verify the watchdog's write and retry directly if necessary.
        if profileIO.sleepDisabled() != false { try profileIO.setLidHold(false) }
        holdingLid = false
    }

    @objc private func cleanUpLid() { try? endLidHold() }

    @objc private func turnOn() {
        guard !holdingLid, ensurePermission() else { return }
        let current = LivePower.read()
        var enforce = profile.overrideRequests
        if current?.sleepDisabled == true || current?.blockers.isEmpty == false || enforce {
            let a = NSAlert()
            a.messageText = "Use SleepControl timers?"
            var lines = [timerSummary(profile.custom)]
            if current?.sleepDisabled == true { lines.append("This will turn off the previous Stay Awake setting.") }
            lines += current?.blockers ?? []
            lines.append("Ignore app delays to follow the timers even during playback. This can interrupt calls, downloads or other work.")
            a.informativeText = lines.joined(separator: "\n\n")
            let checkbox = NSButton(checkboxWithTitle: "Ignore App Sleep Delays", target: nil, action: nil)
            checkbox.state = enforce ? .on : .off
            checkbox.sizeToFit()
            a.accessoryView = checkbox
            a.addButton(withTitle: "Turn On")
            a.addButton(withTitle: "Cancel")
            guard present(a) == .alertFirstButtonReturn else { return }
            enforce = checkbox.state == .on
        }
        performChange { try profile.turnOn(overrideRequests: enforce, io: profileIO) }
    }

    @objc private func turnOff() {
        let clear = !holdingLid && LivePower.read()?.sleepDisabled == true
        guard profile.enabled || clear else { return }
        if clear {
            let a = NSAlert()
            a.messageText = "Allow macOS to sleep?"
            a.informativeText = "Stay Awake is blocking normal sleep. Turning it off lets macOS use its own timers."
            a.addButton(withTitle: "Use macOS Settings")
            a.addButton(withTitle: "Cancel")
            guard present(a) == .alertFirstButtonReturn else { return }
        }
        guard ensurePermission() else { return }
        performChange {
            try endLidHold()
            try profile.turnOff(io: profileIO, clearLegacyOverride: clear)
        }
    }

    @objc private func toggleEnforcement() {
        var next = profile
        next.overrideRequests.toggle()
        if next.overrideRequests {
            let a = NSAlert()
            a.messageText = "Ignore app sleep delays?"
            a.informativeText = "While SleepControl is On and running, it will request display and system sleep after the selected periods of inactivity, even during playback. This can interrupt calls or downloads."
            a.addButton(withTitle: "Follow Timers Anyway")
            a.addButton(withTitle: "Cancel")
            guard present(a) == .alertFirstButtonReturn else { return }
        }
        performChange {
            try profileIO.persist(next)
            profile = next
        }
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
        confirm.informativeText = "This turns SleepControl off and restores your macOS timers before removing permission to change power settings."
        confirm.addButton(withTitle: "Revoke")
        confirm.addButton(withTitle: "Cancel")
        guard present(confirm) == .alertFirstButtonReturn else { return }
        if profile.enabled {
            turnOff()
            guard !profile.enabled else { return }
        }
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

    private func performChange(_ work: () throws -> Void) {
        do { try work() }
        catch { alert("Could not change sleep settings", error.localizedDescription, style: .warning) }
        refresh()
        resetDeadlines()
    }

    private func apply(_ key: String, _ value: Int) {
        let edit = TimerEdit(display: key == "displaysleep", minutes: value, previous: profile.custom)
        var choice = TimerEdit.Choice.selectedOnly
        if edit.offerMatch {
            let other = edit.display ? "System Sleep" : "Display Off"
            let selected = edit.display ? "Display Off" : "System Sleep"
            let a = NSAlert()
            a.messageText = "Set \(other) to \(fmt(value)) too?"
            a.informativeText = "\(selected) will be \(fmt(value)). \(other) is currently \(fmt(edit.other))."
            if (edit.display && value > edit.other) || (!edit.display && value < edit.other) {
                a.informativeText += " System sleep also turns off the screen."
            }
            a.addButton(withTitle: "Set Both to \(fmt(value))")
            a.addButton(withTitle: "Change Only \(selected)")
            a.addButton(withTitle: "Cancel")
            switch present(a) {
            case .alertFirstButtonReturn: choice = .both
            case .alertSecondButtonReturn: choice = .selectedOnly
            default: choice = .cancel
            }
        } else if (edit.display && value == 0 && edit.other > 0) || (!edit.display && value > 0 && edit.other == 0) {
            let a = NSAlert()
            a.messageText = "System sleep also turns off the display"
            a.informativeText = "Display Off is set to Never, but the screen still goes dark when the Mac sleeps."
            a.addButton(withTitle: "Keep Both Times")
            a.addButton(withTitle: "Cancel")
            guard present(a) == .alertFirstButtonReturn else { return }
        }
        guard let pair = edit.resolve(choice), !profile.enabled || ensurePermission() else { return }
        performChange { try profile.edit(pair, io: profileIO, lidHeld: holdingLid) }
    }

    // Native idle timers normally suffice. Only explicitly opted-in users get
    // direct sleep requests when other apps keep the display or system awake.
    @objc private func sessionChanged(_ note: Notification) {
        if note.name == NSWorkspace.sessionDidResignActiveNotification {
            sessionActive = false
            cleanUpLid()
        }
        if note.name == NSWorkspace.sessionDidBecomeActiveNotification { sessionActive = true }
        resetDeadlines()
    }

    private func resetDeadlines() {
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        lidError = nil
        if !profile.wantsLidHold { lidPolicy = LidPolicy() }
        let enforce = profile.overrideRequests && (profile.custom.display > 0 || profile.custom.system > 0)
        guard holdingLid || (sessionActive && profile.enabled && (enforce || profile.wantsLidHold)) else { return }
        deadlines = IdleDeadlines(now: ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkDeadlines()
        }
        // A menu left open must not postpone the expiration of a lid hold.
        RunLoop.main.add(timer, forMode: .common)
        deadlineTimer = timer
        // Arm before the next close, including immediately after launch or wake.
        if profile.wantsLidHold || holdingLid { checkDeadlines() }
    }

    private func checkDeadlines() {
        let now = ProcessInfo.processInfo.systemUptime
        let idle = idleSeconds()
        if profile.wantsLidHold || holdingLid {
            let action = lidPolicy.action(profile: profile, sessionActive: sessionActive,
                                          holding: holdingLid, closed: lidClosed(), now: now, idle: idle)
            do {
                if holdingLid && lidWatchdog?.running != true {
                    try endLidHold()
                    refresh()
                } else if action == .release {
                    try endLidHold()
                    refresh()
                } else if action == .acquire && lidError == nil {
                    try beginLidHold()
                    refresh()
                }
            } catch {
                // Do not retry a failed privileged write every two seconds. Leave
                // the user's preference intact and show how to recover instead.
                lidError = holdingLid ? "Could not release sleep override — choose Off to retry" :
                                        "Lid hold unavailable — choose On to retry"
                refresh()
                if holdingLid {
                    deadlineTimer?.invalidate()
                    alert("Could not end the lid hold", "Choose Off to retry. \(error.localizedDescription)", style: .warning)
                }
                return
            }
        }
        guard sessionActive, let idle,
              let action = deadlines.due(profile: profile, now: now, idle: idle),
              (try? TimerProfile.load(from: profileURL)) == profile,
              profile.matches(readTimers(), sleepDisabled: LivePower.read()?.sleepDisabled, lidHeld: holdingLid) else { return }
        if action == .display && CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return }
        // Input may have arrived while querying pmset. Fail closed on missing data.
        guard let latest = idleSeconds(), latest >= idle else { return }
        do { try writePower([action.rawValue]) }
        catch {
            if !profile.wantsLidHold && !holdingLid { deadlineTimer?.invalidate() }
            alert("Could not follow idle timers", error.localizedDescription, style: .warning)
        }
    }

    private func promptForCustom(_ key: String) -> Int? {
        let a = NSAlert()
        a.messageText = "Custom \(describe(key)) interval"
        a.informativeText = "Minutes of idle time before \(describe(key)). Use 0 for never."
        a.addButton(withTitle: "Set")
        a.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = String(key == "displaysleep" ? profile.custom.display : profile.custom.system)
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
