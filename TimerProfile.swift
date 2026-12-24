import Foundation

enum PowerSource: String, CaseIterable, Codable {
    case adapter = "-c", battery = "-b", ups = "-u"

    var label: String {
        switch self {
        case .adapter: return "Power adapter"
        case .battery: return "Battery"
        case .ups: return "UPS"
        }
    }
}

struct Intervals: Codable, Equatable {
    var display: Int
    var system: Int

    var arguments: [String] { ["displaysleep", String(display), "sleep", String(system)] }
    var valid: Bool { display >= 0 && system >= 0 }
}

/// A selection is a proposal. Never edit either timer until the user decides.
struct TimerEdit {
    enum Choice { case both, selectedOnly, cancel }
    let display: Bool
    let minutes: Int
    let previous: Intervals

    var other: Int { display ? previous.system : previous.display }
    var offerMatch: Bool {
        // Zero means Never, not a shorter duration. Also preserve the warning
        // for a system timer that would sleep the Mac before the display.
        minutes > 0 && other > 0 && (minutes > other || (!display && minutes < other))
    }

    func resolve(_ choice: Choice) -> Intervals? {
        switch choice {
        case .cancel: return nil
        case .both: return Intervals(display: minutes, system: minutes)
        case .selectedOnly:
            return display ? Intervals(display: minutes, system: other)
                           : Intervals(display: other, system: minutes)
        }
    }
}

/// The saved checkbox and the live macOS override are deliberately separate.
/// Keep the override armed across lid cycles. Release it at the system idle
/// deadline, then wait for activity or a reopen before arming it again.
struct LidPolicy {
    enum Action { case acquire, release, none }
    private var wasClosed = false
    private var lastActivity: TimeInterval?

    mutating func action(profile: TimerProfile, sessionActive: Bool, holding: Bool,
                         closed: Bool?, now: TimeInterval, idle: TimeInterval?) -> Action {
        guard sessionActive, profile.wantsLidHold else {
            self = LidPolicy()
            return holding ? .release : .none
        }
        if let closed {
            if wasClosed && !closed { lastActivity = now }
            wasClosed = closed
        }
        // HID idle time can lag behind the lid sensor on wake. Count a reopen
        // as activity, and keep advancing the clock if an idle read fails.
        if let idle, idle.isFinite, idle >= 0 {
            lastActivity = max(lastActivity ?? -.infinity, now - idle)
        }
        if lastActivity == nil { lastActivity = now }
        let minutes = profile.custom.system
        let expired = minutes > 0 && now - (lastActivity ?? now) >= Double(minutes) * 60
        if holding { return expired ? .release : .none }
        // Never arm during a closed-lid maintenance wake or when no lid exists.
        return closed == false && !expired ? .acquire : .none
    }
}

typealias Timers = [PowerSource: Intervals]

/// Don't replace a profile unless we can restore both timers for every source.
func parseTimers(_ output: String) -> Timers? {
    var values: [PowerSource: [String: Int]] = [:]
    var source: PowerSource?
    for line in output.split(whereSeparator: \.isNewline) {
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard let key = fields.first else { continue }
        if fields.last?.hasSuffix(":") == true {
            switch key {
            case "AC": source = .adapter
            case "Battery": source = .battery
            case "UPS": source = .ups
            default: return nil
            }
            if let source { values[source] = [:] }
        } else if let source, key == "sleep" || key == "displaysleep" {
            guard fields.count == 2, let minutes = Int(fields[1]), minutes >= 0 else { return nil }
            values[source]?[String(key)] = minutes
        }
    }
    var timers: Timers = [:]
    for (source, pair) in values {
        guard let display = pair["displaysleep"], let system = pair["sleep"] else { return nil }
        timers[source] = Intervals(display: display, system: system)
    }
    return timers.isEmpty ? nil : timers
}

enum ProfileError: LocalizedError {
    case unreadable, mismatch, recovery, invalid, command(String)
    var errorDescription: String? {
        switch self {
        case .unreadable: return "Could not read the current macOS timers. No settings were changed."
        case .mismatch: return "macOS did not confirm both timers. Reopen the menu to check their values."
        case .recovery: return "The original timers are still saved. Choose Off again to finish restoring them."
        case .invalid: return "The saved timer profile is invalid. No settings were changed."
        case .command(let detail): return detail
        }
    }
}

/// Only this boundary needs real power settings or a writable preferences directory.
struct ProfileIO {
    var read: () -> Timers?
    var sleepDisabled: () -> Bool?
    var write: ([String]) throws -> Void
    var persist: (TimerProfile) throws -> Void

    func setLidHold(_ enabled: Bool) throws {
        try write(["-a", "disablesleep", enabled ? "1" : "0"])
        guard sleepDisabled() == enabled else { throw ProfileError.mismatch }
    }

    func restore(_ original: Timers) throws {
        for source in PowerSource.allCases {
            guard let pair = original[source] else { continue }
            try write([source.rawValue] + pair.arguments)
        }
        guard let saved = read(), original.allSatisfy({ saved[$0.key] == $0.value }) else {
            throw ProfileError.mismatch
        }
    }
}

