[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('start', 'prepare', 'build', 'finish', 'cancel', 'status')]
    [string]$Command,
    [ValidateRange(1, 24)]
    [int]$MaxHours = 9,
    [ValidateRange(0, 3600)]
    [int]$GraceSeconds = 60,
    [ValidateRange(1, 64)]
    [int]$Jobs = 4,
    [ValidateRange(1, 64)]
    [int]$CompilerWorkers = 12,
    [switch]$NoHibernate,
    [switch]$NoGuard
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$checkout = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$stateDirectory = Join-Path $checkout 'out\overnight'
$report = Join-Path $stateDirectory 'report.md'
$stateFile = Join-Path $stateDirectory 'state.json'
$buildExitFile = Join-Path $stateDirectory 'build-exit.txt'
$cancelFile = Join-Path $stateDirectory 'cancel'
$hibernateFile = Join-Path $stateDirectory 'hibernate'
$guardScript = Join-Path $PSScriptRoot 'overnight_guard.ps1'
$rebuildScript = Join-Path $PSScriptRoot 'rebuild_debug.ps1'
$releaseLog = Join-Path $checkout 'out\rebuild-release.log'
$prepareLog = Join-Path $checkout 'out\prepare-update.log'
$cacheFile = Join-Path $checkout 'out\CMakeCache.txt'
$clientExecutable = Join-Path $checkout 'out\Release\Telegram.exe'
$taskName = 'Telegram overnight guard ({0})' -f (Split-Path $checkout -Leaf)
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$utf8 = New-Object Text.UTF8Encoding $false

function Add-Report([string]$Message) {
    Write-Host $Message
    if (Test-Path -LiteralPath $stateDirectory) {
        [IO.File]::AppendAllText($report, ('- {0:HH:mm} {1}' -f (Get-Date), $Message) + "`r`n", $utf8)
    }
}

function Stop-Run([int]$Code, [string]$Result, [string]$Message) {
    Add-Report $Message
    Write-Host ('RESULT: {0}' -f $Result)
    exit $Code
}

function Invoke-Native([string]$File, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @Arguments | Out-Host
    } finally {
        $ErrorActionPreference = $previous
    }
    return $LASTEXITCODE
}

