#!/bin/bash
# Packages the built app into a distributable disk image.
#   ./build.sh && ./make-dmg.sh
# Produces SleepControl-<version>.dmg, ready to attach to a GitHub release.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-$HOME/Applications/SleepControl.app}"
[ -d "$APP" ] || { echo "build first: ./build.sh" >&2; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$SRC_DIR/SleepControl-$VERSION.dmg"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging $VERSION"
cp -R "$APP" "$STAGE/SleepControl.app"
ln -s /Applications "$STAGE/Applications"

# Ad-hoc signed builds are not notarised, so Gatekeeper blocks a plain double-click
# on any Mac other than the one that built it. Say so where the recipient will look.
cat > "$STAGE/READ ME FIRST.txt" <<'TXT'
SleepControl
============

A menu bar app for macOS sleep settings.

  * On uses your Display Off and System Sleep timers.
  * Off restores your previous macOS timers for each power source.
  * While Off, you can edit the saved timers without changing macOS.
  * Select a longer timer to match both or change only that timer.
  * While On, use Stay Awake When Lid Closed for a temporary hold.
    It ends on reopening or at the system idle limit (one hour for Never).
    Keep the Mac ventilated. Turn off the hold before putting it in a bag.
  * To follow timers during playback, select Ignore App Sleep Delays
    when turning On. This may interrupt calls or downloads.

INSTALL
-------
1. Drag SleepControl.app onto the Applications folder in this window.
2. IMPORTANT, first launch only: open Applications in Finder, RIGHT-CLICK
   SleepControl and choose "Open", then confirm "Open" in the dialog.

   Double-clicking the first time will NOT work. macOS will say the app
   "cannot be opened because Apple cannot check it for malicious software".
   That is because this build is not notarised by Apple - not because
   anything is wrong with it. Right-click - Open is how you approve it.
   You only have to do this once.

3. The icon appears in the menu bar (a "Z Z" mark). If your menu bar is
   full, macOS may hide it - Cmd-drag other icons to make room.

FIRST RUN
---------
Changing sleep settings needs root, so the first thing to do is click
"Set Up Permissions..." in the menu. That asks for your password once and
installs a rule at /etc/sudoers.d/sleepcontrol allowing passwordless
/usr/bin/pmset for your account only. After that, every toggle is instant.

To undo it: "Revoke Permissions..." in the menu, or
    sudo rm /etc/sudoers.d/sleepcontrol

UPDATES
-------
The app checks GitHub for new releases on launch and once a day, and can
install them itself. "Check for Updates..." does it on demand.

UNINSTALL
---------
Select Off in SleepControl first to restore your previous macOS timers.
    rm -rf /Applications/SleepControl.app
    rm -f  ~/Library/LaunchAgents/com.kgan.sleepcontrol.plist
    sudo rm -f /etc/sudoers.d/sleepcontrol
TXT

echo "==> Building image"
rm -f "$DMG"
hdiutil create -volname "SleepControl" -srcfolder "$STAGE" \
    -ov -format UDZO "$DMG"

echo "==> Done: $DMG  ($(du -h "$DMG" | cut -f1))"
