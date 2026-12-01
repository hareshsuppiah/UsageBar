# UsageBar

A native macOS menu-bar app that shows how much of your AI allowance is left. Press **Control–Command–U** to open the dashboard, and press it again to hide it. For a quick check, the menu bar shows Claude, Codex and the latest Gemini weekly reading when available.

<img src="docs/dashboard.png" width="380" alt="Example UsageBar dashboard with Claude, Codex and Antigravity quota bars. The simulated Gemini weekly allowance is 42 percent remaining.">

*This is the native dashboard rendered with invented readings. Both screenshots in this README use simulated data.*

## Run it on your Mac

You need macOS 13 or later and Xcode with the macOS SDK. Open `UsageBar.xcodeproj`, choose the **UsageBar** scheme and **My Mac**, then press **Command–R**. You can also build and launch it from the project directory.

```sh
xcodebuild -project UsageBar.xcodeproj -scheme UsageBar \
  -configuration Release -derivedDataPath build build
open build/Build/Products/Release/UsageBar.app
```

Click the menu-bar text to open the popover. The global shortcut opens a separate panel you can move. If another app owns the shortcut, UsageBar tries **Control–Option–Command–U**. Settings shows the registered shortcut and includes **Launch at login**. If you use launch at login, keep the built app in a stable location such as Applications.

## Read the bars

A solid bar shows the percentage of quota left. For example, a weekly bar at **42% left** means 58% has been used. Where the provider supplies a reset time, the countdown shows when the window resets and the thin tick marks the fraction of time left in the window. A hatched row with a status in place of a percentage means the app has no current reading for that period.

| Section | Source | How to get a reading |
| --- | --- | --- |
| Claude | T3’s local Claude quota cache or the optional Claude Code status-line helper | Use Claude in T3 or complete a Claude Code response after setting up the helper. A named weekly row appears when the source supplies one. |
| Codex | Rate-limit records in local Codex sessions | Use Codex on this Mac. The panel displays each reported window independently. |
| Antigravity | A saved report from the Antigravity CLI | Sign in to the CLI and click **Update Antigravity**. Gemini and the Claude/GPT group have separate allowances. |
| OpenAI API | Organization usage and costs | Add an organization Admin key in Settings if you want API billing data. The Codex subscription section works independently. |

UsageBar rereads local sources every five minutes. **Update Antigravity** runs the installed `agy` CLI on demand, checks its version (1.1.11 or later), and requests `agy -p /usage --output-format json` from an empty temporary directory. The timestamp beside the button belongs to that snapshot. The panel and the Gemini weekly menu-bar label share the same reading.

## Optional Claude Code setup

If T3 already supplies your numbers, you can skip this step. Otherwise, build the included status-line helper from the project directory.

```sh
support="$HOME/Library/Application Support/UsageBar"
mkdir -p "$support"
xcrun swiftc -parse-as-library -O Support/ClaudeStatusLine.swift \
  -o "$support/claude-statusline"
```

Merge this field into your Claude Code user settings at `~/.claude/settings.json`. Keep any other settings already present.

```json
{
  "statusLine": {
    "type": "command",
    "command": "\"$HOME/Library/Application Support/UsageBar/claude-statusline\""
  }
}
```

If you already use a custom status line, run the helper with `--forward` and pipe its output to your existing command. That preserves the JSON input for the existing formatter. After Claude Code receives rate-limit data, reopen UsageBar. The helper saves quota windows and their reset times. The separate **Token history** disclosure shows local token counts.

## Optional OpenAI API budgets

In **Settings**, enter an organization Admin key with access to usage and costs, then choose **Save to Keychain**. An organization owner can create the key in the OpenAI API platform’s organization settings. Keep the secret out of source files and issue reports.

The API section displays the organization’s reported daily cost and completion token counts. If you also enter a personal five-hour or seven-day token budget, UsageBar adds input and output tokens across the last 5 or 168 complete UTC hours and calculates the percentage of that budget remaining. For example, 44,000 tokens against a 100,000-token budget leaves **56%**. The budget is a display preference and spending can continue after it reaches zero.

<img src="docs/api-budgets.png" width="380" alt="Simulated OpenAI API section showing 56 percent remaining on a five-hour budget and 82 percent on a weekly budget.">

## Data and privacy

UsageBar reads the following files locally under your home directory. These paths describe the app’s inputs. Installing the project does not populate them.

| Path | Purpose |
| --- | --- |
| `~/.codex/sessions/` | Codex quota windows |
| `~/.claude/projects/` | Claude token history |
| `~/.t3/caches/claudeAgent.json` | T3’s saved Claude quota reading |
| `~/Library/Application Support/UsageBar/claude-limits.json` | Optional Claude Code quota snapshot |
| `~/antigravity-usage.json` | Most recent saved Antigravity report |

The app has no analytics service. Its own network requests go to OpenAI’s organization costs and completions-usage endpoints when you configure an Admin key. The key lives in macOS Keychain and **Clear key** removes it. The separately installed Antigravity CLI handles its own authentication and Google connection when you request an update.

## Finding your way around the source

- `UsageBar/UsageBarApp.swift` creates the menu-bar item, registers the shortcut and manages the panel.
- `UsageBar/ContentView.swift` draws the dashboard, quota bars and settings.
- `UsageBar/UsageStore.swift` reads provider data and computes the menu-bar summary.
- `UsageBar/AntigravityCLI.swift` runs the manual update. `UsageBar/KeychainHelper.swift` stores the optional API credential.
- `Support/ClaudeStatusLine.swift` builds separately and captures the quota fields supplied by Claude Code.
