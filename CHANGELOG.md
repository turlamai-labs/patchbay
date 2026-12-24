# Changelog

All notable changes to Patchbay are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/); versions follow
[SemVer](https://semver.org/).

## [Unreleased]

### Added

- **String triggers, XMODEM send and session sharing** (issue #37), the
  three terminal features the legacy toolkits had and Patchbay did not.
  - *String triggers*: watch a session's output for a plain string and
    send a string, play a sound or open a URL; one-shot by default, so
    "wait for the bootloader prompt, then send the command" is one call
    (`api/trigger/add|list|remove`; the pattern is matched across read
    boundaries). The UI does not expose them yet.
  - *XMODEM send*: `patchbay xmodem-send <device> <file> [--baud N]
    [--checksum]`, the MCP tool `xmodem_send` and
    `api/transfer/xmodem`. CRC by default, checksum for old receivers;
    the device is opened for the transfer only and a device still held
    by a live session is refused with that reason. Failures name the
    reason (`receiver-silent`, `receiver-cancelled`,
    `too-many-retries`).
  - *Share a session to a local TCP port*: `api/share/start|list|stop`
    exposes an open session on `127.0.0.1:<port>`; a client gets the
    scrollback replay first, then the live output, and whatever it types
    goes into the session. Stopping the share detaches every client.
  - Engine tests: `backend/tests/triggers-test.rkt`,
    `share-test.rkt`, `xmodem-test.rkt` (CRC check value, frame layout,
    NAK retry, EOT repeat, error codes, two TCP clients, replay).

### Changed

- Intel macOS is dropped: macOS is Apple silicon only, so releases no longer build or ship the `macos-x64` DMG and ZIP, and the update manifest lists the arm64 package alone.
- **Renamed from TermPilot to Patchbay.** The product, the application
  identifiers (`site.jrtx.patchbay`), the Flatpak app id, the release
  assets, the workflows, the docs and the project site
  (`patchbay.jrtx.site`) all carry the new name, and the icon is now a
  patch panel instead of a terminal prompt. The built-in terminal theme
  ids keep their old `pilot-dark` / `pilot-light` ids so saved settings
  keep working; only their display names changed to Patchbay Dark /
  Patchbay Light. Existing installs will not see updates under the new
  identifier because the published update manifest is keyed by the old
  one — reinstall from the new release to continue receiving updates.

## [0.9.0] — 2026-11-18

The embedded-workspace redesign (issue #12): serial joins SSH as a
peer — the daily loop is plug in a board, watch the boot log, drive
the console, move files, start the debugger.

### Added

- Embedded-workspace redesign from the 2026-11-14 prototype contract:
  seven connection kinds with type-specific editors (SSH, Mosh, Telnet,
  raw TCP, Serial, Local Shell, ADB), a capability strip and kind
  filter on the hosts view, and a serial quick start.
- Serial as a first-class transport: full line configuration (baud,
  5–8 data bits, none/even/odd/mark/space parity, 1/2 stop bits,
  RTS/CTS and XON/XOFF flow control, UTF-8/ASCII, send line endings);
  real device enumeration (macOS `cu.*`, Linux ttyUSB/ttyACM and
  `/dev/serial/by-id`); BREAK/DTR/RTS behind explicit confirmation
  (ioctl toggle semantics, RTS locked under hardware flow control);
  errno-based fault classification (busy / no access / unplugged).
- Serial monitor bar on serial panes: HEX and text send modes with a
  byte-accurate input path, receive HEX dump with an offset gutter,
  send history (100 kept, 10 shown), interval send (100–60000 ms,
  message captured at start, stops on disconnect), RX/TX byte
  counters, pause-scroll buffering, regex search, 2000-line
  scrollback.
- Device file transfers as an async job queue: SCP, ADB push/pull,
  TFTP (curl) and X/Y/ZMODEM (lrzsz with the child stdio bridged to
  the serial line) — target/direction/path confirmed before start,
  honest states (running/done/failed/cancelled with the tool's own
  stderr), cancel and retry; serial sessions and ZMODEM-family jobs
  refuse to share a device. SFTP gains octal permission edits.
- External debug tools: GDB / OpenOCD / ADB launch flows with an exact
  parameter-array preview (never a concatenated shell string); a
  launched tool is an ordinary session, so streaming, input, logging
  and failure evidence all reuse the terminal routes. OpenOCD's telnet
  console and the RTT port open as raw TCP sessions with an editable
  port (9090 is only the conventional default).
- Raw TCP streams from the engine itself (`netstream.rkt`) — the
  transport for console ports and the telnet fallback where no telnet
  binary exists; doctor reports adb/scp/curl/lrzsz/gdb/openocd
  availability.
- Ed25519-signed update feed: releases publish a signed
  `update-manifest.json` (family feed format, key id
  `patchbay-2026-11`) as a release asset; the backend
  (`backend/updater.rkt`) verifies the signature against the embedded
  public key before showing the update banner. Behavior is unchanged
  — notify-and-open, nothing auto-installed; the trust chain upgrades
  from an unsigned site-manifest pointer to a verified feed. The
  unsigned manifest at patchbay.jrtx.site stays for 0.8.0-and-older
  clients only. Release pipelines fail closed: no
  `UPDATE_ED25519_PRIVATE_KEY` secret, no release.
- Build-provenance attestations for the ten versioned release payloads
  (`actions/attest-build-provenance`; `gh attestation verify`).
- Flatpak bundles (`patchbay-<version>-linux-x64.flatpak`) join the
  Linux release set. The payload needs no modules beyond the GNOME 50
  runtime (readelf: glibc + libz only; WebKitGTK/GTK3 and OpenSSL 3
  ship in the runtime). `SHA256SUMS` covers 11 versioned payloads.
  A `flatpak-smoke` workflow builds and boots the bundle against the
  latest release.

### Changed

- Glaze dependency pinned to the `v0.19.0` tagged release, replacing
  the main-head pin.
- Local-shell profiles carry a shell choice and a working directory
  (launched through an argv-array wrapper, never a shell string).

- **arm64 Linux packages ship alongside x64.** The release pipeline's
  Linux leg is a matrix (ubuntu-latest + ubuntu-24.04-arm) producing
  deb/rpm/AppImage/flatpak/tar.gz for aarch64, mirroring the x64 leg
  (patchbay#10). glaze already stamps the native architecture into
  deb (`Architecture: arm64`) and rpm (`BuildArch: aarch64`); the
  workflow gains the aarch64 appimagetool and the aarch64 GNOME 50
  flatpak runtime. The signed update feed carries the arm64 tar.gz
  entry, so arm64 installs get the in-app update notice too.
  `SHA256SUMS` now covers 16 versioned payloads.

### Fixed

- Serial profiles persisted the serial line only partially: parity and
  stop bits were sent by the editor but never stored — the store now
  carries data-bits, parity, stopbits, flow control, encoding and
  line endings (and shell/cwd for local profiles).
- Serial and raw-TCP session specs crashed the session manager on
  open (the diagnostics argv read missing spec keys).
- `cli.rkt` / `mcp.rkt` failed to load since the backend/ layout move
  (stale require paths), so `raco test backend/` was red on a clean
  checkout.
- Transfer spawns resolve sidecar binaries to absolute paths before
  launch — Racket's subprocess never consults PATH (same seam the
  0.7.0 runproc fix covered), which had made every queued transfer
  fail with ENOENT.

## [0.8.0] — 2026-11-09

### Fixed

- The Linux distribution matrix actually ships now: the release
  pipeline installs the packaging toolchains and uploads deb, rpm and
  AppImage as separate assets alongside the tar.gz (v0.7.0 and earlier
  shipped Linux as tar.gz only — the 0.4.0 entry below claimed the
  matrix prematurely; that claim was wrong until now). Windows adds
  the WiX MSI next to the portable zip (WiX pinned to v5.0.2, matching
  the family pipeline; v7 gates builds behind the OSMF EULA).
- The release pipeline now dispatches the Pages deployment explicitly
  after pushing the update manifest — a GITHUB_TOKEN push never
  triggers other workflows, so the live manifest silently stayed on
  the previous release after every tag.

## [0.7.0] — 2026-11-09

### Added

- AI-drafted snippets: describe the intent in the snippet editor and
  the command field fills from the AI draft, editable before saving.
- ⌘K palette: save a command draft as a snippet (tagged `ai`).
- Agent surface: CLI gains `logs`, `evidence <logfile>` (bounded tail
  + sha1 of a session log, `.cast` recordings supported) and
  `summarize [file|-]` (handover digest through the governed AI path);
  MCP gains the matching `list_logs`, `failure_evidence` and
  `session_summary` tools. One evidence implementation
  (`backend/evidence.rkt`) shared by app, CLI and MCP; log names are
  validated against the session-logs directory — the agent surfaces
  never read arbitrary paths.
- SFTP: recursive directory upload — drop folders onto the manager or
  use the folder picker; one batch sftp run transfers the whole tree
  (`-mkdir` tolerant of existing dirs, per-file ≤10 MiB, tree ≤50 MiB).
  Relative paths are sanitized (no absolute, no `..`) before anything
  is written; plain-file drops keep their per-file toasts.
- Agent surface: honest run timeouts — CLI `run --timeout N` (exit 124,
  timeout(1) convention) and MCP `run_command` `timeout` seconds
  (default 300); a deadline kill is reported as a timeout, never as a
  borrowed exit code. `backend/runproc.rkt` shares the watchdog
  implementation and fixes a latent spawn bug: bare binary names from
  `ssh-argv` were resolved against the cwd only (Racket's subprocess
  never consults PATH), so `run`/`run_command` failed from any
  directory without an ssh in it.

## [0.6.0] — 2026-11-06

### Added

- Host latency probe: parallel TCP-handshake timings with per-host
  badges (green <100 ms / amber <500 ms / red or × otherwise).
- Per-tab broadcast input: toggle on a tab with two+ panes and every
  keystroke fans out to all of them.
- Session recording: pane ⏺ writes asciinema v2 (.cast) — playable
  with `asciinema play`.
- Forwarding rules auto-start: bound rules start when their host
  connects (per-rule opt-in, ⏻ marker in the list).

## [0.5.0] — 2026-11-06

### Added

- Quick Connect: `user@host:port` one-shot from the Hosts view —
  connect without saving a profile.
- Tabs drag to reorder; remote window titles rename tabs live (OSC
  0/2 extraction across stream chunk boundaries).
- ⌘/ opens a keyboard-shortcuts overlay; ⌘N opens a local shell.
- The ⌘K palette doubles as a launcher — empty intent lists hosts.
- SFTP: drop files onto the manager to upload (per-file toasts).
- Host editor: Duplicate (save-as-copy).

## [0.4.0] — 2026-11-06

Commercial completeness, minus signing (deferred by owner decision).

### Added

- Linux distribution matrix complete: AppImage + deb + rpm join the
  tar.gz (toolchains installed in the release pipeline).
- Split panes resize by dragging the divider; pickers navigate with
  arrow keys.
- Session log archive UI in settings (list/download/delete).
- Passphrase-wrapped encrypted export/import (PBKDF2 250k -> AES-GCM,
  self-describing container).
- FIDO2 hardware key generation options (ed25519-sk / ecdsa-sk).
- COMMERCIAL-CHECKLIST.md — the launch gates, signing deferred.

## [0.3.0] — 2026-11-06

The commercial-polish release: a designed system under the tool, and
the update chain.

### Added

- Design tokens: 4pt spacing grid, type scale (caption/body/title),
  semantic surface layers, consistent radii.
- Control system: primary/quiet/danger button hierarchy with designed
  hover/pressed/disabled states; global keyboard focus ring.
- Materials: modal dim+blur and entrance motion; toast notifications;
  promise-based in-app confirm dialogs replace window.confirm/alert.
- Updater: notify-and-open — the release pipeline publishes an update
  manifest to patchbay.jrtx.site, the app checks it (1 h cache,
  semver compare) and offers a dismissible banner. Silent auto-install
  waits for the 1.0 signed chain.
- M2 additions: snippet groups + broadcast run, key import and
  public-key distribution, session summary, failure-evidence export,
  session logging to file.

## [0.2.0] — 2026-11-05

M1 complete: the commercial core. First packaged release — macOS
(arm64/x64), Windows and Linux artifacts from the release pipeline.

### Added — M1 complete (commercial core)

- Product spec (docs/PRODUCT-SPEC.md): Termius-parity feature matrix,
  UI layout, milestone mapping.
- Neutral tool skin: hueless grayscale chrome, dark default, one
  restrained accent; SF-style monochrome icon set; Termius-derived
  pilot-dark terminal theme.
- Commercial UI shell: activity bar (hosts/SFTP/forwarding/snippets/
  keys/known-hosts/settings), group-tree sidebar with search, session
  tabs with split panes, collapsible AI panel, ⌘K command palette,
  bilingual UI (zh/en), light/dark/system theme.
- Hosts: full CRUD (auth, jump chain, startup command, keepalive,
  per-host terminal font size), `~/.ssh/config` import (concrete
  entries only, dedup), JSON export/import.
- Terminal floor: xterm.js with search, clickable links, copy on
  select, reconnect affordance, six theme packs, global + per-host
  font sizes; sessions stream over GLZ1 with scrollback replay.
- Port forwarding: saved rules drive `ssh -N -L/-R/-D` sidecars under
  the app custodian; start/stop/status live in the Forwarding view.
- Key manager: inventory (permissions/size), ssh-keygen generation,
  fingerprint disclosure, public-key-only content, guarded deletion.
- Known-hosts manager: search + index-based atomic removal.
- Transports beyond SSH: telnet and mosh sidecars (availability-
  gated), serial through a one-shot termios configuration with plain
  file ports (baud/parity/stop/data bits; smoke-tested against a pty
  stand-in; read leg validates on hardware), broadcast input with
  per-session results.
- SFTP: batch-mode sidecar operations (list/mkdir/rm/rmdir, inline
  download/upload with a 10 MiB cap) in the file manager view.
- AI governance in the UI: redaction preview before every send, ⌘K
  drafts insert-only (never auto-run), BYOK presets from the backend
  route, connectivity test, 0600 key custody with __SAVED__ sentinel.
- Agent surface: `cli.rkt` (hosts/snippets/transports [--json], one-
  shot run with honest exit codes) and `mcp.rkt` (stdio JSON-RPC MCP
  server: list_hosts, list_snippets, run_command).

## [0.1.0] — 2026-11-04

Project inception. The vertical slice is proven end to end: the Racket
backend streams a real PTY session (script(1) forkpty bridge on Unix,
ConPTY design on Windows) to an xterm.js frontend over GLZ1, with host
and snippet storage, BYOK AI settings with redaction, and the family
product surface (bilingual README, pricing plan, homepage, CI).

### Added

- Glaze backend: hosts/snippets SQLite store, terminal session manager
  with scrollback replay, streaming terminal byte channel, OpenSSH
  sidecar orchestration (`backend/ssh.rkt` seam), AI settings/test/
  generate/explain routes with redaction preview.
- PTY backends: `script(1)` forkpty bridge for macOS/Linux; ConPTY
  backend for Windows (validated on the Windows leg).
- Frontend: Vite + React + TypeScript app with xterm.js terminal view,
  host list, local shell entry; typed bridge with native/HTTP dual
  transport and shared streaming line protocol.
- AI: BYOK provider presets (GLM, DeepSeek, Qwen, Kimi, Doubao,
  SiliconFlow, OpenAI, Anthropic, Ollama) registered into Switchboard;
  0600 settings custody; redaction engine with preview.
- Product surface: bilingual README and pricing plan, architecture
  decision record, agent contract, product homepage, CI and release
  workflows.

[Unreleased]: https://github.com/turlamai/patchbay/compare/v0.9.0...HEAD
[0.9.0]: https://github.com/turlamai/patchbay/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/turlamai/patchbay/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/turlamai/patchbay/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/turlamai/patchbay/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/turlamai/patchbay/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/turlamai/patchbay/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/turlamai/patchbay/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/turlamai/patchbay/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/turlamai/patchbay/releases/tag/v0.1.0
