# Command center

One screen that shows what my local Claude Code agents found and what I should do next.
It has two views of the same data:

- **HTML page**: self-contained, reloads every 5 minutes. Keep it in a pinned browser tab or window.
- **Avalonia desktop app**: redraws when the data file changes. It has a tray icon that turns red on a new
  alert, a compact always-on-top mode, and links to PRs, tickets and reports.

```
agent state files ─┐
Run-Agent digest ──┼─▶ Update-CommandCenter.ps1 ─▶ command-center.json ─▶ Avalonia app (file watcher)
GitHub / Jira ─────┘    (every 5 min, read-only)  └▶ command-center.html (browser)
```

The collector is read-only: it never writes to GitHub or Jira.

## What it shows

| Section | Content |
|---|---|
| Status | ✕ red = an alert that is new in the last 24 h · ▲ amber = open alerts · ✓ green = no alerts |
| Do next | The top 5 alerts and actions. Alerts come first, then higher scores, then new items. One entry per link. |
| Sources | One card per agent, plus "My open PRs" and "Jira hygiene". Each card shows when the agent last checked in and marks it STALE after two missed intervals. |
| Needs human | Checks that this tool cannot do (rows from the settings file). |

Severity: **alert** = something broke or is dangerous (failed agent run, incident, an agent's state file
that cannot be read). **action** = you have something to do (failing CI, a draft fix PR to review, tickets
waiting for you, a GitHub or Jira query that failed). **info** = context only.

A source that fails to read becomes an item on its card and in the top 5, so a broken source never shows
as "No alerts". Its agent-health checks (stale, failed run) still run.

If the collector stops, both views say how old the data is after 15 minutes, and the tray icon turns gray.

## Data sources

The agent adapters read the state files of my own agents. They are examples: change them for your own agents.

| Source | Reads |
|---|---|
| `scalyr-error-watch` | `status.log`, `state.json` findings seen in the last 48 h, newest report |
| `ticket-refinement` | Live `twg` query of the queue with comments (`ticketRefinement.jql`); `status.log` for the last cycle; newest report |
| `pr-review-watch` | `state.json` (PRs reviewed in the last 7 days), `review-stats.jsonl`, `agent-config.json` owner |
| `signal-to-fix` | `sweep-ledger.json` (last 3 days) |
| `spec-sync` | `state.json` (open sync PR, last run), `agent-config.json` repo |
| Agent health | Digest `%LOCALAPPDATA%\claude-agents\digest\<date>.md` (one line per check) and newest `logs\<agent>-*.log` (`end … exit=N`) |
| My open PRs | One `gh api graphql` search: `is:pr is:open author:@me` with review decision and check status |
| Jira hygiene | `twg jira workitem query` for each JQL query in the settings file |

An agent without a folder under `agentsRoot` gets no card.

## Requirements

- Windows, PowerShell 7 (`pwsh`)
- .NET 10 SDK (to publish the app)
- `gh` CLI, signed in (for "My open PRs")
- `twg` CLI, signed in (only for Jira queries)

## Install

```powershell
Copy-Item collector\command-center.settings.example.json "$env:LOCALAPPDATA\claude-agents\command-center\command-center.settings.json"
# edit the settings file, then:
pwsh -NoProfile -File .\Install-CommandCenter.ps1
```

The installer is safe to re-run. It publishes the app to `%LOCALAPPDATA%\Programs\CommandCenter`, registers
two scheduled tasks under `\Claude\` (the collector every 5 minutes, the app at logon), runs the collector once
and starts the app. Use `-SkipApp` for the HTML page only.

## Settings

`%LOCALAPPDATA%\claude-agents\command-center\command-center.settings.json`. Every key is optional.

| Key | Default | Meaning |
|---|---|---|
| `agentsRoot` | `%USERPROFILE%\.claude` | Folder with one subfolder per agent |
| `runnerRoot` | `%LOCALAPPDATA%\claude-agents` | Folder with `digest\` and `logs\` |
| `outputDir` | `<runnerRoot>\command-center` | Where `command-center.json` and `seen.json` go |
| `htmlPath` | `<outputDir>\command-center.html` | Where the HTML page goes |
| `agents` | the five agents above | `{ "<agent>": { "title", "intervalMinutes", "weekdaysOnly" } }` |
| `github.myOpenPrs` | `true` | `false` skips the GitHub search |
| `jira.browseUrl` | none | Prefix for ticket links, for example `https://your-site.atlassian.net/browse/` |
| `jira.queries` | none | `[{ "title", "jql", "severity": "action" or "info", "score" }]` |
| `ticketRefinement.jql` | none | Your refinement queue. Each ticket whose newest relevant comment is the agent's question is listed live: "Answer" when you are the Reporter, "Nudge" after 3 working days for other Reporters. Without it, the card shows the count from the agent's log. |
| `ticketRefinement.signature` | `Claude Ticket Refinement Agent` | Text that marks the agent's own Jira comments |
| `needsHuman` | none | `[{ "title", "reason" }]` rows to always show |

## App

`CommandCenter.exe [path\command-center.json] [--compact] [--size 1600x900] [--screenshot out.png]`

- The layout follows the window width: from 1500 px, Do next and Needs human form a left rail beside the
  source cards. Below that they stack. Cards pack into as many columns as fit at about 380 px each.

- Closing the window hides it to the tray. Use the tray menu's **Exit** to quit.
- Only one copy runs. Starting it again (for example from a desktop shortcut) shows the running copy's window.
- **Compact** shows only the top 5 in a small window that stays on top.
- **Refresh** runs the collector task now.
- `--screenshot` renders the window to a PNG and exits (for checking the layout). `--size` sets the window size first.

## Test

```powershell
pwsh -NoProfile -File collector\tests\Test-Collector.ps1
```

It builds fake agent state in a temp folder, runs the collector offline twice with a fixed clock, and checks
the output: severities, staleness, hidden items, ranking, HTML escaping, and "new alert turns the status red".

## Uninstall

```powershell
Unregister-ScheduledTask -TaskPath '\Claude\' -TaskName 'Command Center - collect' -Confirm:$false
Unregister-ScheduledTask -TaskPath '\Claude\' -TaskName 'Command Center - app' -Confirm:$false
Remove-Item "$env:LOCALAPPDATA\Programs\CommandCenter" -Recurse
```
