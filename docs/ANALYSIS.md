# Static analysis: RealVNC `vncserver_service`

Notes from a static (non-executing) inspection of the reference binary, used to shape KMacVNC's
architecture. No code was copied; this is a behavioural/structural reference only.

## Binary

- Path: `VNC Server.app/Contents/MacOS/vncserver_service`
- Mach-O, **x86_64**, PIE; `LC_BUILD_VERSION` platform macOS, SDK 10.15.6.
- Version `6.11.0 (r47988)`; bundle id `com.realvnc.vncserver_service`.
- `Info.plist`: `LSUIElement = true` (menu-bar / agent, no Dock icon) — same model KMacVNC uses.

## Linked frameworks (what it touches)

Cocoa / AppKit / Foundation / CoreFoundation, CoreGraphics, IOKit, Security,
SystemConfiguration, CoreServices, Carbon, CoreAudio + AudioToolbox, libc++.

Maps cleanly onto the capabilities a VNC server needs:

| Framework            | Purpose inferred from symbols                                             |
|----------------------|--------------------------------------------------------------------------|
| CoreGraphics         | `CGMainDisplayID`, `CGDisplayBounds`, `CGEventCreateKeyboardEvent`, `CGEventKeyboardSetUnicodeString`, `CGEventPost` — display geometry + synthetic input |
| Security             | `AuthorizationCreate/CopyRights/ExecuteWithPrivileges` — privilege elevation for the service/helper |
| AppKit               | `NSStatusBar`, `systemStatusBar`, `statusItemWithLength:`, `removeStatusItem:` — menu-bar status item |
| SystemConfiguration  | `SCDynamicStoreCopyLocalHostName` — host/desktop name |
| IOKit / Carbon       | low-level input + legacy APIs |

> Note: this build injects keyboard input via `CGEventCreateKeyboardEvent` +
> `CGEventKeyboardSetUnicodeString` — i.e. Unicode-string injection, exactly the approach
> KMacVNC uses for printable characters (`InputInjector.postUnicode`). It predates
> ScreenCaptureKit (SDK 10.15), so it captures via older CoreGraphics paths; KMacVNC uses
> ScreenCaptureKit instead (the modern, supported route on macOS 13+).

## Internal structure (from C++ symbol names & source paths)

Symbols are RealVNC's own C++ (`rvcore`), demangling to a layered design:

- **`rdr::` (reader/writer streams)** — `InStream`/`OutStream`, `FdInStream`, `FramedInStream`,
  `MemOutStream`, buffered/transacted variants. A stream abstraction over the socket + message framing.
  → KMacVNC's analogue: `ByteWriter`/`ByteReader` + the buffered `TCPConnection`.
- **`rfb::` (protocol/pixels)** — `PixelBuffer`, `ManagedPixelBuffer`, `WritablePixelBuffer`,
  `FullFramePixelBuffer`, `ImageGetter`. The framebuffer + pixel abstraction.
  → KMacVNC: `Framebuffer`, `PixelFormat`, `PixelTranslator`.
- **`io::` (I/O + IPC)** — `FdListener`, `IoAcceptor`, `Listener`, `FdManager`, `MsgIpc`, `Ipc`.
  A socket listener/acceptor and an inter-process message bus (`MsgIpc`, `CtrlComms`).
  → KMacVNC: `TCPListener` + `RFBServer` accept loop (KMacVNC runs in one process, so no IPC bus).
- **`os::` (process/launch)** — `LaunchProcess`, `LaunchWithPipe`, `LaunchWithNamedPipe`,
  `NamedPipeListener`, `ProcessMonitor`, `SignalHandler`, `Authorization`, `launchViaAewp`
  (AuthorizationExecuteWithPrivileges). RealVNC splits into a privileged service that launches
  per-session agents over pipes, with uid checks (`namedPipeCredCheck: uid mismatch`,
  `getPeerEuid`). This is the classic macOS "root service + per-user agent" split.
  → KMacVNC deliberately stays simpler: a single per-user **LaunchAgent** in the Aqua session,
  which is sufficient for screen capture + input and avoids running privileged code.
- **`plat::` (platform/config)** — `Configuration`, `ConfigParameter`, `XmlConfig`, `FileConfig`,
  `TimerManager`, `LogDestFile`/`LogDestMem`, `LogSrc`. XML-backed config + a timer/log layer.
  Config lives under `/etc/vnc`, `$HOME/.vnc`, `config.d/`, `policy.d/`; logs under
  `$HOME/Library/Logs/vnc` and `/Library/Logs`.
  → KMacVNC: `ServerConfig` (UserDefaults) + Keychain for the secret + `RFBLog`.
- **`loc::`** — `Localize`, `TransMap`, `Translation`; `.po`/`msgid`/`msgstr` strings in many
  languages (seen in the string table). Full gettext-style localization. (Out of scope for KMacVNC.)

## Connection/transport features (from strings)

- Transport types: *Direct TCP*, *Direct TCP via SOCKS5 proxy*, *Direct WebSocket* — RealVNC
  supports WebSocket and SOCKS5 in addition to plain TCP. KMacVNC implements plain TCP (the
  common case); WebSocket/relay are out of scope.
- IPv6 aware (`in6addr_any`, `ipv6api.cxx`, `getaddrinfo`/`getnameinfo`). KMacVNC is dual-stack.
- TCP error taxonomy strings (`io_error_tcp_connrefused/connreset/timedout/conndropped`).

## What KMacVNC takes from this, and where it diverges

Takes: the menu-bar agent model (`LSUIElement`), Unicode CGEvent input injection, the
layered stream → framebuffer → encoder → listener decomposition, keychain/secure handling of
the secret, and launch-managed background operation.

Diverges: single-process per-user LaunchAgent instead of a privileged root service + IPC-launched
agents; ScreenCaptureKit instead of legacy CG capture; Swift instead of C++; scope limited to
TCP transport and Raw/Hextile/ZRLE/CopyRect encodings with VNC auth (no WebSocket/SOCKS5,
no cloud relay, no RealVNC-proprietary auth).
