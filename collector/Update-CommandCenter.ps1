<#
.SYNOPSIS
Collects the state of the local Claude Code agents into command-center.json and renders command-center.html.

.DESCRIPTION
Read-only. It reads the agents' own state files and the Run-Agent.ps1 digest and logs. Unless -Offline, it also
runs one GitHub GraphQL search (your open PRs) and the Jira queries from the settings file. It never writes to
GitHub or Jira.
Each source is collected on its own: a failed source shows its error on its card and under "Needs human",
and the other sources still render.
The scheduled task "\Claude\Command Center - collect" runs this every 5 minutes (see Register-CommandCenter.ps1).
#>
[CmdletBinding()]
param(
    [string]$SettingsPath = (Join-Path $env:LOCALAPPDATA 'claude-agents\command-center\command-center.settings.json'),
    [switch]$Offline,                              # skip GitHub and Jira (tests)
    [datetimeoffset]$Now = [datetimeoffset]::Now,  # tests pin the clock
    [string]$RefinementFixture                     # tests: a twg query result to use instead of Jira
)
$ErrorActionPreference = 'Stop'
# The scheduled task's headless console uses code page 437; gh and twg write UTF-8.
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$inv = [cultureinfo]::InvariantCulture

$settings = if (Test-Path $SettingsPath) { Get-Content $SettingsPath -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
function Get-PathSetting([string]$name, [string]$default) {
    if ($settings[$name]) { [Environment]::ExpandEnvironmentVariables($settings[$name]) } else { $default }
}
$agentsRoot = Get-PathSetting 'agentsRoot' (Join-Path $HOME '.claude')
$runnerRoot = Get-PathSetting 'runnerRoot' (Join-Path $env:LOCALAPPDATA 'claude-agents')
$outputDir = Get-PathSetting 'outputDir' (Join-Path $runnerRoot 'command-center')
$htmlPath = Get-PathSetting 'htmlPath' (Join-Path $outputDir 'command-center.html')
$jiraBrowseUrl = "$($settings.jira.browseUrl)"

# Agents that have a folder under agentsRoot get a card. Interval = how often the agent checks for work.
$agents = if ($settings.agents) { $settings.agents } else {
    [ordered]@{
        'scalyr-error-watch' = @{ title = 'Prod errors (Scalyr)'; intervalMinutes = 15 }
        'pr-review-watch'    = @{ title = 'PR reviews'; intervalMinutes = 15 }
        'ticket-refinement'  = @{ title = 'Ticket refinement'; intervalMinutes = 15 }
        'signal-to-fix'      = @{ title = 'Signal to fix'; intervalMinutes = 60; weekdaysOnly = $true }
        'spec-sync'          = @{ title = 'Spec sync'; intervalMinutes = 1440 }
    }
}

# ---------- helpers ----------
function ConvertTo-Iso($time) { if ($null -ne $time) { ([datetimeoffset]$time).ToString('o', $inv) } }
function Read-JsonFile([string]$path) { if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json -AsHashtable -DateKind String } }
function Get-FileUrl([string]$path) { if ($path) { ([uri]$path).AbsoluteUri } }
function Get-JiraUrl([string]$key) { if ($jiraBrowseUrl -and $key) { $jiraBrowseUrl.TrimEnd('/') + '/' + $key } }
function Limit-Text([string]$text, [int]$max = 200) { if ($text.Length -gt $max) { $text.Substring(0, $max - 3) + '...' } else { $text } }
function Format-When([datetimeoffset]$time) { $time.ToLocalTime().ToString('ddd MMM d HH:mm', $inv) }
# Reports mix UTC and local stamps in their names, so they sort by write time. Log names are all local
# start stamps and a running log is still being written, so logs sort by name (-ByName).
function Get-NewestFile([string]$dir, [string]$filter, [switch]$ByName) {
    $sortBy = if ($ByName) { 'Name' } else { 'LastWriteTime' }
    Get-ChildItem $dir -Filter $filter -File -ErrorAction SilentlyContinue | Sort-Object $sortBy | Select-Object -Last 1
}
function Get-StatusLines([string]$path) {
    # status.log lines: "<yyyy-MM-ddTHH:mmZ> <status>". NO_CHANGE lines carry nothing to show.
    @(Get-Content $path -ErrorAction SilentlyContinue | Where-Object { $_ -and $_ -notmatch 'NO_CHANGE\s*$' })
}
function Remove-Stamp([string]$line) { $line -replace '^\S+Z\s+', '' }

