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

    func matches(_ timers: Timers?, sleepDisabled: Bool?) -> Bool {
        guard enabled, sleepDisabled == false, let timers, !timers.isEmpty,
              let original, original.keys.allSatisfy({ timers[$0] != nil }) else { return false }
        return timers.values.allSatisfy { $0 == custom }
    }

    mutating func edit(_ pair: Intervals, io: ProfileIO) throws {
        guard pair.valid, pair.display <= 1440, pair.system <= 1440 else { throw ProfileError.invalid }
        var next = self
        next.custom = pair
        if enabled {
            try activate(next, io: io)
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

    private mutating func activate(_ proposed: TimerProfile, io: ProfileIO) throws {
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
            try io.write(["-a"] + next.custom.arguments + ["disablesleep", "0"])
            guard next.matches(io.read(), sleepDisabled: io.sleepDisabled()) else { throw ProfileError.mismatch }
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
            try io.write(["-a", "disablesleep", "0"])
            guard io.sleepDisabled() == false else { throw ProfileError.mismatch }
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
