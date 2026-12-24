import Foundation

/// Fake the privileged boundary; no test writes to pmset or starts AppKit.
final class FakeMac {
    var timers: Timers?
    var disabled: Bool? = false
    var saved = TimerProfile()
    var commands: [[String]] = []
    var failOn: String?
    var skipWrite = false
    var failSave = false

    init(_ timers: Timers?) { self.timers = timers }

    var io: ProfileIO {
        ProfileIO(read: { self.timers }, sleepDisabled: { self.disabled }, write: { args in
            self.commands.append(args)
            if args.count == 3 && args[1] == "disablesleep" {
                if !self.skipWrite { self.disabled = args[2] == "1" }
                return
            }
            precondition(self.saved.original != nil, "snapshot must precede any changes")
            precondition(args[1] == "displaysleep" && args[3] == "sleep")
            if args[0] == self.failOn { throw ProfileError.command("simulated failure") }
            if self.skipWrite { return }
            let pair = Intervals(display: Int(args[2])!, system: Int(args[4])!)
            if args[0] == "-a" {
                if args.count == 5 { precondition(self.disabled == true) }
                else {
                    precondition(Array(args.dropFirst(5)) == ["disablesleep", "0"])
                    self.disabled = false
                }
                self.timers = self.timers?.mapValues { _ in pair }
            } else {
                precondition(args.count == 5)
                self.timers?[PowerSource(rawValue: args[0])!] = pair
            }
        }, persist: { next in
            if self.failSave { throw ProfileError.invalid }
            self.saved = next
        })
    }
}

func expectFailure(_ work: () throws -> Void) {
    do { try work(); fatalError("expected a failure") } catch { }
}

