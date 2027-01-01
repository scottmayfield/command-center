# Installs or updates the command center for the current user. Safe to re-run.
#  1. Publishes the Avalonia app to %LOCALAPPDATA%\Programs\CommandCenter.
#  2. Registers "\Claude\Command Center - collect" (collector, every 5 minutes, hidden window).
#  3. Registers "\Claude\Command Center - app" (starts the app at logon).
#  4. Runs the collector once and starts the app.
# -SkipApp: collector task and HTML page only.
param([switch]$SkipApp)
$ErrorActionPreference = 'Stop'
$collector = Join-Path $PSScriptRoot 'collector\Update-CommandCenter.ps1'
$appDir = Join-Path $env:LOCALAPPDATA 'Programs\CommandCenter'
$exe = Join-Path $appDir 'CommandCenter.exe'
$pwsh = (Get-Command pwsh).Source
$user = "$env:USERDOMAIN\$env:USERNAME"

if (-not $SkipApp) {
    # The running app locks its exe; stop only this install's copy before publishing over it.
    # Stop-Process returns before the exe is unlocked, so wait for the exit before publishing.
    $running = @(Get-Process CommandCenter -ErrorAction SilentlyContinue | Where-Object Path -eq $exe)
    $running | Stop-Process
    $running | Wait-Process -Timeout 15 -ErrorAction SilentlyContinue
    dotnet publish (Join-Path $PSScriptRoot 'app\CommandCenter.csproj') -c Release -r win-x64 --self-contained false `
        -p:PublishSingleFile=true -o $appDir --nologo -v quiet
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }
    "published $exe"
}

# StartWhenAvailable = catch up after sleep; IgnoreNew = never overlap a run that is still going.
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
# conhost --headless hides the console completely; -WindowStyle Hidden still flashes a window.
$action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless `"$pwsh`" -NoProfile -File `"$collector`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName 'Command Center - collect' -TaskPath '\Claude\' -Action $action -Trigger $trigger `
    -Settings $settings -Force | Out-Null
'registered \Claude\Command Center - collect (every 5 minutes)'

if (-not $SkipApp) {
    # A zero time limit = no limit; the default 72 h would stop the app after three days.
    $appSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName 'Command Center - app' -TaskPath '\Claude\' -Action (New-ScheduledTaskAction -Execute $exe) `
        -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $user) -Settings $appSettings -Force | Out-Null
    'registered \Claude\Command Center - app (at logon)'
}

& $pwsh -NoProfile -File $collector
if ($LASTEXITCODE -ne 0) { throw "first collector run failed (exit $LASTEXITCODE); see last-error.txt in the output folder" }
'collector ran once'
if (-not $SkipApp) { Start-Process $exe; 'app started (tray icon + window)' }