function New-Source([string]$id, [string]$title) {
    [ordered]@{
        id = $id; title = $title; summary = ''; error = $null; reportUrl = $null
        lastCheck = $null; lastRun = $null; intervalMinutes = $null; stale = $false
        items = [Collections.Generic.List[object]]::new()
    }
}
# severity: alert = something is broken or dangerous; action = you have something to do; info = context only.
function Add-Item($source, [string]$id, [string]$severity, [int]$score, [string]$title, [string]$detail = '', [string]$url = '') {
    $source.items.Add([ordered]@{
            id = $id; source = $source.title; severity = $severity; score = $score
            title = $title; detail = $detail; url = $url; firstSeen = $null; isNew = $false
        })
}

# ---------- agent health: digest (one line per gated check) and logs (one file per real run) ----------
$digest = @(foreach ($day in $Now.AddDays(-1), $Now) {
        $date = $day.ToString('yyyy-MM-dd', $inv)
        $file = Join-Path $runnerRoot "digest\$date.md"
        if (-not (Test-Path $file)) { continue }
        foreach ($line in Get-Content $file) {
            if ($line -match '^- (\d{2}:\d{2}) \*\*([\w-]+)\*\* ') {
                [pscustomobject]@{
                    At    = [datetimeoffset]::ParseExact("$date $($Matches[1])", 'yyyy-MM-dd HH:mm', $inv, 'AssumeLocal')
                    Agent = $Matches[2]
                }
            }
        }
    })

function Get-LastRun([string]$agent) {
    $log = Get-NewestFile (Join-Path $runnerRoot 'logs') "$agent-*.log" -ByName
    if (-not $log) { return $null }
    $started = [datetimeoffset]::ParseExact($log.BaseName.Substring($agent.Length + 1), 'yyyyMMdd-HHmmss', $inv, 'AssumeLocal')
    $run = [ordered]@{ startedAt = ConvertTo-Iso $started; endedAt = $null; exitCode = $null; state = 'running'; logUrl = Get-FileUrl $log.FullName }
    $end = @(Get-Content $log.FullName -Tail 3) -match '^end \S+ exit=-?\d+' | Select-Object -Last 1
    if ($end -match '^end (\S+) exit=(-?\d+)') {
        $run.endedAt = ConvertTo-Iso ([datetimeoffset]$Matches[1])
        $run.exitCode = [int]$Matches[2]
        $run.state = if ($run.exitCode -eq 0) { 'ok' } else { 'failed' }
    }
    elseif (($Now - $started).TotalHours -gt 2) { $run.state = 'killed' }   # the agent tasks stop a run after 2 h
    $run
}