@main
struct SleepControlTests {
    static func main() throws {
        let paused = LivePower("""
            System-wide power settings:
             SleepDisabled\t\t1
            Currently in use:
             sleep                30 (sleep prevented by powerd)
             displaysleep         10 (display sleep prevented by Music Player)
            """)!
        precondition(paused.sleepDisabled)
        precondition(paused.blockers == ["Display held awake by Music Player"])
        let enabled = LivePower("SleepDisabled  0\n sleep 30\n displaysleep 10")!
        precondition(!enabled.sleepDisabled && enabled.blockers.isEmpty)
        let unset = LivePower("sleep 30 (sleep prevented by backupd, caffeinate)\ndisplaysleep 10")!
        precondition(!unset.sleepDisabled && unset.systemBlockers == "backupd, caffeinate")
        precondition(LivePower("SleepDisabled ?\nsleep 30") == nil)
        precondition(LivePower("") == nil)
        let original = parseTimers("""
            Battery Power:\t
             sleep\t1
             displaysleep   2
             Sleep On Power Button 1
            AC Power:
             sleep 0
             displaysleep 20
            UPS Power:
             displaysleep 7
             sleep 45
            """)!
        precondition(original[.adapter] == Intervals(display: 20, system: 0))
        precondition(original[.battery] == Intervals(display: 2, system: 1))
        precondition(original[.ups] == Intervals(display: 7, system: 45))
        precondition(parseTimers("Battery Power:\n sleep 5\nAC Power:\n sleep 0\n displaysleep 5") == nil)
        precondition(parseTimers("AC Power:\n sleep 0\n displaysleep 5")?.count == 1)
        precondition(parseTimers("") == nil)

        let legacy = FakeMac(original)
        legacy.disabled = true
        var migrated = TimerProfile()
        try migrated.turnOff(io: legacy.io)
        precondition(legacy.commands.isEmpty && legacy.disabled == true)
        try migrated.turnOff(io: legacy.io, clearLegacyOverride: true)
        precondition(!migrated.enabled && legacy.disabled == false && legacy.timers == original)
        precondition(legacy.commands == [["-a", "disablesleep", "0"]])

        let ten = Intervals(display: 10, system: 10)
        let thirty = Intervals(display: 30, system: 30)
        let system = TimerEdit(display: false, minutes: 30, previous: ten)
        precondition(system.offerMatch && system.other == 10)
        precondition(system.resolve(.both) == thirty)
        precondition(system.resolve(.selectedOnly) == Intervals(display: 10, system: 30))
        precondition(system.resolve(.cancel) == nil)
        let display = TimerEdit(display: true, minutes: 30, previous: ten)
        precondition(display.offerMatch && display.resolve(.both) == thirty)
        precondition(display.resolve(.selectedOnly) == Intervals(display: 30, system: 10))
        precondition(TimerEdit(display: false, minutes: 30, previous: Intervals(display: 10, system: 30)).offerMatch)
        precondition(TimerEdit(display: false, minutes: 7, previous: ten).offerMatch)
        precondition(!TimerEdit(display: true, minutes: 7, previous: ten).offerMatch)
        precondition(!TimerEdit(display: false, minutes: 10, previous: ten).offerMatch)
        precondition(!TimerEdit(display: false, minutes: 0, previous: ten).offerMatch)
        precondition(!TimerEdit(display: true, minutes: 23, previous: Intervals(display: 1, system: 0)).offerMatch)

        // Exercise the real EOF and subprocess lifetime with a harmless stand-in.
        let watchdog = try LidWatchdog(cleanup: ["/bin/sh", "-c", "exit 42"])
        Thread.sleep(forTimeInterval: 0.10)
        precondition(watchdog.running)
        precondition(watchdog.release() == 42)
        precondition(!watchdog.running)

        // v1.2.3 profiles did not include the new preference. Keep their timers
        // and original settings but require explicit opt-in.
        let old = Data(#"{"custom":{"display":45,"system":45},"original":["-b",{"display":10,"system":30},"-c",{"display":10,"system":30}],"overrideRequests":false}"#.utf8)
        let previous = try JSONDecoder().decode(TimerProfile.self, from: old)
        precondition(previous.enabled && !previous.wantsLidHold)
        precondition(previous.custom == Intervals(display: 45, system: 45))
        precondition(previous.original?[.battery] == Intervals(display: 10, system: 30))

        let book = FakeMac(original)
        var savedLid = TimerProfile()
        try savedLid.edit(Intervals(display: 1, system: 1), io: book.io)
        try savedLid.turnOn(overrideRequests: false, io: book.io)
        var policy = LidPolicy()
        func step(_ closed: Bool?, _ now: TimeInterval, _ idle: TimeInterval?, active: Bool = true) throws {
            let action = policy.action(profile: savedLid, sessionActive: active, holding: book.disabled == true,
                                       closed: closed, now: now, idle: idle)
            if action == .acquire { try book.io.setLidHold(true) }
            if action == .release { try book.io.setLidHold(false) }
        }
        try step(false, 0, 0)
        precondition(book.disabled == false)
        try savedLid.setLidPreference(true, io: book.io)
        try step(false, 1, 0)
        precondition(book.disabled == true)
        let armedCommands = book.commands.count
        for n in 1...5 {
            try step(true, Double(n * 5), 4)
            try step(false, Double(n * 5 + 1), 5)
            precondition(savedLid.wantsLidHold && book.disabled == true)
        }
        precondition(book.commands.count == armedCommands) // No brief gap on reopening.
        try step(nil, 27, 6)
        try step(true, 30, 4)
        try step(true, 86, 60)
        precondition(book.disabled == false && savedLid.wantsLidHold)
        try step(true, 90, 0) // A closed-lid wake must not restart the override.
        precondition(book.disabled == false)
        try step(false, 95, 90) // Reopening counts even if HID idle time is stale.
        precondition(book.disabled == true)
        try step(false, 155, 150)
        precondition(book.disabled == false)
        try step(false, 156, 151)
        precondition(book.disabled == false)
        try step(false, 160, 1)
        precondition(book.disabled == true)
        try step(false, 161, 2, active: false)
        precondition(book.disabled == false && book.saved.wantsLidHold)
        savedLid = try JSONDecoder().decode(TimerProfile.self, from: JSONEncoder().encode(book.saved))
        policy = LidPolicy()
        try step(false, 162, 0)
        precondition(book.disabled == true && savedLid.original == original)
        try savedLid.edit(Intervals(display: 1, system: 0), io: book.io, lidHeld: true)
        try step(true, 4000, 3800)
        precondition(book.disabled == true && savedLid.wantsLidHold) // Never has no one-hour cutoff.
        try book.io.setLidHold(false)
        try savedLid.turnOff(io: book.io)
        try step(false, 4001, 0)
        precondition(book.disabled == false && !savedLid.wantsLidHold && book.timers == original)
        try savedLid.turnOn(overrideRequests: false, io: book.io)
        try step(false, 4002, 0)
        precondition(book.disabled == true && savedLid.wantsLidHold)
        try savedLid.setLidPreference(false, io: book.io)
        try step(false, 4003, 0)
        try step(true, 4004, 1)
        try step(false, 4005, 0)
        precondition(book.disabled == false && !book.saved.wantsLidHold)
        book.failSave = true
        expectFailure { try savedLid.setLidPreference(true, io: book.io) }
        precondition(!savedLid.wantsLidHold)

        let laptop = FakeMac(original)
        var active = TimerProfile()
        try active.turnOn(overrideRequests: false, io: laptop.io)
        precondition(laptop.disabled == false)
        try laptop.io.setLidHold(true)
        precondition(active.matches(laptop.timers, sleepDisabled: laptop.disabled, lidHeld: true))
        try active.edit(thirty, io: laptop.io, lidHeld: true)
        precondition(laptop.disabled == true && active.original == original)
        precondition(laptop.commands.last == ["-a", "displaysleep", "30", "sleep", "30"])
        try laptop.io.setLidHold(false)
        try active.turnOff(io: laptop.io)
        precondition(laptop.disabled == false && laptop.timers == original)
        laptop.skipWrite = true
        expectFailure { try laptop.io.setLidHold(true) }

        let mac = FakeMac(original)
        var profile = TimerProfile()
        let chosen = Intervals(display: 5, system: 30)
        try profile.edit(chosen, io: mac.io)
        precondition(!profile.enabled && mac.commands.isEmpty && mac.timers == original)
        precondition(mac.saved.custom == chosen)
        mac.disabled = true // Legacy Stay Awake enabled before the switch.
        try profile.turnOn(overrideRequests: false, io: mac.io)
        precondition(mac.commands == [["-a", "displaysleep", "5", "sleep", "30", "disablesleep", "0"]])
        precondition(profile.enabled && profile.original == original && mac.disabled == false)
        precondition(mac.timers == original.mapValues { _ in chosen })
        precondition(!profile.matches(mac.timers, sleepDisabled: true))
        try profile.edit(Intervals(display: 3, system: 30), io: mac.io)
        precondition(mac.timers?[.adapter] == Intervals(display: 3, system: 30))
        try profile.edit(Intervals(display: 3, system: 12), io: mac.io)
        try profile.turnOn(overrideRequests: true, io: mac.io)
        precondition(profile.original == original && mac.timers?[.battery] == Intervals(display: 3, system: 12))
        // A relaunch must neither lose the snapshot nor take a new one.
        profile = try JSONDecoder().decode(TimerProfile.self, from: JSONEncoder().encode(mac.saved))
        precondition(profile.original == original && profile.overrideRequests)
        mac.failOn = "-b"
        expectFailure { try profile.turnOff(io: mac.io) }
        precondition(profile.enabled && mac.saved.original == original)
        mac.failOn = nil
        try profile.turnOff(io: mac.io)
        precondition(!profile.enabled && mac.saved.original == nil && mac.timers == original)
        precondition(mac.disabled == false && profile.custom == Intervals(display: 3, system: 12))
        let afterOff = mac.commands.count
        try profile.turnOff(io: mac.io)
        precondition(mac.commands.count == afterOff)
        mac.timers?[.battery] = Intervals(display: 4, system: 16)
        let revised = mac.timers
        try profile.turnOn(overrideRequests: false, io: mac.io)
        try profile.turnOff(io: mac.io)
        precondition(mac.timers == revised)

        let desktop = FakeMac([.adapter: Intervals(display: 15, system: 60)])
        try profile.turnOn(overrideRequests: false, io: desktop.io)
        desktop.timers?[.ups] = Intervals(display: 7, system: 18)
        try profile.edit(chosen, io: desktop.io)
        try profile.turnOff(io: desktop.io)
        precondition(desktop.timers == [.adapter: Intervals(display: 15, system: 60),
                                        .ups: Intervals(display: 7, system: 18)])

        let broken = FakeMac(nil)
        expectFailure { try profile.turnOn(overrideRequests: false, io: broken.io) }
        broken.timers = original
        broken.failSave = true
        expectFailure { try profile.turnOn(overrideRequests: false, io: broken.io) }
        precondition(broken.commands.isEmpty && !profile.enabled)
        broken.failSave = false
        broken.skipWrite = true
        expectFailure { try profile.turnOn(overrideRequests: true, io: broken.io) }
        precondition(!profile.enabled && !broken.saved.enabled && broken.timers == original)
        broken.skipWrite = false
        broken.failOn = "-a"
        expectFailure { try profile.turnOn(overrideRequests: true, io: broken.io) }
        precondition(!profile.enabled && !broken.saved.enabled)

        try profile.edit(Intervals(display: 1, system: 3), io: mac.io)
        var clock = IdleDeadlines(now: 0)
        precondition(clock.due(profile: profile, now: 500, idle: 500) == nil)
        try profile.turnOn(overrideRequests: false, io: mac.io)
        precondition(clock.due(profile: profile, now: 500, idle: 500) == nil)
        try profile.turnOn(overrideRequests: true, io: mac.io)
        clock = IdleDeadlines(now: 500)
        precondition(clock.due(profile: profile, now: 510, idle: 500) == nil)
        precondition(clock.due(profile: profile, now: 560, idle: 560) == .display)
        precondition(clock.due(profile: profile, now: 562, idle: 562) == nil)
        precondition(clock.due(profile: profile, now: 680, idle: 680) == .system)
        precondition(clock.due(profile: profile, now: 690, idle: 690) == nil)
        precondition(clock.due(profile: profile, now: 700, idle: 1) == nil)
        precondition(clock.due(profile: profile, now: 759, idle: 60) == .display)
        try profile.edit(Intervals(display: 1, system: 0), io: mac.io)
        clock = IdleDeadlines(now: 0)
        precondition(clock.due(profile: profile, now: 600, idle: 600) == .display)
        precondition(clock.due(profile: profile, now: 610, idle: 610) == nil)
        try profile.edit(Intervals(display: 0, system: 5), io: mac.io)
        clock = IdleDeadlines(now: 0)
        precondition(clock.due(profile: profile, now: 200, idle: 200) == nil)
        precondition(clock.due(profile: profile, now: 300, idle: 300) == .system)
        try profile.turnOff(io: mac.io)
        precondition(clock.due(profile: profile, now: 800, idle: 400) == nil)
        precondition(isNewer("v1.2.4", than: "1.2.3"))
        print("SleepControl tests passed: timer matching, repeated lid closes, rearming, migration, profiles, storage, recovery, app blockers and idle deadlines")
    }
}
