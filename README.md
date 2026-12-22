# SleepControl

A macOS menu bar app for the sleep settings `pmset` controls, so you don't have to
remember `sudo pmset -a displaysleep 30` every time.

![menu bar](MenuBarZ.png)

## What it does

- **Stay Awake (Idle & Lid Closed)** — disables system sleep even with the lid open.
  This is the same macOS setting as **Stay Awake When Lid Closed** in v1.2.
- **Display Sleep** — how long the screen waits before blanking (`displaysleep`), from
  1 minute to 60, plus *Never* and a custom value.
- **System Sleep** — the same for whole-machine idle sleep (`sleep`), in a submenu.

Settings are written with `pmset`, so they persist across reboots and shutdowns —
unlike `caffeinate`, which only lasts as long as its process. A plain **Z Z** means
Stay Awake is on. A crossed-out **Z Z** means it is off.

## If the Mac doesn't sleep

1. Turn **Stay Awake (Idle & Lid Closed)** off. When it's on, the system timer is
   saved but paused. Choosing a finite **System Sleep** interval lets you turn off
   Stay Awake and set the timer together. Choosing **Never** or changing only the
   display timer leaves Stay Awake alone.
2. Reopen the menu to check for apps holding the display or system awake. Stop
   playback, leave full screen, or quit the named app, then check again. A display
   held awake can also delay system sleep. SleepControl doesn't force sleep over
   another app's request. For details, run `pmset -g assertions`.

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

No Xcode project and no dependencies — one Swift file compiled with `swiftc`.

```sh
./build.sh          # compile, bundle, ad-hoc sign, install to ~/Applications
./make-dmg.sh       # package the built app as SleepControl-<version>.dmg
python3 make-icons.py   # regenerate icons from the source artwork

# Test and package without replacing the installed app:
mkdir -p build
swiftc -D TESTING -parse-as-library SleepControl.swift Tests/SleepControlTests.swift -o build/tests
./build/tests
./build.sh --build-only
./make-dmg.sh build/SleepControl.app
```

| File | Purpose |
|---|---|
| `SleepControl.swift` | The whole app — AppKit `NSStatusItem`, no dependencies |
| `build.sh` | Compile → `.app` bundle → ad-hoc sign → install |
| `make-dmg.sh` | Package for distribution |
| `make-icons.py` | Cut the app icon and menu bar templates from the source PNGs |

## Notes

`disablesleep` is undocumented in the macOS 26 `pmset` man page and absent from
`pmset -g cap`, but it is still honoured. It doesn't appear in `pmset -g custom` either —
the live `pmset -g` output reports it as `SleepDisabled`.

## Uninstall

```sh
rm -rf /Applications/SleepControl.app
rm -f  ~/Library/LaunchAgents/com.kgan.sleepcontrol.plist
sudo rm -f /etc/sudoers.d/sleepcontrol
sudo pmset -a displaysleep 10 sleep 1 disablesleep 0
```