function Set-AgentHealth($source, [string]$agent, $cfg) {
    $run = Get-LastRun $agent
    $source.lastRun = $run
    $source.intervalMinutes = $cfg.intervalMinutes
    $times = @($digest | Where-Object { $_.Agent -eq $agent } | ForEach-Object At)
    if ($run) { $times += [datetimeoffset]$run.startedAt }
    $last = $times | Sort-Object | Select-Object -Last 1
    $source.lastCheck = ConvertTo-Iso $last

    # shortcut: weekdaysOnly skips the check only on Saturday and Sunday, so Monday before the first run reads stale; add schedule awareness if that gets noisy.
    $weekend = $Now.DayOfWeek -in [DayOfWeek]::Saturday, [DayOfWeek]::Sunday
    $limit = [Math]::Max(30, 2 * $cfg.intervalMinutes)
    if (-not ($cfg.weekdaysOnly -and $weekend) -and (-not $last -or ($Now - $last).TotalMinutes -gt $limit)) {
        $source.stale = $true
        $since = if ($last) { "since $(Format-When $last)" } else { 'in the last 2 days' }
        Add-Item $source "stale:$agent" 'action' 20 "$($source.title): no check-in $since" `
            "Expected every $($cfg.intervalMinutes) min. Check its scheduled task and the runner logs." $run.logUrl
    }
    if ($run -and $run.state -in 'failed', 'killed') {
        $exit = if ($null -ne $run.exitCode) { " (exit $($run.exitCode))" } else { '' }
        Add-Item $source "run:${agent}:$($run.startedAt)" 'alert' 90 "$($source.title): last run $($run.state)$exit" `
            "Started $(Format-When $run.startedAt). Open the log." $run.logUrl
    }
}

# ---------- sources ----------
$openPrUrls = $null   # set by Add-MyPrs; $null = unknown, so nothing is filtered by it

function Test-PrOpen([string]$url) { $null -eq $openPrUrls -or $openPrUrls.ContainsKey($url) }

function Add-ScalyrErrorWatch($source, [string]$dir) {
    $line = Get-StatusLines (Join-Path $dir 'status.log') | Select-Object -Last 1
    $source.summary = Remove-Stamp $line
    $report = Get-NewestFile (Join-Path $dir 'reports') '*.html'
    $source.reportUrl = Get-FileUrl $report.FullName
    if ($line -match 'FAILED') { Add-Item $source "failed:scalyr:$line" 'alert' 95 "Scalyr watch: $(Remove-Stamp $line)" '' $source.reportUrl }

    $state = Read-JsonFile (Join-Path $dir 'state.json')
    if (-not $state.findings) { return }
    foreach ($finding in $state.findings.GetEnumerator()) {
        $f = $finding.Value
        if (-not $f.lastSeen -or ($Now - [datetimeoffset]$f.lastSeen).TotalHours -gt 48) { continue }
        $decision = "$($f.decision)"
        $severity, $score = switch -Regex ($decision) {
            '^INCIDENT' { 'alert', 100; break }
            '^BUG \(report only\)' { 'action', 45; break }
            '^BUG$' { if ($f.jiraKey) { 'info', 0 } else { 'action', 45 }; break }
            '^WATCH|^TRACKED \(stale\)' { 'info', 0; break }
            default { $null, 0 }
        }
        if (-not $severity) { continue }   # NOISE, TRACKED, resolved
        $url = if ($f.jiraKey) { Get-JiraUrl $f.jiraKey } else { $source.reportUrl }
        $ticket = if ($f.jiraKey) { " | $($f.jiraKey)" } else { '' }
        Add-Item $source "scalyr:$($finding.Key)" $severity $score "${decision}: $($f.title)" `
            "Last seen $(Format-When ([datetimeoffset]$f.lastSeen))$ticket" $url
    }
}

function Add-TicketRefinement($source, [string]$dir) {
    $lines = Get-StatusLines (Join-Path $dir 'status.log')
    $last = $lines | Select-Object -Last 1
    $source.summary = Remove-Stamp $last
    $report = Get-NewestFile (Join-Path $dir 'reports') '*.html'
    $source.reportUrl = Get-FileUrl $report.FullName
    if ($last -match 'FAILED') { Add-Item $source "failed:refinement:$last" 'alert' 95 "Ticket refinement: $(Remove-Stamp $last)" '' $source.reportUrl }

    $issues = Get-RefinementIssues
    if ($null -eq $issues) {
        # No live query (offline, or no ticketRefinement.jql setting): the count from the agent's log.
        # The count is only on cycles that acted; the newest one is the current list.
        $needs = $lines | Where-Object { $_ -match 'needs \w+: \d+' } | Select-Object -Last 1
        if ($needs -match '^(\S+)\s.*needs \w+: (\d+)' -and [int]$Matches[2] -gt 0) {
            Add-Item $source 'refinement:needs-you' 'action' 50 "$($Matches[2]) refinement tickets wait for your answer" `
                "Count from the cycle at $($Matches[1]); the list is in the latest cycle report." $source.reportUrl
        }
        return
    }

    $waiting = @(Get-RefinementWaiting $issues | Sort-Object { $_.AskedAt })   # longest wait first
    foreach ($w in $waiting) {
        $i = $w.Issue
        $url = if ($i.url) { $i.url } else { Get-JiraUrl $i.key }
        $detail = "Asked $(Format-When $w.AskedAt) | waiting $($w.WorkingDays) working days"
        if ($w.Mine) {
            Add-Item $source "refine:$($i.key)" 'action' 50 "Answer $($i.key): $($i.summary)" $detail $url
        }
        elseif ($w.WorkingDays -gt 3) {
            # Same rule as the agent's own list for the ticket owner: a Reporter silent for over 3 working days needs a nudge.
            Add-Item $source "refine:$($i.key)" 'action' 30 "Nudge $($i.reporter.displayName): $($i.key) $($i.summary)" $detail $url
        }
        else {
            Add-Item $source "refine:$($i.key)" 'info' 0 "Waiting on $($i.reporter.displayName): $($i.key) $($i.summary)" $detail $url
        }
    }
    $mine = @($waiting | Where-Object Mine).Count
    $source.summary = "$mine wait for your answer · $($waiting.Count - $mine) wait on others. Last agent cycle: $(Remove-Stamp $last)"
}

