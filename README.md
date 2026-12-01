# QuotaWatch

A lightweight native macOS SwiftUI menu bar widget that displays your remaining weekly (and short-term 5-hour) subscription token/quota allocation and reset countdowns for:

- **Claude Code** (`C`) — reads your local OAuth session from macOS Keychain (`Claude Code-credentials`) or `~/.claude/.credentials.json` and queries Anthropic's OAuth usage endpoint.
- **Antigravity** (`A`) — discovers the running local Antigravity language server (`GetUserStatus`) and summarizes remaining quota pools & reset timers.
- **Codex** (`X`) — reads `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`) and queries OpenAI's ChatGPT usage endpoint (`wham/usage`).

## Features

- **Live menu bar summary**: `C 78% · A 64% · X 91%` directly in the macOS top menu bar (or switchable to Icon-only mode in settings).
- **Rich popover**: Color-coded progress bars (green ≥ 50%, orange 20–49%, red < 20%), weekly + 5-hour rolling windows, exact reset countdowns (`3d 14h · Thu 09:00`), and per-model pool breakdowns.
- **Zero-config local auth**: Reuses your existing signed-in sessions automatically.
- **Resilient caching**: Preserves last known values if Antigravity is closed or an endpoint temporarily rate-limits.
- **Launch at login** toggle and configurable refresh interval (2 / 5 / 15 / 30 min).

## Build & Run

Requires macOS 14+ and Swift 6+.

```bash
# Run unit tests
swift test

# Build and package standalone .app bundle
chmod +x scripts/bundle.sh
./scripts/bundle.sh

# Launch the menu bar widget
open build/QuotaWatch.app
```

To install permanently:

```bash
cp -R build/QuotaWatch.app /Applications/
open /Applications/QuotaWatch.app
```

## Notes

- **Keychain prompt**: On first launch, macOS may ask whether to allow `QuotaWatch` to read the `Claude Code-credentials` Keychain item. Click **Always Allow** so background refreshes work silently.
- **Antigravity**: Quota refreshes while Antigravity is open; when closed, the widget keeps your last fetched snapshot visible.
