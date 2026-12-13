# Apply a downloaded Kitsune update after the running app exits.
#
# The updater writes this script to %TEMP%\kitsune-updates and launches it
# hidden, then quits. The script waits for that PID to disappear so the NSIS
# installer can replace kitsune.exe, runs the installer silently, and finally
# opens the freshly installed app.
#
# Parameters are passed by value; every string is a path, so no command line is
# re-parsed or shell-evaluated.
param(
    [Parameter(Mandatory = $true)][int]$ParentPid,
    [Parameter(Mandatory = $true)][string]$Installer,
    [Parameter(Mandatory = $true)][string]$AppExe,
    [string]$LogPath = ''
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Join-Path $PSScriptRoot 'apply-update.log'
}

function Write-UpdateLog([string]$Message) {
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Add-Content -LiteralPath $LogPath -Value ("{0:o} {1}" -f (Get-Date), $Message)
    } catch {
    }
}

function Start-UpdateApp {
    if (-not (Test-Path -LiteralPath $AppExe)) {
        Write-UpdateLog "app not found after update: $AppExe"
        return
    }
    try {
        Start-Process -FilePath $AppExe | Out-Null
        Write-UpdateLog "relaunched $AppExe"
    } catch {
        Write-UpdateLog ("could not relaunch {0}: {1}" -f $AppExe, $_.Exception.Message)
    }
}

Write-UpdateLog "waiting for pid $ParentPid"
$deadline = (Get-Date).AddMinutes(5)
while ((Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) -and
       ((Get-Date) -lt $deadline)) {
    Start-Sleep -Milliseconds 500
}

if (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) {
    Write-UpdateLog "pid $ParentPid is still running; not installing"
    exit 1
}

Write-UpdateLog "running installer $Installer"
$installerExit = 0
try {
    $process = Start-Process -FilePath $Installer -ArgumentList '/S' -Wait -PassThru
    if ($process) { $installerExit = $process.ExitCode }
    Write-UpdateLog "installer exited $installerExit"
} catch {
    $installerExit = 2
    Write-UpdateLog ("could not run installer {0}: {1}" -f $Installer, $_.Exception.Message)
}

Start-UpdateApp

if ($installerExit -ne 0) {
    Write-UpdateLog "update failed; the existing installation was left in place"
    exit 2
}
exit 0