# Your refinement queue with comments, from the ticketRefinement.jql setting. $null = no live query.
function Get-RefinementIssues {
    if ($RefinementFixture) { return , @((Read-JsonFile $RefinementFixture).data.issues) }
    $jql = "$($settings.ticketRefinement.jql)"
    if ($Offline -or -not $jql) { return $null }
    $result = Invoke-Native 'twg' @('jira', 'workitem', 'query', '--jql', $jql, '--fields', 'summary,reporter,assignee,updated,comment',
        '--limit', '100', '-o', 'json', '--output-summary', 'none') | ConvertFrom-Json -AsHashtable -DateKind String
    , @($result.data.issues)   # the comma keeps an empty result an empty array, not $null
}

# A ticket waits when its newest relevant comment is the agent's signed question. Relevant = agent-signed, or
# written by the Reporter (the ticket-refinement skill's own rule); other people's comments do not count.
# The agent posts from the assignee's account, so only the signature tells its comments apart.
function Get-RefinementWaiting($issues) {
    $signature = if ($settings.ticketRefinement.signature) { $settings.ticketRefinement.signature } else { 'Claude Ticket Refinement Agent' }
    $isAgent = { param($c) ($c.body | ConvertTo-Json -Depth 60 -Compress).Contains($signature) }
    foreach ($i in $issues) {
        $relevant = @($i.comment.comments | Where-Object { (& $isAgent $_) -or $_.author.accountId -eq $i.reporter.accountId })
        $newest = $relevant | Sort-Object { [datetimeoffset]$_.created } | Select-Object -Last 1
        if (-not $newest -or -not (& $isAgent $newest)) { continue }
        $asked = [datetimeoffset]$newest.created
        [pscustomobject]@{
            Issue       = $i
            Mine        = $i.reporter.accountId -eq $i.assignee.accountId   # the queue JQL is your tickets, so assignee = you
            AskedAt     = $asked
            WorkingDays = Get-WorkingDays $asked $Now
        }
    }
}

# Weekdays after the day of $from, up to and including the day of $to.
function Get-WorkingDays([datetimeoffset]$from, [datetimeoffset]$to) {
    $days = 0
    for ($d = $from.LocalDateTime.Date.AddDays(1); $d -le $to.LocalDateTime.Date; $d = $d.AddDays(1)) {
        if ($d.DayOfWeek -notin [DayOfWeek]::Saturday, [DayOfWeek]::Sunday) { $days++ }
    }
    $days
}

