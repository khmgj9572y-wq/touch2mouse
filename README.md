# Touch2Mouse

Makes a USB multitouch touchscreen usable on macOS, with trackpad-style gestures.
macOS does not turn touchscreen input into cursor movement by itself. Touch2Mouse
reads the touchscreen's raw touch reports (up to 10 simultaneous contacts) and turns
them into mouse, scroll, pinch/rotate and keyboard-shortcut events on the right display.

> Independent project. Not affiliated with, endorsed by, or sponsored by Apple Inc.,
> ELAN Microelectronics, or the maker of any monitor or touchscreen. Apple, macOS,
> Mission Control and Finder are trademarks of Apple Inc. All other product names and
> trademarks belong to their respective owners.

Not related to [Lana-chan/touch2mouse](https://github.com/Lana-chan/touch2mouse), a
separate Linux tool for PocketCHIP and PICO-8 that happens to share the name.

## Gestures

| Fingers | Gesture | Result |
|---|---|---|
| 1 | tap / double tap | click / double click |
| 1 | drag | drag |
| 1 | press and hold | right click |
| 2 | drag | scroll, with trackpad-style phases and momentum |
| 2 | pinch / twist | zoom / rotate (synthetic trackpad gesture events) |
| 2 | tap | right click |
| 2 | fast horizontal flick (in browsers and Finder) | Back / Forward (Cmd+[ and Cmd+]) |
| 3 or 4 | swipe left / right | previous / next Space (Ctrl+arrow) |
| 3 or 4 | swipe up / down | Mission Control / App Exposé (Ctrl+arrow) |
| 4 or 5 | pinch together | open Apps (Launchpad) |
| 4 or 5 | spread | Show Desktop (F11) |

The Space, Mission Control and Show Desktop gestures send the standard macOS keyboard
shortcuts, so those shortcuts must be enabled in System Settings > Keyboard > Keyboard
Shortcuts > Mission Control.

## Requirements

- macOS with the Xcode Command Line Tools (`xcode-select --install`). Developed and
  tested on Apple silicon, macOS 27.2.
- A USB HID multitouch touchscreen. It was developed against an ELAN controller
  (USB `04f3:25ae`) that reports up to 10 contacts per report. The report parser in
  `engine/main.swift` assumes that layout (11 bytes per contact: tip switch and contact
  id, width, height, 16-bit X, 16-bit Y). Other panels may use a different layout and
  would need changes to the report callback.

## Build

```sh
git clone <this repository> touch2mouse && cd touch2mouse

mkdir -p build
swiftc -swift-version 5 -O engine/main.swift   -o build/touch2mouse-engine
swiftc -swift-version 5 -O launcher/main.swift -o build/touch2mouse
```

Optional check that needs no hardware and posts nothing. It feeds scripted fingers
through the gesture engine and prints the events it would send:

```sh
build/touch2mouse-engine --simulate
```

## Install

The app is a tiny fixed launcher. The engine lives outside the app bundle, so you can
rebuild and replace the engine without macOS asking you to approve the app again.

```sh
# engine
mkdir -p "$HOME/Library/Application Support/Touch2Mouse"
cp build/touch2mouse-engine "$HOME/Library/Application Support/Touch2Mouse/"

# app bundle (launcher + Info.plist), ad-hoc signed
APP="$HOME/Applications/Touch2Mouse.app"
mkdir -p "$APP/Contents/MacOS"
cp app/Info.plist "$APP/Contents/Info.plist"
cp build/touch2mouse "$APP/Contents/MacOS/touch2mouse"
codesign --force --sign - "$APP"

open "$APP"
```

Then open **System Settings > Privacy & Security > Accessibility** and enable
**Touch2Mouse**. The engine restarts itself once the permission is granted.

Do not rebuild or re-sign the launcher after granting permission. Doing that changes
its code signature and macOS will ask again (you may have to remove the old entry with
`tccutil reset Accessibility local.touch2mouse`). Rebuilding only the engine is fine.

To stop it: `pkill -x touch2mouse`.

### Start at login (optional)

```sh
cat > "$HOME/Library/LaunchAgents/local.touch2mouse.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.touch2mouse</string>
<key>ProgramArguments</key><array>
<string>/usr/bin/open</string><string>-n</string>
<string>--stdout</string><string>$HOME/Library/Logs/Touch2Mouse.log</string>
<string>--stderr</string><string>$HOME/Library/Logs/Touch2Mouse.log</string>
<string>$HOME/Applications/Touch2Mouse.app</string>
</array>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/local.touch2mouse.plist"
```

### Uninstall

```sh
launchctl bootout gui/$(id -u)/local.touch2mouse 2>/dev/null
pkill -x touch2mouse
rm -rf "$HOME/Applications/Touch2Mouse.app" "$HOME/Library/Application Support/Touch2Mouse" \
       "$HOME/Library/LaunchAgents/local.touch2mouse.plist" "$HOME/Library/Logs/Touch2Mouse.log"
tccutil reset Accessibility local.touch2mouse
```

## Options

Pass options to the engine (for example `open -n "$APP" --args --verbose`).

| Option | Meaning |
|---|---|
| `--verbose` | log gesture activity |
| `--probe` | print parsed contacts and post nothing |
| `--dry-run` | run the engine and print events instead of posting them |
| `--simulate` | run scripted gestures through the engine and exit |
| `--display-vendor 0xNNNN --display-model 0xNNNN` | choose the touch display (default: the display this was developed with, otherwise the first external display) |
| `--swap-xy`, `--flip-x`, `--flip-y` | fix touch orientation |
| `--invert-scroll`, `--invert-rotate` | flip directions |
| `--scroll-gain F`, `--pinch-gain F` | scale scrolling and zoom |
| `--no-swipe-nav` | disable the two-finger flick for Back/Forward |

## Limitations

- macOS does not deliver raw touch points from a touchscreen to apps. Apps that expect
  direct multitouch input (drawing apps, for example) get the trackpad-style gestures
  above, not individual touch points.
- Pinch and rotate use undocumented macOS event fields, found by experiment. They can
  change in any macOS update, and this approach would not pass App Store review.
- Space, Mission Control and Show Desktop swipes jump straight to the result. They do
  not track your fingers the way a real trackpad does.
- Not implemented: three-finger drag, two-finger double-tap smart zoom.

## Related projects

Other ways to use a touchscreen on macOS. I have not reviewed them in depth, so check
their READMEs for features and licenses.

- [Touch Up](https://hci.rwth-aachen.de/touchup) (RWTH Aachen HCI group), a user-space driver and utility app for touchscreens, source on GitHub.
- [osxhidtouch](https://github.com/kyewei/osxhidtouch), an older user-space HID multitouch touchscreen driver for macOS.
- [MacXeneonEdgeTouchDriver](https://github.com/ajvwhite/MacXeneonEdgeTouchDriver), a user-space touch driver for one specific Corsair display.
- [UPDD](https://touch-base.com/) (Touch-Base), a commercial touchscreen driver for macOS.

## Disclaimer

This software is provided "as is", without warranty of any kind, express or
implied. Use it at your own risk. It posts synthetic input events and needs the
macOS Accessibility permission, and it relies on undocumented system behavior
that can change in any macOS update. The authors are not liable for any damage,
data loss or other problems arising from its use. See [LICENSE](LICENSE) for the
full terms (public domain, The Unlicense).

It reads only the touchscreen's touch data. It does not record keystrokes and
does not send any data over the network.
