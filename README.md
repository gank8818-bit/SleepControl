# SleepControl

Choose which idle timers your Mac uses, right from the menu bar.

| Menu bar | What happens |
| --- | --- |
| **On** | SleepControl applies your **Display Off** and **System Sleep** timers. Changing either one takes effect immediately. |
| **Off** | Your previous macOS timers are restored for each power source. You can still edit your SleepControl timers for next time. |

**Example:** Set Display Off to **5 min** and System Sleep to **30 min**. Choose **On**.
After five minutes without input, the screen can go dark while the Mac keeps working.
After 30 minutes of total inactivity, the Mac can sleep. Using the Mac resets both timers.
Choosing **Never** disables only that timer. System sleep also turns off the display.

When you pick a longer time than the other timer, you can **set both** to that
value, **change only the selected timer**, or **cancel**. For example, choosing
30 minutes for System Sleep while Display Off is 10 minutes lets you keep 10/30
or set both to 30. The same choices appear for a shorter system timer that would
put the Mac to sleep before the display turns off.

## Keep working with the lid closed

Choose **On**, then check **Stay Awake When Lid Closed** once. It applies to
**every lid close** until you uncheck it. Reopening the lid, waking the Mac,
editing timers or restarting SleepControl does not clear your choice. The built-in
screen still goes dark when closed.

- **System Sleep** still applies. At the idle limit, SleepControl lets macOS
  sleep without unchecking the option. Activity with the lid open or reopening
  the lid makes it ready for the next close. **Never** has no idle cutoff.
- **Off** or quitting releases the hold. When SleepControl is running and **On**
  again, it resumes the saved preference. Enable **Launch at Login** if desired.
- macOS uses a system-wide sleep override, including while the lid is open.
  Keep your Mac ventilated. Uncheck the option or select **Off** before putting
  it in a bag.

## Switching between profiles

- The first launch starts **Off**, without changing macOS. Each time you switch On,
  SleepControl saves the current macOS timers so you can restore them later. Changes
  made in System Settings while Off become the next baseline.
- Your choices and the original timers survive updates and restarts. Quitting does
  not undo the power settings. To restore them, choose **Off** before quitting.
- Upgrading from v1.2.1 or earlier? **On** no longer means “Stay Awake”. It enables
  sleep and uses your timers. The first snapshot uses the settings currently on the
  Mac; earlier versions didn't save the settings they replaced.

## If another app keeps the Mac awake

macOS normally respects app requests to delay sleep. Open SleepControl to see which
apps are delaying it. To follow your timers anyway, select **Ignore App Sleep Delays**
while On. This is optional because it can interrupt calls, playback and downloads.
It requires SleepControl to be running and applies only to the active user session.
It checks elapsed idle time, not keystrokes. The Mac still controls whether to honor
a sleep request. **Off** stops these requests.

## Install

Download the `.dmg` from [Releases](../../releases), drag the app to Applications, then
**right-click → Open** the first time. The build is ad-hoc signed rather than notarised, so
a plain double-click gets refused by Gatekeeper on first launch. You only do this once.

## Permissions

`pmset` needs root. On first run the menu offers **Set Up Permissions…**, which asks for
your password once and writes:

```
<your-user> ALL=(root) NOPASSWD: /usr/bin/pmset
```

to `/etc/sudoers.d/sleepcontrol`. The file is validated with `visudo -cf` before it takes
effect and deleted if malformed, so a bad write can't lock you out of `sudo`. The grant
covers one user and one binary. Undo it with **Revoke Permissions…** or:

```sh
sudo rm /etc/sudoers.d/sleepcontrol
```

## Updates

The app queries this repository's releases on launch and once a day, and can download and
install a new version itself. **Check for Updates…** runs it on demand.

## Building

No Xcode project or external dependencies. Build with `swiftc`.

```sh
./build.sh          # compile, bundle, ad-hoc sign, install to ~/Applications
./make-dmg.sh       # package the built app as SleepControl-<version>.dmg
python3 make-icons.py   # regenerate icons from the source artwork

# Test and package without replacing the installed app:
mkdir -p build
swiftc -D TESTING -parse-as-library SleepControl.swift TimerProfile.swift Tests/SleepControlTests.swift -o build/tests
./build/tests
./build.sh --build-only
./make-dmg.sh build/SleepControl.app
```

| File | Purpose |
|---|---|
| `SleepControl.swift` | AppKit menu, permissions, power settings and updater |
| `TimerProfile.swift` | Timer profiles, verified restore and optional idle deadlines |
| `build.sh` | Compile → `.app` bundle → ad-hoc sign → install |
| `make-dmg.sh` | Package for distribution |
| `make-icons.py` | Cut the app icon and menu bar templates from the source PNGs |

## Uninstall

Select **Off** first, then quit. If you need to locate a saved snapshot, it is in
`~/Library/Application Support/SleepControl/Timers.json`.

```sh
rm -rf /Applications/SleepControl.app
rm -f  ~/Library/LaunchAgents/com.kgan.sleepcontrol.plist
sudo rm -f /etc/sudoers.d/sleepcontrol
```