function Add-PrReviewWatch($source, [string]$dir) {
    $cfg = Read-JsonFile (Join-Path $dir 'agent-config.json')
    $state = Read-JsonFile (Join-Path $dir 'state.json')
    if (-not $state) { $state = @{} }
    $recent = @(Get-Content (Join-Path $dir 'review-stats.jsonl') -ErrorAction SilentlyContinue | Where-Object { $_ } |
            ForEach-Object { $_ | ConvertFrom-Json -DateKind String } | Where-Object { ($Now - [datetimeoffset]$_.at).TotalHours -le 24 })
    $posted = ($recent | Measure-Object posted -Sum).Sum
    $source.summary = "$($state.Count) PRs tracked · last 24 h: $($recent.Count) reviews, $([int]$posted) findings posted"

    $reviewed = $state.GetEnumerator() | Where-Object { $_.Value.reviewedAt -and ($Now - [datetimeoffset]$_.Value.reviewedAt).TotalDays -le 7 } |
        Sort-Object { $_.Value.reviewedAt } -Descending
    foreach ($entry in $reviewed) {
        $repo, $number = $entry.Key -split '#'
        $count = @($entry.Value.postedTitles).Count
        $what = if ($count) { "$count findings posted" } else { 'reviewed, nothing posted' }
        $url = if ($entry.Value.reviewUrl) { $entry.Value.reviewUrl } elseif ($cfg.owner) { "https://github.com/$($cfg.owner)/$repo/pull/$number" } else { '' }
        Add-Item $source "review:$($entry.Key)" 'info' 0 "$($entry.Key): $what" (Limit-Text "$($entry.Value.note)") $url
    }
}

function Add-SignalToFix($source, [string]$dir) {
    $ledger = Read-JsonFile (Join-Path $dir 'sweep-ledger.json')
    if (-not $ledger) { $source.summary = 'No sweep yet.'; return }
    $counts = [ordered]@{}
    foreach ($entry in $ledger.GetEnumerator()) {
        $e = $entry.Value
        if ("$($e.run)" -notmatch '\d{4}-\d{2}-\d{2}') { continue }
        $date = [datetimeoffset]::ParseExact($Matches[0], 'yyyy-MM-dd', $inv, 'AssumeLocal')
        if (($Now - $date).TotalDays -gt 3) { continue }
        $verdict = "$($e.verdict)"
        $counts[$verdict] = 1 + [int]$counts[$verdict]
        $ticket = if ($e.ticket -and $e.ticket -ne '-') { $e.ticket } else { '' }
        switch ($e.verdict) {
            'FIXED-DRAFT-PR' {
                if (Test-PrOpen $e.pr) {
                    Add-Item $source "signal:$($entry.Key)" 'action' 60 "Review the draft fix PR for $($entry.Key)" "Confidence: $($e.confidence)" $e.pr
                }
            }
            'ROOT-CAUSE-ONLY' {
                $url = if ($ticket) { $ticket } else { Get-FileUrl $e.report }
                Add-Item $source "signal:$($entry.Key)" 'info' 0 "Root cause only: $($entry.Key)" "Confidence: $($e.confidence)" $url
            }
        }
    }
    $parts = $counts.GetEnumerator() | ForEach-Object { "$($_.Value) $($_.Key.ToLowerInvariant())" }
    $source.summary = if ($parts) { "Last 3 days: $($parts -join ', ')" } else { 'No sweep in the last 3 days.' }
}