struct TimerProfile: Codable, Equatable {
    var custom = Intervals(display: 10, system: 30)
    var overrideRequests = false
    // Missing on profiles written before 1.2.4. Never opt users in on upgrade.
    private var stayAwakeWhenLidClosed: Bool?
    var wantsLidHold: Bool { enabled && stayAwakeWhenLidClosed == true }

    mutating func setLidPreference(_ selected: Bool, io: ProfileIO) throws {
        var next = self
        next.stayAwakeWhenLidClosed = selected
        try io.persist(next)
        self = next
    }

    // The snapshot belongs to ONE On → Off cycle. It survives relaunches and updates.
    private(set) var original: Timers?
    var enabled: Bool { original != nil }

    static func load(from url: URL) throws -> TimerProfile {
        guard FileManager.default.fileExists(atPath: url.path) else { return TimerProfile() }
        let profile = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard profile.custom.valid, profile.custom.display <= 1440, profile.custom.system <= 1440,
              profile.original?.isEmpty != true,
              profile.original?.values.allSatisfy(\.valid) != false else { throw ProfileError.invalid }
        return profile
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    func matches(_ timers: Timers?, sleepDisabled: Bool?, lidHeld: Bool = false) -> Bool {
        guard enabled, sleepDisabled == lidHeld, let timers, !timers.isEmpty,
              let original, original.keys.allSatisfy({ timers[$0] != nil }) else { return false }
        return timers.values.allSatisfy { $0 == custom }
    }

    mutating func edit(_ pair: Intervals, io: ProfileIO, lidHeld: Bool = false) throws {
        guard pair.valid, pair.display <= 1440, pair.system <= 1440 else { throw ProfileError.invalid }
        var next = self
        next.custom = pair
        if enabled {
            try activate(next, io: io, lidHeld: lidHeld)
        } else {
            // Off means macOS owns the timers, even while editing presets.
            try io.persist(next)
            self = next
        }
    }

    mutating func turnOn(overrideRequests: Bool, io: ProfileIO) throws {
        var next = self
        next.overrideRequests = overrideRequests
        try activate(next, io: io)
    }

    private mutating func activate(_ proposed: TimerProfile, io: ProfileIO, lidHeld: Bool = false) throws {
        guard let before = io.read(), !before.isEmpty, io.sleepDisabled() != nil else {
            throw ProfileError.unreadable
        }
        var next = proposed
        // If a new source appears while On, also preserve its current timers.
        next.original = (original ?? [:]).merging(before) { saved, _ in saved }
        // Write the recovery snapshot BEFORE the first privileged change. Never
        // enable the old global Stay Awake switch, not even during restoration.
        try io.persist(next)
        do {
            // Editing a timer must not cancel a separately requested lid hold.
            let sleepSwitch = lidHeld ? [] : ["disablesleep", "0"]
            try io.write(["-a"] + next.custom.arguments + sleepSwitch)
            guard next.matches(io.read(), sleepDisabled: io.sleepDisabled(), lidHeld: lidHeld) else {
                throw ProfileError.mismatch
            }
        } catch {
            do {
                if io.read() != before { try io.restore(before) }
                try io.persist(self)
            } catch {
                self = next // Retain the recovery snapshot even if rollback failed.
                throw ProfileError.recovery
            }
            throw error
        }
        self = next
    }

    mutating func turnOff(io: ProfileIO, clearLegacyOverride: Bool = false) throws {
        // Older releases could leave macOS sleep disabled even with no profile.
        // Only clear this machine-wide setting after an explicit confirmation.
        if clearLegacyOverride {
            try io.setLidHold(false)
        }
        guard let original else { return }
        // Keep the snapshot until ALL sources have been verified, so Off is retryable.
        try io.restore(original)
        var off = self
        off.original = nil
        try io.persist(off)
        self = off
    }
}

/// Optional fallback for app assertions. Both deadlines start at the same last
/// input, not when the display blanks. Never act twice within one idle stretch.
struct IdleDeadlines {
    enum Action: String { case display = "displaysleepnow", system = "sleepnow" }
    let started: TimeInterval
    private var lastDisplay: TimeInterval?
    private var lastSystem: TimeInterval?

    init(now: TimeInterval) { started = now }

    mutating func due(profile: TimerProfile, now: TimeInterval, idle: TimeInterval) -> Action? {
        guard profile.enabled, profile.overrideRequests, idle.isFinite, idle >= 0 else { return nil }
        let since = max(started, now - idle)
        let elapsed = now - since
        func ready(_ minutes: Int, _ last: TimeInterval?) -> Bool {
            minutes > 0 && elapsed >= Double(minutes) * 60 && since > (last ?? -.infinity)
        }
        if ready(profile.custom.system, lastSystem) {
            lastSystem = now
            lastDisplay = now
            return .system
        }
        if ready(profile.custom.display, lastDisplay) {
            lastDisplay = now
            return .display
        }
        return nil
    }
}