function Invoke-CmdLine([string]$Line) {
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $env:ComSpec
    $info.Arguments = '/d /s /c "{0}"' -f $Line
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    try {
        $process.WaitForExit()
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Get-GitLine([string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & git -C $checkout @Arguments 2>$null
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($LASTEXITCODE -ne 0 -or $null -eq $output) {
        return ''
    }
    return (@($output) -join "`n").Trim()
}

function Invoke-Git([string[]]$Arguments) {
    return Invoke-Native 'git' (@('-C', $checkout) + $Arguments)
}

function Test-MergeInProgress {
    return (Get-GitLine @('rev-parse', '-q', '--verify', 'MERGE_HEAD')) -ne ''
}

function Get-UnmergedFiles {
    $files = Get-GitLine @('diff', '--name-only', '--diff-filter=U')
    if ($files -eq '') {
        return @()
    }
    return @($files -split "`n")
}

function Test-TrackedTreeClean([switch]$IgnoreSubmodules) {
    $arguments = @('status', '--porcelain', '--untracked-files=no')
    if ($IgnoreSubmodules) {
        $arguments += '--ignore-submodules'
    }
    return (Get-GitLine $arguments) -eq ''
}

function Get-CacheValue([string]$Name) {
    $line = Select-String -LiteralPath $cacheFile -Pattern ('^{0}:[A-Z]+=(.*)$' -f [regex]::Escape($Name)) | Select-Object -First 1
    if ($null -eq $line) {
        return ''
    }
    return $line.Matches[0].Groups[1].Value
}

function Test-HibernationEnabled {
    $power = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -ErrorAction SilentlyContinue
    return $null -ne $power -and
        $null -ne $power.PSObject.Properties['HibernateEnabled'] -and
        $power.HibernateEnabled -eq 1
}

function Get-GuardTask {
    return Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
}

function Test-GuardRunning {
    $task = Get-GuardTask
    return $null -ne $task -and $task.State -eq 'Running'
}

function Remove-GuardTask {
    if ($null -ne (Get-GuardTask)) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    }
}

function Start-Guard([DateTime]$DeadlineUtc) {
    Remove-GuardTask
    $arguments = '-NoLogo -NoProfile -WindowStyle Minimized -File "{0}" -StateDirectory "{1}" -DeadlineTicksUtc {2}' -f
        $guardScript, $stateDirectory, $DeadlineUtc.Ticks
    $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument $arguments -WorkingDirectory $stateDirectory
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 25)
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Description 'Keeps the PC awake during the overnight Telegram update and hibernates it afterwards.' | Out-Null
    Start-ScheduledTask -TaskName $taskName
    for ($i = 0; $i -lt 20; ++$i) {
        if (Test-GuardRunning) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Stop-Guard {
    if (Test-GuardRunning) {
        Set-Content -LiteralPath $cancelFile -Value 'cancel' -Encoding ASCII
        for ($i = 0; $i -lt 30 -and (Test-GuardRunning); ++$i) {
            Start-Sleep -Seconds 1
        }
    }
    if (Test-GuardRunning) {
        Stop-ScheduledTask -TaskName $taskName
    }
    Remove-GuardTask
    Remove-Item -LiteralPath $cancelFile -Force -ErrorAction SilentlyContinue
}

function Read-State {
    if (-not (Test-Path -LiteralPath $stateFile)) {
        return $null
    }
    return Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
}

function Invoke-Start {
    if (Test-GuardRunning) {
        Write-Host 'An overnight run is already active. Use "status" to inspect it or "cancel" to stop it.'
        Write-Host 'RESULT: already-running'
        exit 2
    }
    New-Item -ItemType Directory -Force -Path $stateDirectory | Out-Null
    if (Test-Path -LiteralPath $report) {
        $stamp = (Get-Item -LiteralPath $report).LastWriteTime.ToString('yyyy-MM-dd_HHmm')
        Move-Item -LiteralPath $report -Destination (Join-Path $stateDirectory ('report-{0}.md' -f $stamp)) -Force
    }
    foreach ($file in @($cancelFile, $hibernateFile, $buildExitFile, $stateFile)) {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    [IO.File]::WriteAllText($report, ('# Overnight update {0:yyyy-MM-dd HH:mm}' -f (Get-Date)) + "`r`n`r`n", $utf8)

    $deadline = [DateTime]::UtcNow.AddHours($MaxHours)
    if (-not $NoHibernate -and -not (Test-HibernationEnabled)) {
        Stop-Run 2 'preflight-failed' 'Hibernation is disabled on this PC (powercfg /hibernate on needs an administrator).'
    }
    if ($NoGuard) {
        Add-Report 'Guard disabled: nothing keeps the PC awake or enforces the deadline.'
    } elseif (Start-Guard $deadline) {
        Add-Report ('Guard armed: the PC stays awake and hibernates at {0:HH:mm} at the latest.' -f $deadline.ToLocalTime())
    } else {
        Stop-Run 2 'preflight-failed' ('The guard task "{0}" did not start.' -f $taskName)
    }

    $headBefore = Get-GitLine @('rev-parse', 'HEAD')
    $state = [ordered]@{
        startedUtc = [DateTime]::UtcNow.ToString('o')
        deadlineUtc = $deadline.ToString('o')
        headBefore = $headBefore
        hibernate = -not $NoHibernate
    }
    [IO.File]::WriteAllText($stateFile, ($state | ConvertTo-Json), $utf8)

    $branch = Get-GitLine @('symbolic-ref', '--short', 'HEAD')
    if ($branch -ne 'dev') {
        Stop-Run 2 'preflight-failed' ('The checkout is on "{0}", not on dev.' -f $branch)
    }
    if (Test-MergeInProgress) {
        Stop-Run 2 'preflight-failed' 'A merge is already in progress; it was left from an earlier session.'
    }
    if (-not (Test-TrackedTreeClean)) {
        Stop-Run 2 'preflight-failed' 'The working tree has uncommitted changes to tracked files.'
    }
    if ((Invoke-Native $windowsPowerShell @('-NoLogo', '-NoProfile', '-File', $rebuildScript, '-Configuration', 'Release', '-CheckOnly')) -ne 0) {
        Stop-Run 2 'preflight-failed' 'The Release rebuild preflight (rebuild-release.cmd -CheckOnly) failed.'
    }

    if ((Invoke-Git @('pull', '--ff-only', 'origin', 'dev')) -ne 0) {
        Stop-Run 2 'pull-failed' 'git pull --ff-only origin dev failed: dev and origin/dev have diverged or the network is down.'
    }
    if ((Invoke-Git @('fetch', 'upstream')) -ne 0) {
        Stop-Run 2 'fetch-failed' 'git fetch upstream failed.'
    }
    $incoming = [int](Get-GitLine @('rev-list', '--count', 'HEAD..upstream/dev'))
    if ($incoming -eq 0) {
        Stop-Run 0 'up-to-date' 'dev already contains upstream/dev; nothing to merge.'
    }
    Add-Report ('Merging {0} new upstream commits ({1}).' -f $incoming, (Get-GitLine @('log', '-1', '--format=%h %s', 'upstream/dev')))
    if ((Invoke-Git @('merge', '--no-edit', 'upstream/dev')) -eq 0) {
        Stop-Run 0 'merged' 'Merged upstream/dev without conflicts.'
    }
    $conflicts = @(Get-UnmergedFiles)
    if ((Test-MergeInProgress) -and $conflicts.Count -gt 0) {
        Add-Report ('Merge stopped on conflicts in {0} files: {1}' -f $conflicts.Count, ($conflicts -join ', '))
        Write-Host 'RESULT: conflicts'
        exit 3
    }
    Stop-Run 2 'merge-failed' 'git merge upstream/dev failed without conflicts; see the output above.'
}

function Invoke-Build {
    Remove-Item -LiteralPath $buildExitFile -Force -ErrorAction SilentlyContinue
    if ((Test-MergeInProgress) -or @(Get-UnmergedFiles).Count -gt 0) {
        Stop-Run 2 'build-refused' 'The merge is not finished: resolve, git add and git commit --no-edit first.'
    }
    # Submodule pointers moved by the merge are fixed by the update right below.
    if (-not (Test-TrackedTreeClean -IgnoreSubmodules)) {
        Stop-Run 2 'build-refused' 'The working tree has uncommitted changes to tracked files; commit them first.'
    }
    if ((Invoke-Git @('submodule', 'sync', '--recursive')) -ne 0 -or
        (Invoke-Git @('submodule', 'update', '--init', '--recursive')) -ne 0) {
        Stop-Run 2 'submodules-failed' 'Updating submodules failed.'
    }
    Add-Report ('Building Release at {0}.' -f (Get-GitLine @('log', '-1', '--format=%h %s')))
    $started = Get-Date
    $code = Invoke-Native $windowsPowerShell @('-NoLogo', '-NoProfile', '-File', $rebuildScript,
        '-Configuration', 'Release', '-Jobs', $Jobs, '-CompilerWorkers', $CompilerWorkers)
    [IO.File]::WriteAllText($buildExitFile, [string]$code, $utf8)
    $minutes = [int]((Get-Date) - $started).TotalMinutes
    if ($code -eq 0) {
        Stop-Run 0 'build-succeeded' ('Release build succeeded in {0} min; the client was restarted if it changed.' -f $minutes)
    }
    Stop-Run 4 'build-failed' ('Release build failed with exit code {0} after {1} min; the previous client is untouched. Log: {2}' -f $code, $minutes, $releaseLog)
}

function Invoke-Prepare {
    $qtVersion = [regex]::Match((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'qt_version.py') -Raw), "\['QT'\] = '([^']+)'").Groups[1].Value
    $vcvars = Join-Path (Get-CacheValue 'CMAKE_GENERATOR_INSTANCE') 'VC\Auxiliary\Build\vcvars64.bat'
    $cmake = Get-CacheValue 'CMAKE_COMMAND'
    if ($qtVersion -eq '' -or -not (Test-Path -LiteralPath $vcvars) -or -not (Test-Path -LiteralPath $cmake)) {
        Stop-Run 2 'prepare-refused' 'Could not read the Qt version, vcvars64.bat or cmake from the configured out\CMakeCache.txt.'
    }
    # Windows PowerShell started from pwsh 7 inherits a module path without Get-FileHash.
    $env:PSModulePath = '{0}\WindowsPowerShell\Modules;{1}\system32\WindowsPowerShell\v1.0\Modules' -f $env:ProgramFiles, $env:SystemRoot
    # dump_syms needs ATL, which MSVC 14.44 lacks; Telegram does not use it.
    $env:SKIP_DUMPSYMS = '1'
    $env:CMAKE_BUILD_PARALLEL_LEVEL = [string]$CompilerWorkers
    $env:QT = $qtVersion
    Add-Report ('Rebuilding changed dependencies (Qt {0}). Log: {1}' -f $qtVersion, $prepareLog)
    $winBat = Join-Path $PSScriptRoot 'prepare\win.bat'
    $code = Invoke-CmdLine ('"{0}" -vcvars_ver=14.44 >nul && call "{1}" silent > "{2}" 2>&1' -f $vcvars, $winBat, $prepareLog)
    if ($code -ne 0) {
        Stop-Run 4 'prepare-failed' ('Dependency rebuild failed with exit code {0}; the failed stage is at the end of {1}.' -f $code, $prepareLog)
    }
    if ((Get-CacheValue 'qt_requested') -ne $qtVersion) {
        Add-Report ('Reconfiguring out for Qt {0}.' -f $qtVersion)
        $code = Invoke-CmdLine ('"{0}" -vcvars_ver=14.44 >nul && "{1}" -S "{2}" -B "{2}\out" -UQT_DIR -UQt6* -UQSB_EXECUTABLE -UWINDEPLOYQT_EXECUTABLE' -f $vcvars, $cmake, $checkout)
        if ($code -ne 0) {
            Stop-Run 4 'prepare-failed' ('Reconfiguring out for Qt {0} failed.' -f $qtVersion)
        }
    }
    Stop-Run 0 'prepare-succeeded' 'Dependencies are up to date.'
}

function Invoke-Finish {
    New-Item -ItemType Directory -Force -Path $stateDirectory | Out-Null
    $state = Read-State
    $head = Get-GitLine @('log', '-1', '--format=%h %s')
    Add-Report ('Final dev: {0}.' -f $head)
    if ($null -ne $state -and $state.headBefore -ne '') {
        $added = Get-GitLine @('rev-list', '--count', ('{0}..HEAD' -f $state.headBefore))
        Add-Report ('Commits added to dev tonight: {0}. Nothing was pushed.' -f $added)
    }
    if (Test-MergeInProgress) {
        Add-Report 'Warning: a merge is still in progress.'
    }
    if (Test-Path -LiteralPath $clientExecutable) {
        Add-Report ('Client: {0:yyyy-MM-dd HH:mm} build of out\Release\Telegram.exe.' -f (Get-Item -LiteralPath $clientExecutable).LastWriteTime)
    }
    $hibernate = -not $NoHibernate -and ($null -eq $state -or $state.hibernate)
    if (-not $hibernate) {
        Stop-Guard
        Stop-Run 0 'finished' 'Finished without hibernation.'
    }
    if (Test-GuardRunning) {
        Set-Content -LiteralPath $hibernateFile -Value $GraceSeconds -Encoding ASCII
        Stop-Run 0 'hibernating' ('Finished. The PC hibernates in {0} s; overnight-update.cmd cancel stops it.' -f $GraceSeconds)
    }
    if (-not (Test-HibernationEnabled)) {
        Stop-Run 2 'hibernate-failed' 'Hibernation is disabled on this PC.'
    }
    Add-Report 'Finished. The guard is not running; hibernating directly.'
    Write-Host 'RESULT: hibernating'
    Remove-GuardTask
    exit (Invoke-Native "$env:SystemRoot\System32\shutdown.exe" @('/h'))
}

function Invoke-Cancel {
    Stop-Guard
    Add-Report 'Cancelled: keep-awake released, no hibernation scheduled.'
    Write-Host 'RESULT: cancelled'
}

function Show-Status {
    $state = Read-State
    if ($null -ne $state) {
        Write-Host ('Started: {0:yyyy-MM-dd HH:mm}, deadline: {1:yyyy-MM-dd HH:mm}' -f
            ([DateTime]::Parse($state.startedUtc).ToLocalTime()), ([DateTime]::Parse($state.deadlineUtc).ToLocalTime()))
    }
    Write-Host ('Guard running: {0}' -f (Test-GuardRunning))
    Write-Host ('Merge in progress: {0}' -f (Test-MergeInProgress))
    if (Test-Path -LiteralPath $buildExitFile) {
        Write-Host ('Last build exit code: {0}' -f (Get-Content -LiteralPath $buildExitFile -Raw).Trim())
    }
    if (Test-Path -LiteralPath $report) {
        Write-Host ''
        Get-Content -LiteralPath $report -Encoding UTF8 | Write-Host
    }
}

switch ($Command) {
    'start' { Invoke-Start }
    'prepare' { Invoke-Prepare }
    'build' { Invoke-Build }
    'finish' { Invoke-Finish }
    'cancel' { Invoke-Cancel }
    'status' { Show-Status }
}
exit 0