function Add-SpecSync($source, [string]$dir) {
    $cfg = Read-JsonFile (Join-Path $dir 'agent-config.json')
    $state = Read-JsonFile (Join-Path $dir 'state.json')
    $report = Get-NewestFile (Join-Path $dir 'reports') '*.html'
    $source.reportUrl = Get-FileUrl $report.FullName
    if (-not $state) { $source.summary = 'No run yet.'; return }
    $lastRun = @($state.runs) | Select-Object -Last 1
    $source.summary = Limit-Text "Last run $($state.lastRun): $($lastRun.impact)" 160
    if ($state.openSyncPr -and $cfg.repo) {
        $url = "https://github.com/$($cfg.repo)/pull/$($state.openSyncPr)"
        if (Test-PrOpen $url) { Add-Item $source "spec-sync:$($state.openSyncPr)" 'action' 40 "Spec sync PR #$($state.openSyncPr) is open: review or merge it" '' $url }
    }
}

function Invoke-Native([string]$exe, [string[]]$arguments) {
    $out = & $exe @arguments 2>&1
    $text = ($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "$exe failed (exit $LASTEXITCODE): $(Limit-Text ($out | Out-String).Trim() 300)" }
    $text
}

function Add-MyPrs($source) {
    $query = 'query { search(query: "is:pr is:open author:@me archived:false", type: ISSUE, first: 50) { nodes { ... on PullRequest { number title url isDraft reviewDecision updatedAt repository { nameWithOwner } commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } } } } }'
    $result = Invoke-Native 'gh' @('api', 'graphql', '-f', "query=$query") | ConvertFrom-Json -AsHashtable -DateKind String
    $prs = @($result.data.search.nodes | Where-Object { $_.url })
    $script:openPrUrls = @{}
    foreach ($pr in $prs) { $script:openPrUrls[$pr.url] = $true }

    $failing = 0; $ready = 0
    foreach ($pr in $prs | Sort-Object { $_.updatedAt } -Descending) {
        $name = "$($pr.repository.nameWithOwner.Split('/')[1])#$($pr.number)"
        $checks = @($pr.commits.nodes)[0].commit.statusCheckRollup.state   # $null when the PR has no checks
        $label, $severity, $score = if ($pr.isDraft) { 'Draft', 'info', 0 }
        elseif ($checks -in 'FAILURE', 'ERROR') { $failing++; 'CI failing', 'action', 70 }
        elseif ($pr.reviewDecision -eq 'CHANGES_REQUESTED') { 'Changes requested', 'action', 65 }
        elseif ($pr.reviewDecision -eq 'APPROVED' -and $checks -in 'SUCCESS', $null) { $ready++; 'Approved, ready to merge', 'action', 55 }
        else { 'Waiting for review', 'info', 0 }
        $checkText = switch ($checks) {
            { $_ -in 'FAILURE', 'ERROR' } { 'checks failing'; break }
            'SUCCESS' { 'checks passing'; break }
            { $_ -in 'PENDING', 'EXPECTED' } { 'checks running'; break }
            default { 'no checks' }
        }
        Add-Item $source "pr:$($pr.url)" $severity $score "${label}: $name $($pr.title)" `
            "$checkText | updated $(Format-When ([datetimeoffset]$pr.updatedAt))" $pr.url
    }
    $source.summary = "$($prs.Count) open · $failing failing CI · $ready ready to merge"
}

$jiraQueries = @($settings.jira.queries | Where-Object { $_ })   # @($null) has one element; filter it out

function Add-JiraQueries($source) {
    $parts = foreach ($q in $jiraQueries) {
        $result = Invoke-Native 'twg' @('jira', 'workitem', 'query', '--jql', $q.jql, '--fields', 'summary,status,assignee,updated',
            '--limit', '50', '-o', 'json', '--output-summary', 'none') | ConvertFrom-Json -AsHashtable -DateKind String
        $issues = @($result.data.issues)
        $severity = if ($q.severity) { $q.severity } else { 'info' }
        $score = if ($null -ne $q.score) { [int]$q.score } else { 30 }
        foreach ($issue in $issues) {
            $who = if ($issue.assignee) { $issue.assignee.displayName } else { 'unassigned' }
            $url = if ($issue.url) { $issue.url } else { Get-JiraUrl $issue.key }
            Add-Item $source "jira:$($q.title):$($issue.key)" $severity $score "$($issue.key) $($issue.summary)" `
                "$($q.title) | $($issue.status.name) | $who | updated $("$($issue.updated)".Substring(0, 10))" $url
        }
        "$($q.title): $($issues.Count)"
    }
    $source.summary = $parts -join ' · '
}

