# KMacVNC

A VNC (RFB) server for macOS, written in Swift. Captures the screen with **ScreenCaptureKit**,
injects keyboard/mouse with **CGEvent**, and serves standard VNC viewers over **RFB 3.3 – 3.8**
with VNC (DES) authentication. Ships as a menu-bar app with a `launchd` LaunchAgent for auto-start.

Built after a static analysis of RealVNC's `vncserver_service` (see `docs/ANALYSIS.md`); it mirrors
that program's overall shape — a listener service, RFB protocol engine, pixel/encoding pipeline,
menu-bar status item, and a launch-managed background process — in a clean-room Swift implementation.

## Layout

```
Sources/
  CZlib/            system-zlib module map (for ZRLE deflate)
  RFBCore/          platform-independent RFB engine (compiles & is tested on Linux too)
    Socket.swift        TCP listener + buffered blocking connection
    Protocol.swift      handshake, VNC auth, client-message parsing, update loop
    DES.swift           DES + VNC-auth challenge/response
    PixelFormat.swift   pixel-format negotiation + translation (incl. ZRLE CPIXEL)
    Encoders.swift      Raw, Hextile, ZRLE encoders
    Framebuffer.swift   thread-safe native-xRGB framebuffer
    Geometry.swift      rect/region math for dirty tracking
    Server.swift        accepts clients, one session each
  KMacVNC/          macOS app (ScreenCaptureKit, CGEvent, AppKit menu bar)   [macOS only]
  vnc-testserver/   headless synthetic-framebuffer server for testing on any OS
Tests/RFBCoreTests/ unit tests (DES KAT, geometry, encoder round-trips)
Resources/          Info.plist, launchd plists (daemon, login-window agent, session agent)
Scripts/            install.sh, build-app.sh, install-prelogin.sh, test-file-transfer.sh
docs/ANALYSIS.md    reverse-engineering notes on vncserver_service
```

## Install (one command)

```bash
./Scripts/install.sh            # build → /Applications → start daemon + login-window agent + session agent
./Scripts/install.sh --uninstall
```

The menu-bar item **Allow Mac to Sleep** (off by default) lets the Mac idle-sleep; while it is off
the daemon keeps the Mac awake so viewers can always connect (the display still sleeps).

## Build & run (macOS 13+)

```bash
# Build the .app bundle
./Scripts/build-app.sh                 # release; add --debug for a debug build
cp -R build/KMacVNC.app /Applications/

# First launch: grant the two permissions when prompted (or from the menu):
#   System Settings › Privacy & Security › Screen Recording   → enable KMacVNC
#   System Settings › Privacy & Security › Accessibility       → enable KMacVNC
open /Applications/KMacVNC.app

# Set a password + port in the menu-bar ▸ Preferences, then "Start Server".
```

Connect from any VNC viewer to `your-mac-ip:5900` (or the port you chose).
macOS's built-in Screen Sharing works too (it speaks RFB).

### Auto-start on login

`./Scripts/install.sh` installs everything that starts by itself (see **Install** above).

### Access at the login window (before anyone logs in)

```bash
cp -R build/KMacVNC.app /Applications/     # the agent runs this exact (signed) binary
./Scripts/install-prelogin.sh              # installs /Library/LaunchAgents/com.hkai.kmacvnc.prelogin.plist
```

Like RealVNC's `com.realvnc.vncserver.prelogin`, this LaunchAgent runs as root in the
**LoginWindow** session, captures with CGDisplayStream and reads the password from a root-only file.
launchd stops it when a user logs in, and the menu-bar app (opened at login by the `com.hkai.kmacvnc.session` launchd agent) takes over the same port.
Log: `/Library/Logs/KMacVNC-prelogin.log`. Remove with `--uninstall`.

With FileVault on, a cold boot stops at the FileVault unlock screen before macOS is running — no VNC
server can serve that; use `sudo fdesetup authrestart` for remote reboots.

### Headless / CLI

```bash
KMacVNC --headless --port 5900 --password secret --fps 30
KMacVNC --help
```

## Security

- **VNC authentication** (RFB security type 2, DES). The VNC protocol limits the password to 8
  significant characters — this is inherent to the scheme, not this implementation.
- The password is stored in the **login keychain**, not in plist/defaults.
- For untrusted networks, prefer `--localhost` + an SSH tunnel:
  `ssh -L 5900:localhost:5900 user@mac`, then point the viewer at `localhost:5900`.
- `--view-only` serves the screen but ignores all client input.

## Testing

```bash
swift test                             # unit tests (run anywhere Swift runs)
swift run vnc-testserver --port 5901 --password pw   # synthetic framebuffer for manual testing
```

`RFBCore` and the test server are OS-independent, so the whole protocol/encoding stack is
CI-testable on Linux. The included harness connects a real RFB client, forces each encoding
(Raw / Hextile / ZRLE) and verifies decoded pixels — all paths are validated byte-exact.

## Status / limitations

- Encodings: Raw, CopyRect-aware region tracking, Hextile, ZRLE (client picks; ZRLE preferred).
  Tight is not implemented (ZRLE covers the compressed case).
- One shared framebuffer, multiple simultaneous viewers.
- Captures the main display; multi-monitor selection is a straightforward extension.
- DesktopSize + RichCursor pseudo-encodings are sent when the client advertises them.
