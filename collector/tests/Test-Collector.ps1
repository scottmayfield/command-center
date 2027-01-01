# Self-check for Update-CommandCenter.ps1: builds fake agent state in a temp folder, runs the collector
# offline twice with a pinned clock, and asserts on command-center.json and the HTML.
# Run: pwsh -NoProfile -File collector\tests\Test-Collector.ps1   (exit 0 = pass)
$ErrorActionPreference = 'Stop'
$collector = Join-Path $PSScriptRoot '..\Update-CommandCenter.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) "cc-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$agents = Join-Path $root 'agents'
$runner = Join-Path $root 'runner'
$out = Join-Path $root 'out'
$now = [datetimeoffset](Get-Date -Year 2027 -Month 1 -Day 4 -Hour 12 -Minute 0 -Second 0 -Millisecond 0)   # a Monday
$failures = [Collections.Generic.List[string]]::new()
function Assert([bool]$condition, [string]$message) { if (-not $condition) { $failures.Add($message) } }
function Write-Fixture([string]$path, [string]$text) {
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    Set-Content -Path $path -Value $text -Encoding utf8
}
function Utc([double]$hoursAgo) { $now.AddHours(-$hoursAgo).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
function Stamp([double]$hoursAgo) { $now.AddHours(-$hoursAgo).ToString('yyyyMMdd-HHmmss') }

# --- fake agents ---
Write-Fixture "$agents\scalyr-error-watch\status.log" "$(Utc 1) 2 flags, 2 findings (1 new/escalated/recurred), action: none"
Write-Fixture "$agents\scalyr-error-watch\reports\2027-01-04-1600.html" '<p>report</p>'
Write-Fixture "$agents\scalyr-error-watch\state.json" (@{ findings = @{
            'svc|incident' = @{ title = 'Writes lost </script><b>x</b>'; decision = 'INCIDENT'; lastSeen = (Utc 1) }
            'svc|noise'    = @{ title = 'Known noise'; decision = 'NOISE'; lastSeen = (Utc 1) }
            'svc|old-bug'  = @{ title = 'Old bug'; decision = 'BUG'; lastSeen = (Utc 72) }
        } } | ConvertTo-Json -Depth 5)

Write-Fixture "$agents\ticket-refinement\status.log" (@(
        "$(Utc 3) live 1 acted: EX-1 questions; 0 deferred; needs Someone: 4"
        "$(Utc 2) live OK: no actions"
        "$(Utc 1) NO_CHANGE"
    ) -join "`n")

Write-Fixture "$agents\pr-review-watch\agent-config.json" '{ "owner": "example-org" }'
Write-Fixture "$agents\pr-review-watch\state.json" (@{
        'repo-a#10' = @{ reviewedAt = $now.AddDays(-2).ToString('yyyy-MM-dd'); postedTitles = @('one'); note = 'posted one' }
        'repo-a#1'  = @{ reviewedAt = $now.AddDays(-10).ToString('yyyy-MM-dd'); postedTitles = @(); note = 'old' }
    } | ConvertTo-Json -Depth 5)

Write-Fixture "$agents\signal-to-fix\sweep-ledger.json" (@{
        'EX-5' = @{ run = "$($now.ToString('yyyy-MM-dd'))-0900"; verdict = 'FIXED-DRAFT-PR'; pr = 'https://github.com/example-org/repo-a/pull/11'; confidence = 'high' }
        'EX-6' = @{ run = "$($now.ToString('yyyy-MM-dd'))-0900"; verdict = 'DROPPED'; reason = 'owned by another team' }
        'EX-7' = @{ run = "$($now.AddDays(-9).ToString('yyyy-MM-dd'))-0900"; verdict = 'FIXED-DRAFT-PR'; pr = 'https://github.com/example-org/repo-a/pull/2' }
    } | ConvertTo-Json -Depth 5)

Write-Fixture "$agents\spec-sync\agent-config.json" '{ "repo": "example-org/repo-b" }'
Write-Fixture "$agents\spec-sync\state.json" '{ "lastRun": "2027-01-04", "openSyncPr": 42, "runs": [ { "impact": "change" } ] }'

# --- fake runner: digest (checks) and logs (runs) ---
$today = $now.ToString('yyyy-MM-dd')
Write-Fixture "$runner\digest\$today.md" (@(
        "# Agent digest $today"
        "- $($now.AddMinutes(-10).ToString('HH:mm')) **scalyr-error-watch** idle: NO_CHANGE"
        "- $($now.AddMinutes(-5).ToString('HH:mm')) **pr-review-watch** idle: NO_CHANGE"
        "- $($now.AddHours(-5).ToString('HH:mm')) **ticket-refinement** idle: NO_CHANGE"
        "- $($now.AddMinutes(-20).ToString('HH:mm')) **signal-to-fix** idle: NO_CHANGE"
    ) -join "`n")
Write-Fixture "$runner\logs\spec-sync-$(Stamp 4).log" "start`nend $($now.AddHours(-3.5).ToString('o')) exit=0"
Write-Fixture "$runner\logs\pr-review-watch-$(Stamp 1).log" "start`nend $($now.AddHours(-0.9).ToString('o')) exit=0"

$settingsPath = Join-Path $root 'settings.json'
@{ agentsRoot = $agents; runnerRoot = $runner; outputDir = $out; jira = @{ browseUrl = 'https://example.invalid/browse/' } } |
    ConvertTo-Json | Set-Content $settingsPath -Encoding utf8

function Invoke-Collector([string[]]$extra = @()) {
    & pwsh -NoProfile -File $collector -SettingsPath $settingsPath -Offline -Now $now.ToString('o') @extra
    if ($LASTEXITCODE -ne 0) { throw "collector exit $LASTEXITCODE" }
    Get-Content (Join-Path $out 'command-center.json') -Raw | ConvertFrom-Json
}

try {
    # --- run 1: first run, so nothing is new ---
    $d = Invoke-Collector
    $items = @($d.sources | ForEach-Object { $_.items })
    $byId = @{}; foreach ($i in $items) { $byId[$i.id] = $i }
    $src = @{}; foreach ($s in $d.sources) { $src[$s.id] = $s }

    Assert ($d.sources.Count -eq 5) "5 agent sources expected, got $($d.sources.Count)"
    Assert ($byId['scalyr:svc|incident'].severity -eq 'alert') 'INCIDENT finding is an alert'
    Assert ($byId['scalyr:svc|incident'].title -like '*</script><b>x</b>*') 'title text survives JSON round trip'
    Assert (-not $byId.ContainsKey('scalyr:svc|noise')) 'NOISE finding is hidden'
    Assert (-not $byId.ContainsKey('scalyr:svc|old-bug')) 'finding not seen for 72 h is hidden'
    Assert ($src['ticket-refinement'].stale) 'ticket-refinement with a 5 h old check-in is stale'
    Assert ($byId['refinement:needs-you'].title -like '4 *') 'needs count comes from the newest line that has it'
    Assert ($src['ticket-refinement'].summary -eq 'live OK: no actions') 'summary skips NO_CHANGE lines'
    Assert (-not $src['scalyr-error-watch'].stale) 'scalyr with a 10 min old check-in is fresh'
    Assert ($byId['review:repo-a#10'].url -eq 'https://github.com/example-org/repo-a/pull/10') 'review link uses the configured owner'
    Assert (-not $byId.ContainsKey('review:repo-a#1')) 'review older than 7 days is hidden'
    Assert ($byId['signal:EX-5'].severity -eq 'action') 'draft fix PR is an action'
    Assert (-not $byId.ContainsKey('signal:EX-6') -and -not $byId.ContainsKey('signal:EX-7')) 'dropped and old ledger entries are hidden'
    Assert ($byId['spec-sync:42'].url -eq 'https://github.com/example-org/repo-b/pull/42') 'spec-sync PR link'
    Assert ($src['spec-sync'].lastRun.state -eq 'ok') 'spec-sync run state comes from its log'
    Assert ($d.status -eq 'amber') "first run: alerts exist but none are new, got $($d.status)"
    Assert ($d.top.Count -le 5 -and $d.top[0].severity -eq 'alert') 'top list starts with the alert'
    Assert (@($d.top.url | Where-Object { $_ } | Group-Object | Where-Object Count -gt 1).Count -eq 0) 'top list has one entry per link'

    $html = Get-Content (Join-Path $out 'command-center.html') -Raw
    Assert ($html -notmatch '</script><b>') 'data cannot close the script tag'
    Assert ($html -match '\\u003c/script>') 'escaped data is in the page'

    # --- run 2: a run fails after the first collect, so a new alert appears ---
    Write-Fixture "$runner\logs\scalyr-error-watch-$(Stamp 0.5).log" "start`nend $($now.AddMinutes(-20).ToString('o')) exit=3"
    $d = Invoke-Collector
    $failed = @($d.sources | ForEach-Object { $_.items } | Where-Object { $_.id -like 'run:scalyr-error-watch:*' })
    Assert ($failed.Count -eq 1 -and $failed[0].isNew -and $failed[0].title -like '*exit 3*') 'failed run is a new alert'
    Assert ($d.status -eq 'red') "new alert turns the status red, got $($d.status)"
    Assert ($d.counts.newAlerts -eq 1) "one new alert expected, got $($d.counts.newAlerts)"

    # --- run 3: the agent's state file is truncated; its health checks must still run ---
    $goodState = Get-Content "$agents\scalyr-error-watch\state.json" -Raw
    Set-Content "$agents\scalyr-error-watch\state.json" '{ "findings": { "svc|incident": {' -Encoding utf8
    $d = Invoke-Collector
    $scalyr = $d.sources | Where-Object id -eq 'scalyr-error-watch'
    $ids = @($scalyr.items.id)
    Assert ([bool]$scalyr.error) 'unreadable state file sets the source error'
    Assert ($ids -contains 'error:scalyr-error-watch') 'source error is an item'
    Assert (@($ids -like 'run:scalyr-error-watch:*').Count -eq 1) 'failed-run alert survives an adapter error'
    Assert ($d.status -ne 'green') "a broken source never reads as all clear, got $($d.status)"

    # --- run 4: the file is fixed; its items were seen before, so they are not new again ---
    Set-Content "$agents\scalyr-error-watch\state.json" $goodState -Encoding utf8
    $d = Invoke-Collector
    $incident = $d.sources | ForEach-Object { $_.items } | Where-Object id -eq 'scalyr:svc|incident'
    Assert ($incident -and -not $incident.isNew) 'an item that missed one cycle keeps its first-seen time'

    # --- run 5: live refinement queue (a twg query result as fixture) ---
    $me = @{ accountId = 'u-me'; displayName = 'Me' }; $pat = @{ accountId = 'u-pat'; displayName = 'Pat' }; $kim = @{ accountId = 'u-kim'; displayName = 'Kim' }
    function Comment($author, [double]$hoursAgo, [bool]$agent) {
        $text = if ($agent) { "Questions. — Claude Ticket Refinement Agent (posted from Me's account)" } else { 'An answer.' }
        @{ author = $author; created = $now.AddHours(-$hoursAgo).ToString('o')
            body = @{ type = 'doc'; version = 1; content = @(@{ type = 'paragraph'; content = @(@{ type = 'text'; text = $text }) }) } }
    }
    function Ticket([string]$key, $reporter, [object[]]$comments) {
        @{ key = $key; summary = "Summary $key"; url = "https://example.invalid/browse/$key"; reporter = $reporter; assignee = $me
            comment = @{ comments = @($comments) } }
    }
    $fixture = Join-Path $root 'refinement.json'
    @{ data = @{ issues = @(
                (Ticket 'EX-10' $me @((Comment $me 48 $true)))                          # asked you 2 days ago
                (Ticket 'EX-11' $me @((Comment $me 72 $true), (Comment $me 24 $false)))   # you already replied
                (Ticket 'EX-12' $pat @((Comment $me 1 $true)))                          # asked Pat 1 hour ago
                (Ticket 'EX-13' $pat @((Comment $me 240 $true), (Comment $kim 24 $false))) # Pat silent 10 days; Kim's comment does not count
                (Ticket 'EX-14' $me @())                                                 # no comments yet
            ) } } | ConvertTo-Json -Depth 20 | Set-Content $fixture -Encoding utf8
    $d = Invoke-Collector @('-RefinementFixture', $fixture)
    $refine = $d.sources | Where-Object id -eq 'ticket-refinement'
    $r = @{}; foreach ($i in $refine.items) { $r[$i.id] = $i }
    Assert ($r['refine:EX-10'].severity -eq 'action' -and $r['refine:EX-10'].title -like 'Answer EX-10*') 'your ticket with an open agent question is an action'
    Assert (-not $r.ContainsKey('refine:EX-11')) 'your reply clears the ticket'
    Assert ($r['refine:EX-12'].severity -eq 'info' -and $r['refine:EX-12'].title -like 'Waiting on Pat*') 'another reporter under 3 working days is info'
    Assert ($r['refine:EX-13'].severity -eq 'action' -and $r['refine:EX-13'].title -like 'Nudge Pat*') 'another reporter over 3 working days needs a nudge; a third-party comment does not count'
    Assert (-not $r.ContainsKey('refine:EX-14')) 'a ticket with no comments is not waiting'
    Assert (-not $r.ContainsKey('refinement:needs-you')) 'the live list replaces the logged count'
    Assert ($refine.summary -like '1 wait for your answer · 2 wait on others*') "summary counts, got '$($refine.summary)'"
    # EX-10 to EX-13 are new this run, but the older draft fix PR (score 60) still outranks them (score 50).
    $topIds = @($d.top.id)
    Assert ($topIds.IndexOf('signal:EX-5') -ge 0 -and $topIds.IndexOf('signal:EX-5') -lt $topIds.IndexOf('refine:EX-10')) 'new items do not outrank higher scores'
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures.Count) { $failures | ForEach-Object { "FAIL: $_" }; exit 1 }
'PASS: all collector checks'
