import Foundation

// No AppKit event loop, sudo, or power setting changes. See README for invocation.
@main
struct SleepControlTests {
    static func main() {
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

        let saved = parseTimers("""
            Battery Power:\t
             sleep\t30
             displaysleep   10
            AC Power:
             sleep 30
             displaysleep 10
            """)
        var timer = PowerChange(timers: [("sleep", 30)])
        precondition(timer.setsSystemTimer)
        precondition(timer.arguments == ["-a", "sleep", "30"])
        precondition(timer.matches(saved, paused)) // Save Timer Paused
        timer.disableSleep = false
        precondition(timer.arguments == ["-a", "sleep", "30", "disablesleep", "0"])
        precondition(timer.matches(saved, enabled))
        precondition(!timer.matches(saved, paused))
        precondition(!timer.matches(saved, nil))
        var split = saved
        split.batt["sleep"] = 20
        precondition(!timer.matches(split, enabled))
        precondition(!timer.matches(Timers(), enabled))
        precondition(timer.matches(Timers(ac: saved.ac), enabled))

        let never = PowerChange(timers: [("sleep", 0)])
        precondition(!never.setsSystemTimer && never.arguments == ["-a", "sleep", "0"])
        var pair = PowerChange(timers: [("displaysleep", 10)])
        precondition(!pair.setsSystemTimer && pair.arguments == ["-a", "displaysleep", "10"])
        pair.timers.append(("sleep", 10)) // Adjust Both must also offer to resume sleep.
        precondition(pair.setsSystemTimer)
        pair.disableSleep = false
        precondition(pair.arguments == ["-a", "displaysleep", "10", "sleep", "10", "disablesleep", "0"])
        precondition(PowerChange(disableSleep: true).arguments == ["-a", "disablesleep", "1"])
        precondition(PowerChange(disableSleep: false).matches(saved, enabled))
        precondition(isNewer("v1.2.1", than: "1.2"))
        print("SleepControl regression checks passed")
    }
}
