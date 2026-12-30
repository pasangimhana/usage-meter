# Usage Meter

One menu bar popover for remaining AI coding plan and API usage limits on this Mac: Antigravity, OpenCode, Claude, Codex, Cursor, Kimi, and Grok. Native Swift (AppKit status item + SwiftUI popover), no Xcode needed. Part of the personal-tools suite: the suite's black-tile icon, monochrome dark theme, Inter and Geist Mono.

![Usage Meter](docs/hero.png)

The popover shown above is a real offscreen render from `UsageMeter preview docs/screenshot.png --sample`, which uses fixture data and never reads real accounts. Raw render: [`docs/screenshot.png`](docs/screenshot.png).

## What it tracks

| Provider | How usage is read |
|---|---|
| Antigravity | `agy` / OpenBot managed `antigravity` `usage --json` in an isolated temporary `HOME` across `~/.gemini` and T3 / OpenBot profiles (grouped model limits) |
| OpenCode | `opencode.db` Console OAuth (`x-opencode-org-id`) & Go key, `OPENCODE_API_KEY`, or `auth.json` via `opencode.ai/zen/go/v1/usage` |
| Claude | `claude` CLI stream-json `get_usage` control request across `~/.claude*` and OpenBot profiles (with OAuth endpoint fallback) |
| Codex | `~/.codex*` `auth.json` via `chatgpt.com/backend-api/wham/usage`, with `codex app-server` `account/rateLimits/read` token-refresh fallback |
| Cursor | Keychain `cursor-access-token` or `~/.cursor/auth.json` via `api2.cursor.sh` (`GetCurrentPeriodUsage` + `GetPlanInfo`) |
| Kimi | `~/.kimi-code` / `~/.kimi` `config.toml` credentials via `api.kimi.com/coding/v1/usages` |
| Grok | `~/.grok/auth.json` via `grok agent stdio` ACP `_x.ai/billing` |

Providers with no signed-in account or API key on this Mac stay hidden from the popover.

### Usage history (24h / 7 days / 30 days)

A **Usage** card sits between the overview rings and the provider sections, showing token usage and estimated cost ("at API prices" — plan accounts are not billed this amount) computed from local agent logs.

| Source | Local log location |
|---|---|
| Claude | `<config dir>/projects/**/*.jsonl` across discovered Claude config dirs (handles streaming duplicates, advisor iterations, and 1h cache writes) |
| Codex | `<home>/sessions/**/*.jsonl` and `.jsonl.zst` (decompressed via `zstd -dc`; counted as unread if `zstd` is missing) across discovered Codex homes (tracks cumulative deltas, fork suppression, `token_usage_record` ledger, and cross-file shared sessions) |
| OpenCode | `$XDG_DATA_HOME/opencode/opencode*.db` (default `~/.local/share/opencode`), read-only (`message` and `session_message`, with fork dedupe; legacy `storage/message` JSON folder is skipped) |
| Antigravity | `*.db` under `conversations/` (or the directory itself) in `~/.gemini/{antigravity,antigravity-cli,antigravity-ide,antigravity-backup,antigravity-acp}`, `~/.config/antigravity`, and `~/.t3/userdata/providers/antigravity/*/antigravity-acp` (read-only protobuf reader with candidate union-merge) |
| Grok | `$GROK_HOME/sessions/**/updates.jsonl` (default `~/.grok/sessions`) |

Cursor and Kimi keep no local token logs and are left out of usage history.

Model pricing comes from LiteLLM's `model_prices_and_context_window.json` (plain GET, cached for 24h; stale copy used offline). Models with no rate are counted as unpriced (`—`) rather than given an invented cost.

### Health and pace

Quota health is told apart by shape, matching `UsageMeter status`: ● ok, ▲ low (at or below `warnRemainingPercent`, default 25%), ✕ exhausted (0% left) or error (the only red), ○ unavailable.

Concentric overview rings show each provider's longer window (outer ring, e.g. Weekly) and shorter window (inner ring, e.g. 5-hour session). When pace lines are toggled on (**eye button** or **⋯ › Show Pace Lines**), ticks mark where remaining usage would sit if spent evenly across the window, and flat meters show the delta against that pace.

## Build and run

```sh
./scripts/build.sh            # release build -> "build/Usage Meter.app" (ad-hoc signed)
./scripts/build.sh --install  # copy to ~/Applications and relaunch
node scripts/make-icon.mjs    # regenerate Resources/AppIcon.png and the menu bar template (gauge mark)
```

Bundle ID `com.pasangimhana.usagemeter`. Launch at login: **⋯ › Launch at Login**.

Inter (400/500/600) and Geist Mono (400) ship in `Resources/Fonts` and are registered at launch. The theme lives in `Sources/UsageMeter/Theme.swift`.

### CLI

```sh
UsageMeter status [--json]                               # remaining limits for every enabled provider
UsageMeter usage [--json]                                # alias for status
UsageMeter history [24h|7d|30d] [--json] [--as-of ISO]   # token usage & cost from local logs (default 7d)
UsageMeter providers                                     # all supported providers and detected local accounts
UsageMeter preview out.png [--sample]                    # offscreen render of the popover (--sample uses fixture data)
UsageMeter selftest                                      # run built-in history parser, cache, and pricing checks
```

The binary is `~/Applications/Usage Meter.app/Contents/MacOS/UsageMeter`.

## Data folder

Persistent cache and pricing data live in `~/Library/Application Support/Usage Meter/` (`usage-history-cache-v1.json`, `usage-summary-cache-v1.json`, `model-rates.json`). Set `USAGE_METER_USER_DATA` to override the folder (used for isolated tests).

## Config

`~/.config/usage-meter/config.json` (**⋯ › Edit Config…** writes the defaults first):

- `enabledProviders`: provider IDs to poll (`antigravity`, `opencode`, `claude`, `codex`, `cursor`, `kimi`, `grok`)
- `pollSeconds` (closed) and `pollSecondsWhenOpen` (popover open)
- `warnRemainingPercent` (default `25`)
- `showMenuBarPercent`: initial value for showing the lowest remaining % next to the menu bar icon
- `discoverExtraAccounts`: automatically look for additional profile directories
- `antigravityCli`: optional path override for the Antigravity CLI
- `opencodeApiKey`: optional API key for OpenCode usage
- `codexHomes`: extra Codex home directories to include
- `claudeConfigDirs`: extra Claude config directories to include