# ---------- collect ----------
try {
    $sources = [Collections.Generic.List[object]]::new()
    $needsHuman = [Collections.Generic.List[object]]::new()
    foreach ($n in @($settings.needsHuman)) { if ($n) { $needsHuman.Add([ordered]@{ title = $n.title; reason = $n.reason }) } }

    # Runs each step on its own, so a failed step does not skip the next one (an unreadable state file must
    # not hide the agent's failed-run alert). A failure becomes an item, so it reaches the top 5 and the status.
    # errorSeverity: 'alert' for local agent files (broken = real problem), 'action' for network sources
    # (gh or twg can fail for one cycle after the laptop wakes).
    function Invoke-Source($source, [string]$errorSeverity, [scriptblock[]]$steps) {
        foreach ($step in $steps) {
            try { & $step }
            catch {
                $message = "$($_.Exception.Message)"
                $source.error = if ($source.error) { "$($source.error) | $message" } else { $message }
            }
        }
        if ($source.error) {
            Add-Item $source "error:$($source.id)" $errorSeverity 85 "$($source.title) could not be read" (Limit-Text $source.error 300)
        }
    }

    # My PRs first: it fills $openPrUrls, which hides merged draft-fix and spec-sync PRs on the agent cards.
    $myPrs = $null
    if (-not $Offline -and $settings.github.myOpenPrs -ne $false) {
        $myPrs = New-Source 'my-prs' 'My open PRs'
        Invoke-Source $myPrs 'action' { Add-MyPrs $myPrs }
    }

    $adapters = @{
        'scalyr-error-watch' = ${function:Add-ScalyrErrorWatch}
        'ticket-refinement'  = ${function:Add-TicketRefinement}
        'pr-review-watch'    = ${function:Add-PrReviewWatch}
        'signal-to-fix'      = ${function:Add-SignalToFix}
        'spec-sync'          = ${function:Add-SpecSync}
    }
    foreach ($agent in $agents.Keys) {
        $dir = Join-Path $agentsRoot $agent
        if (-not (Test-Path $dir)) { continue }
        $cfg = $agents[$agent]
        $source = New-Source $agent $(if ($cfg.title) { $cfg.title } else { $agent })
        Invoke-Source $source 'alert' { if ($adapters[$agent]) { & $adapters[$agent] $source $dir } }, { Set-AgentHealth $source $agent $cfg }
        $sources.Add($source)
    }
    if ($myPrs) { $sources.Add($myPrs) }
    if (-not $Offline -and $jiraQueries.Count) {
        $jira = New-Source 'jira' 'Jira hygiene'
        Invoke-Source $jira 'action' { Add-JiraQueries $jira }
        $sources.Add($jira)
    }

    # Cards list alerts, then actions, then info; the adapters' own order holds within a severity.
    $order = @{ alert = 0; action = 1; info = 2 }
    foreach ($s in $sources) {
        $sorted = @($s.items | Sort-Object -Stable { $order[$_.severity] }, @{ Expression = { $_.score }; Descending = $true })
        $s.items.Clear()
        foreach ($i in $sorted) { $s.items.Add($i) }
    }

    # ---------- new since yesterday ----------
    # seen.json keeps the first time each item id appeared. On the very first run nothing counts as new.
    $seenPath = Join-Path $outputDir 'seen.json'
    $firstRun = -not (Test-Path $seenPath)
    $seen = if ($firstRun) { @{} } else { Read-JsonFile $seenPath }
    # Ids absent now stay for 7 days: a source that fails for one cycle must not make its items "new" again.
    $nextSeen = @{}
    foreach ($id in $seen.Keys) { if (($Now - [datetimeoffset]$seen[$id]).TotalDays -le 7) { $nextSeen[$id] = $seen[$id] } }
    $all = @($sources | ForEach-Object { $_.items })
    foreach ($item in $all) {
        $first = if ($seen[$item.id]) { [datetimeoffset]$seen[$item.id] } elseif ($firstRun) { $Now.AddDays(-2) } else { $Now }
        $nextSeen[$item.id] = ConvertTo-Iso $first
        $item.firstSeen = ConvertTo-Iso $first
        $item.isNew = ($Now - $first).TotalHours -lt 24
    }

    # ---------- rank: alerts first, then score, then new; one entry per link ----------
    # Score before newness: a source that starts reporting many items at once (all "new") must not push
    # higher-scored work, such as failing CI, out of the top 5.
    $rank = @{ alert = 0; action = 1 }
    $top = [Collections.Generic.List[object]]::new()
    $usedUrls = @{}
    # -Stable: equal scores keep the adapters' order (for example, the longest-waiting refinement ticket first).
    $candidates = $all | Where-Object { $rank.ContainsKey($_.severity) } |
        Sort-Object -Stable { $rank[$_.severity] }, @{ Expression = { $_.score }; Descending = $true }, { -not $_.isNew }
    foreach ($item in $candidates) {
        if ($item.url -and $usedUrls.ContainsKey($item.url)) { continue }
        if ($item.url) { $usedUrls[$item.url] = $true }
        $top.Add($item)
        if ($top.Count -eq 5) { break }
    }

    $alerts = @($all | Where-Object { $_.severity -eq 'alert' })
    $newAlerts = @($alerts | Where-Object { $_.isNew })
    $data = [ordered]@{
        schemaVersion = 1
        generatedAt   = ConvertTo-Iso $Now
        status        = if ($newAlerts) { 'red' } elseif ($alerts) { 'amber' } else { 'green' }
        counts        = [ordered]@{ alerts = $alerts.Count; newAlerts = $newAlerts.Count; actions = @($all | Where-Object { $_.severity -eq 'action' }).Count }
        top           = $top
        sources       = $sources
        needsHuman    = $needsHuman
        htmlUrl       = Get-FileUrl $htmlPath
    }

    # ---------- write: temp file, then one replace, so the app and browser never read half a file ----------
    function Write-FileAtomic([string]$path, [string]$text) {
        New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
        [IO.File]::WriteAllText("$path.tmp", $text, [Text.UTF8Encoding]::new($false))
        # The replace fails while a reader (the app's reload) has the file open; that lasts milliseconds.
        for ($attempt = 1; ; $attempt++) {
            try { [IO.File]::Move("$path.tmp", $path, $true); break }
            catch { if ($attempt -ge 10) { throw }; Start-Sleep -Milliseconds 200 }
        }
    }
    $json = $data | ConvertTo-Json -Depth 10
    Write-FileAtomic (Join-Path $outputDir 'command-center.json') $json
    # Inside <script>, a "<" in the data could close the tag; \u003c is the same character to JSON.parse.
    $template = Get-Content (Join-Path $PSScriptRoot 'command-center.template.html') -Raw
    Write-FileAtomic $htmlPath $template.Replace('__COMMAND_CENTER_DATA__', $json.Replace('<', '\u003c'))
    Write-FileAtomic $seenPath ($nextSeen | ConvertTo-Json)
    Remove-Item (Join-Path $outputDir 'last-error.txt') -ErrorAction SilentlyContinue
}
catch {
    New-Item -ItemType Directory -Force $outputDir | Out-Null
    "$(ConvertTo-Iso $Now) $($_ | Out-String)" | Set-Content (Join-Path $outputDir 'last-error.txt') -Encoding utf8
    throw
}
