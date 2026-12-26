# Patchbay

**English** · [中文](README.zh-CN.md)

A local-first terminal and embedded-device workbench for macOS, Windows and Linux.

[![CI](https://github.com/turlamai-labs/patchbay/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/patchbay/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/turlamai-labs/patchbay)](https://github.com/turlamai-labs/patchbay/releases) [![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

> 📖 **Product homepage**: [patchbay.jrtx.site](https://patchbay.jrtx.site)

Patchbay combines seven connection kinds (SSH, Mosh, Telnet, raw TCP,
Serial, Local Shell and ADB) with host management, snippets, port
forwarding, device file transfers and external debug-tool launch flows.
SSH uses system OpenSSH, including agent authentication, ProxyJump and
known_hosts. An optional AI assistant drafts commands and explains output
using your own model API key and redaction.

**Human-first. Agent-native. Local by design.**

## Start here

Patchbay is a development preview. The Racket backend streams terminal
sessions to an xterm.js frontend over GLZ1. The current product includes
serial monitoring, device file transfers, external debugger launch,
host/key/forwarding/snippet management, the optional AI panel and the
agent surface below. See Releases for the latest published version.

- Product spec (feature matrix + UI layout): [docs/PRODUCT-SPEC.md](docs/PRODUCT-SPEC.md)
- Architecture: [ARCHITECTURE.md](ARCHITECTURE.md)
- Development: [AGENTS.md](AGENTS.md)

## Install

Download from
[Product page](https://patchbay.jrtx.site/) — installers are served through `dl.jrtx.site`, with [GitHub Releases](https://github.com/turlamai-labs/patchbay/releases/latest) as the fallback and the source of release notes —
an installer and a portable archive per platform, built from source by
GitHub CI:

| Platform | Installer | Portable archive |
|---|---|---|
| macOS (Apple Silicon + Intel) | `patchbay-<version>-macos-<arch>.dmg` | `patchbay-<version>-macos-<arch>.zip` |
| Windows 10/11 (x64) | `patchbay-<version>-windows-x64.msi` | `patchbay-<version>-windows-x64.zip` |
| Linux x64 | `patchbay-<version>-linux-x64.deb` · `.rpm` · `.AppImage` · `.flatpak` | `patchbay-<version>-linux-x64.tar.gz` |
| Linux arm64 | `patchbay-<version>-linux-arm64.deb` · `.rpm` · `.AppImage` · `.flatpak` | `patchbay-<version>-linux-arm64.tar.gz` |

Every release publishes one verified `SHA256SUMS` covering all sixteen
payloads; per-file `.sha256` sidecars remain CI artifacts instead of
duplicate release downloads.

**Distribution trust — the honest current state:** macOS builds use an
**ad-hoc signature** (no Developer ID signing, no notarization) — on
first launch, right-click → Open. The Windows MSI is **unsigned**, so
SmartScreen may show a warning — choose More info → Run anyway. The
installer binaries carry no OS-level publisher signature; get packages
only from the official Releases page and verify the published
SHA-256 checksums. Two verifiable signals exist on top: every
versioned payload is covered by a build-provenance attestation
(GitHub artifact attestations, `gh attestation verify`), and the
update feed is an Ed25519-signed manifest the app verifies against an
embedded public key.

**Updates are notify-only.** On startup the app fetches the
Ed25519-signed `update-manifest.json` from GitHub Releases
(`releases/latest/download/…`), verifies the signature and key id
against the key embedded in the backend, and, when a newer version
exists, shows a banner that links to the release page. Nothing is
downloaded or installed automatically — the behavior is unchanged
from the 0.8.0 notify-and-open banner; what changed is the trust
chain, from an unsigned convenience pointer to a signature the app
can actually verify. (The unsigned manifest at patchbay.jrtx.site
stays up for 0.8.0-and-older clients only.)

To build from source instead, see [Development](#development).

## How it works

```
apps/desktop   Vite + React + TypeScript frontend, xterm.js terminal
backend/       Racket CS engine on Glaze (GLZ1 typed RPC + streams)
  pty/         pseudo terminals: script(1) forkpty bridge (Unix),
               ConPTY (Windows)
  ssh.rkt      OpenSSH sidecar orchestration — the transport seam
  ai/          BYOK presets, redaction, Switchboard LLM calls
  store.rkt    hosts / snippets on SQLite
packages/core  shared TypeScript bridge (typed RPC + streaming client)
```

- **Real terminals** — a pseudo terminal per session, so ssh agent
  prompts, TUI programs and password prompts behave exactly as in a
  native terminal.
- **The system OpenSSH as the transport** — agent forwarding, ProxyJump,
  config-file compatibility and new key exchange algorithms come free.
  The engine layer is a clean seam: an in-process SSH stack can replace
  the sidecar later without touching sessions, store or UI.
- **AI that proposes, never executes** — command drafts and output
  explanations flow into the terminal only when you send them. Every AI
  send path is redacted (private keys, tokens, credentials) and the
  redaction preview shows exactly what would leave the machine.
- **Your keys, your provider** — BYOK with presets for GLM, DeepSeek,
  Qwen, Kimi, Doubao, SiliconFlow, OpenAI, Anthropic and local Ollama.
  Keys live in a 0600 settings file inside the app data directory, are
  held by the Racket backend and never enter the webview.

## Agent surface

Agent-native means coding agents get the same truths as the UI, through
a deterministic CLI and an MCP server (stdio JSON-RPC) — both over the
same local store, no network unless you invoke `run`, exit codes that
never lie, JSON on `--json`:

```bash
racket backend/cli.rkt hosts --json                      # host profiles
racket backend/cli.rkt run web-1 "systemctl is-active nginx"   # one-shot over system ssh
                                                 #   add --timeout N to bound it (exit 124)
racket backend/cli.rkt logs                              # session-log files (opt-in logging)
racket backend/cli.rkt evidence web-1-0000000001.log     # bounded tail + sha1 — the citable failure dump
echo "<output>" | racket backend/cli.rkt summarize -     # handover digest (BYOK key required)
racket backend/cli.rkt xmodem-send COM3 build/fw.bin       # XMODEM to a board bootloader (--baud N, --checksum)
racket backend/mcp.rkt                                   # MCP: list_hosts, run_command, list_snippets,
                                                 #      list_logs, failure_evidence, session_summary, xmodem_send
```

Two more engine features are reachable through the app's local API
(`api/trigger/*`, `api/share/*`) and not yet from the UI: **string
triggers** (watch a session for a string, then send a command, play a
sound or open a URL) and **sharing a session to a local TCP port** (a
script or another agent reads the stream and types into the session).

Evidence and summaries are the agent feedback loop: after a failed
`run`, `evidence` yields a bounded, fingerprinted dump an agent can
cite; `summarize` condenses a long session for handover. Both work
from the on-disk session logs the app writes on opt-in.

## Development

```bash
pnpm install
pnpm build          # frontend → apps/desktop/dist
raco glaze dev      # native window (or PATCHBAY_TRANSPORT=http)
raco test backend/  # unit + pty smoke tests
raco glaze schema check
```

## License

[AGPL-3.0](LICENSE) — the source stays open and copyleft. Product development is focused on SSH reliability, credential custody, accessibility and verified platform packaging; no paid product gate is planned.

### MCP

Install the pinned transport before running `racket backend/mcp.rkt` from source. Send a complete initialize request and `notifications/initialized` before tool calls. Tool results now use the standard `result.content` shape.

```sh
raco pkg install --auto --no-docs --name mcp-stdio 'https://github.com/turlamai-labs/mcp-stdio.git#daa11419a56ca9f8a49c6b1673306c0fe9301fdd'
```
