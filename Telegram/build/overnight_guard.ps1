[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$StateDirectory,
    [Parameter(Mandatory = $true)]
    [long]$DeadlineTicksUtc,
    [ValidateRange(0, 3600)]
    [int]$DeadlineGraceSeconds = 60
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$log = Join-Path $StateDirectory 'guard.log'
$report = Join-Path $StateDirectory 'report.md'
$cancelFile = Join-Path $StateDirectory 'cancel'
$hibernateFile = Join-Path $StateDirectory 'hibernate'
$deadline = New-Object DateTime ($DeadlineTicksUtc, [DateTimeKind]::Utc)
$utf8 = New-Object Text.UTF8Encoding $false

Add-Type -Namespace TdesktopOvernight -Name Power -MemberDefinition @'
[DllImport("kernel32.dll")]
public static extern uint SetThreadExecutionState(uint flags);
[DllImport("kernel32.dll")]
public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]
public static extern bool ShowWindow(IntPtr window, int command);
[DllImport("user32.dll")]
public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
[DllImport("user32.dll")]
public static extern bool SetForegroundWindow(IntPtr window);
'@
$esContinuous = [uint32]2147483648
$esSystemRequired = [uint32]1

function Write-GuardLog([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    [IO.File]::AppendAllText($log, $line + "`r`n", $utf8)
}

function Add-Report([string]$Message) {
    [IO.File]::AppendAllText($report, ('- {0:HH:mm} {1}' -f (Get-Date), $Message) + "`r`n", $utf8)
}

function Set-KeepAwake([bool]$Enabled) {
    $flags = $esContinuous
    if ($Enabled) {
        $flags = $flags -bor $esSystemRequired
    }
    [TdesktopOvernight.Power]::SetThreadExecutionState($flags) | Out-Null
}

# Returns $false when a cancel request arrives during the wait.
function Wait-Grace([int]$Seconds) {
    $until = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $until) {
        if (Test-Path -LiteralPath $cancelFile) {
            return $false
        }
        Start-Sleep -Seconds 2
    }
    return -not (Test-Path -LiteralPath $cancelFile)
}

# The guard starts minimized. Windows refuses focus to a background process,
# so the window is restored and made topmost to stay visible over others.
function Show-GuardWindow {
    $window = [TdesktopOvernight.Power]::GetConsoleWindow()
    if ($window -eq [IntPtr]::Zero) {
        return
    }
    $swRestore = 9
    $hwndTopmost = [IntPtr](-1)
    $swpNoSizeNoMoveShow = [uint32]0x43
    [TdesktopOvernight.Power]::ShowWindow($window, $swRestore) | Out-Null
    [TdesktopOvernight.Power]::SetWindowPos($window, $hwndTopmost, 0, 0, 0, 0, $swpNoSizeNoMoveShow) | Out-Null
    [TdesktopOvernight.Power]::SetForegroundWindow($window) | Out-Null
}

function Invoke-Hibernate([int]$GraceSeconds) {
    Show-GuardWindow
    Write-GuardLog ('Hibernating in {0} s. Run overnight-update.cmd cancel or close this window to stop it.' -f $GraceSeconds)
    if (-not (Wait-Grace $GraceSeconds)) {
        Write-GuardLog 'Cancelled during the grace period.'
        Add-Report 'Hibernation cancelled.'
        return
    }
    Set-KeepAwake $false
    Write-GuardLog 'Hibernating now.'
    & "$env:SystemRoot\System32\shutdown.exe" /h
    if ($LASTEXITCODE -ne 0) {
        Write-GuardLog ('shutdown /h failed with exit code {0}.' -f $LASTEXITCODE)
        Add-Report ('Hibernation failed: shutdown /h exit code {0}.' -f $LASTEXITCODE)
    }
}

try {
    $Host.UI.RawUI.WindowTitle = 'Telegram overnight update: keeping this PC awake'
} catch {
}

Write-GuardLog ('Guard started. Keeping the PC awake until {0:yyyy-MM-dd HH:mm} at most.' -f $deadline.ToLocalTime())
Write-GuardLog 'Closing this window cancels the keep-awake and the scheduled hibernation.'
try {
    while ($true) {
        Set-KeepAwake $true
        if (Test-Path -LiteralPath $cancelFile) {
            Write-GuardLog 'Cancel request received.'
            break
        }
        if (Test-Path -LiteralPath $hibernateFile) {
            $grace = 60
            $requested = (Get-Content -LiteralPath $hibernateFile -Raw).Trim()
            if ($requested -match '^\d+$') {
                $grace = [int]$requested
            }
            Remove-Item -LiteralPath $hibernateFile -Force
            Write-GuardLog 'Hibernation requested by the agent.'
            Invoke-Hibernate $grace
            break
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            Write-GuardLog 'Deadline reached before the agent finished.'
            Add-Report 'Deadline reached before the agent called finish; the guard hibernates the PC. Work in progress resumes after wake-up.'
            Invoke-Hibernate $DeadlineGraceSeconds
            break
        }
        Start-Sleep -Seconds 15
    }
} finally {
    Set-KeepAwake $false
    Write-GuardLog 'Guard stopped.'
}
